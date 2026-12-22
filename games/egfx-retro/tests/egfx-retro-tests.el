;;; egfx-retro-tests.el --- Public API acceptance tests for egfx-retro -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public-behavior-only ERT acceptance tests for `egfx-retro' running against
;; `egfx''s deterministic `mock' backend.

;;; Code:

(require 'ert)
(require 'egfx)
(require 'egfx-retro)

(ert-deftest egfx-retro-test-demo-lifecycle-and-controls ()
  (let ((egfx-default-backend 'mock)
        (egfx-retro-saves-directory (make-temp-file "egfx-retro-saves-" t))
        (buf nil))
    (unwind-protect
        (progn
          (setq buf (egfx-retro-demo))
          (should (buffer-live-p buf))
          (with-current-buffer buf
            (should (derived-mode-p 'egfx-retro-mode))
            (should (stringp (format-mode-line header-line-format)))
            ;; Pause / resume / reset
            (should (eq (egfx-retro-pause) t))
            (should (eq (egfx-retro-pause) nil))
            (should (eq (egfx-retro-pause t) t))
            (should (eq (egfx-retro-reset) t))
            ;; Mute & speed controls
            (should (eq (egfx-retro-toggle-mute) t))
            (should (eq (egfx-retro-toggle-mute) nil))
            (should (= (egfx-retro-set-speed 2.0) 2.0))
            (should (= (egfx-retro-toggle-fast-forward) 1.0))
            (should (= (egfx-retro-toggle-fast-forward) 2.0))
            (should-error (egfx-retro-set-speed 12.0) :type 'user-error)
            ;; Fit & filter cycling
            (should (eq (egfx-retro-cycle-fit) 'integer))
            (should (eq (egfx-retro-cycle-fit) 'fill))
            (should (eq (egfx-retro-cycle-fit) 'contain))
            (should (eq (egfx-retro-cycle-filter) 'nearest))
            (should (eq (egfx-retro-cycle-filter) 'linear))
            ;; Save / load state slot selection
            (should (= (egfx-retro-select-slot 3) 3))
            (should-error (egfx-retro-select-slot 12) :type 'user-error)
            (let ((saved (egfx-retro-save-state)))
              (should (string-suffix-p "builtin-demo.state3" saved))
              (should (equal (egfx-retro-load-state) saved)))
            (let ((slots (egfx-retro-state-slots)))
              (should (= (length slots) 10))
              (should (equal (plist-get (nth 3 slots) :slot) 3)))
            ;; Rewind dispatches cleanly to backend
            (egfx-retro-rewind 1)))
      (when (buffer-live-p buf)
        (kill-buffer buf))
      (ignore-errors (delete-directory egfx-retro-saves-directory t)))))

(ert-deftest egfx-retro-test-installer-urls-and-catalog ()
  (should (string= (egfx-retro-core-download-url "wasm4" 'darwin "aarch64-apple-darwin")
                   "https://buildbot.libretro.com/nightly/apple/osx/arm64/latest/wasm4_libretro.dylib.zip"))
  (should (string= (egfx-retro-core-download-url "tic80" 'windows-nt "x86_64-w64-mingw32")
                   "https://buildbot.libretro.com/nightly/windows/x86_64/latest/tic80_libretro.dll.zip"))
  (should (string= (egfx-retro-core-download-url "mgba" 'gnu/linux "x86_64-pc-linux-gnu")
                   "https://buildbot.libretro.com/nightly/linux/x86_64/latest/mgba_libretro.so.zip"))
  (should (string= (egfx-retro-core-download-url "nxengine" 'darwin "aarch64-apple-darwin")
                   "https://buildbot.libretro.com/nightly/apple/osx/arm64/latest/nxengine_libretro.dylib.zip"))
  (should (string= (egfx-retro-core-download-url "tyrquake" 'gnu/linux "x86_64-pc-linux-gnu")
                   "https://buildbot.libretro.com/nightly/linux/x86_64/latest/tyrquake_libretro.so.zip"))
  (should (string= (egfx-retro-core-download-url "scummvm" 'windows-nt "x86_64-w64-mingw32")
                   "https://buildbot.libretro.com/nightly/windows/x86_64/latest/scummvm_libretro.dll.zip"))
  ;; Verify all 12 curated Libretro cores with unique IDs and required metadata.
  (let ((core-ids (mapcar (lambda (c) (plist-get c :id)) egfx-retro-core-catalog)))
    (should (= (length core-ids) 12))
    (should (= (length (cl-remove-duplicates core-ids :test #'equal)) 12))
    (dolist (cid '("mgba" "snes9x" "fceumm" "tic80" "wasm4" "2048"
                   "nxengine" "tyrquake" "retro8" "scummvm" "gambatte" "mrboom"))
      (let ((c (cl-find cid egfx-retro-core-catalog
                        :key (lambda (x) (plist-get x :id)) :test #'equal)))
        (should c)
        (should (stringp (plist-get c :name)))
        (should (stringp (plist-get c :system)))
        (should (listp (plist-get c :exts))))))
  ;; Verify all 9 curated retro games with bilingual metadata and valid install specs.
  (let ((game-ids (mapcar (lambda (g) (plist-get g :id)) egfx-retro-game-catalog))
        (core-ids (mapcar (lambda (c) (plist-get c :id)) egfx-retro-core-catalog)))
    (should (= (length game-ids) 9))
    (should (= (length (cl-remove-duplicates game-ids :test #'equal)) 9))
    (dolist (gid '("celeste-gba" "apotris-gba" "cave-story" "librequake"
                   "celeste2-pico8" "beneath-a-steel-sky"
                   "tobu-tobu-girl-dx" "ucity-gbc" "mrboom"))
      (let ((g (cl-find gid egfx-retro-game-catalog
                        :key (lambda (x) (plist-get x :id)) :test #'equal)))
        (should g)
        (should (stringp (plist-get g :title)))
        (should (member (plist-get g :core) core-ids))
        (let ((sum (plist-get g :summary))
              (goal (plist-get g :goal))
              (ctrl (plist-get g :controls-note)))
          (should (and (listp sum) (stringp (plist-get sum :en)) (stringp (plist-get sum :zh))))
          (should (and (listp goal) (stringp (plist-get goal :en)) (stringp (plist-get goal :zh))))
          (should (and (listp ctrl) (stringp (plist-get ctrl :en)) (stringp (plist-get ctrl :zh)))))
        (should (or (plist-get g :romless)
                    (and (stringp (plist-get g :url))
                         (or (stringp (plist-get g :filename))
                             (and (stringp (plist-get g :extract-dir))
                                  (stringp (plist-get g :entry-file))))))))))
  (should-error (egfx-retro-install-game "nonexistent-rom") :type 'user-error))

(ert-deftest egfx-retro-test-core-discovery-and-open ()
  (let* ((tmp (make-temp-file "egfx-retro-cores-" t))
         (ext (pcase system-type ('darwin "dylib") ('windows-nt "dll") (_ "so")))
         (core1 (expand-file-name (format "fceumm_libretro.%s" ext) tmp))
         (core2 (expand-file-name (format "mgba_libretro.%s" ext) tmp))
         (other (expand-file-name "README.txt" tmp))
         (rom (expand-file-name "tetris.nes" tmp))
         (egfx-retro-cores-directory (list tmp))
         (egfx-default-backend 'mock)
         (buf nil))
    (unwind-protect
        (progn
          (write-region "" nil core1)
          (write-region "" nil core2)
          (write-region "" nil other)
          (write-region "" nil rom)
          (let ((found (egfx-retro-discover-cores)))
            (should (= (length found) 2))
            (should (member core1 found))
            (should (member core2 found)))
          (setq buf (egfx-retro-open core1 rom))
          (should (buffer-live-p buf))
          (with-current-buffer buf
            (should (derived-mode-p 'egfx-retro-mode))
            (should (string-match-p "tetris" (buffer-name buf))))
          (kill-buffer buf)
          ;; ROM-less Libretro core launches cleanly with nil ROM.
          (setq buf (egfx-retro-open core2))
          (should (buffer-live-p buf))
          (with-current-buffer buf
            (should (derived-mode-p 'egfx-retro-mode))
            (should (string-match-p "mgba_libretro" (buffer-name buf)))))
      (when (buffer-live-p buf)
        (kill-buffer buf))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-retro-test-doctor-and-unavailable-error ()
  (let ((report (egfx-retro-doctor)))
    (should (plist-member report :gpu))
    (should (plist-member report :native-module))
    (should (plist-member report :cores-count))
    (should (stringp (plist-get report :saves-directory))))
  ;; Outside a game buffer, session commands signal a clean user-error.
  (with-temp-buffer
    (should-error (egfx-retro-pause) :type 'user-error)
    (should-error (egfx-retro-save-state) :type 'user-error)
    (should-error (egfx-retro-save-slots) :type 'user-error)
    (should-error (egfx-retro-set-option "k" "v") :type 'user-error)
    (should-error (egfx-retro-cycle-shader) :type 'user-error)
    (should-error (egfx-retro-cycle-fit) :type 'user-error)))

(ert-deftest egfx-retro-test-multifile-zip-and-romless-install ()
  (let* ((py (cl-find-if
              (lambda (cand)
                (and cand
                     (not (string-match-p "[/\\]WindowsApps[/\\]" cand))
                     (ignore-errors (eql 0 (call-process cand nil nil nil "-c" "import sys")))))
              (list (executable-find "python3") (executable-find "python"))))
         (tmp (make-temp-file "egfx-retro-multi-" t))
         (cores-dir (expand-file-name "cores" tmp))
         (roms-dir (expand-file-name "roms" tmp))
         (ext (pcase system-type ('darwin "dylib") ('windows-nt "dll") (_ "so")))
         (quake-core (expand-file-name (format "tyrquake_libretro.%s" ext) cores-dir))
         (mrboom-core (expand-file-name (format "mrboom_libretro.%s" ext) cores-dir))
         (zip-path (expand-file-name "quake-pack.zip" tmp))
         (zip-url (concat "file://" (if (string-prefix-p "/" zip-path) "" "/") zip-path))
         (tgz-path (expand-file-name "sky-pack.tar.gz" tmp))
         (tgz-url (concat "file://" (if (string-prefix-p "/" tgz-path) "" "/") tgz-path))
         (egfx-retro-cores-directory (list cores-dir))
         (egfx-retro-roms-directory roms-dir)
         (egfx-default-backend 'mock)
         (egfx-retro-game-catalog
          (list
           (list :id "test-quake"
                 :title "Test Quake"
                 :core "tyrquake"
                 :extract-dir "test-quake"
                 :entry-file "id1/pak0.pak"
                 :url zip-url
                 :core-options '(("tyrquake_resolution" . "640x480")))
           (list :id "test-tar"
                 :title "Test Tarball"
                 :core "tyrquake"
                 :extract-dir "test-tar"
                 :entry-file "data/sky.cpt"
                 :url tgz-url)
           (list :id "test-mrboom"
                 :title "Test MrBoom"
                 :core "mrboom"
                 :romless t)))
         (bufs nil))
      (skip-unless py)
      (unwind-protect
        (progn
          (make-directory cores-dir t)
          (make-directory roms-dir t)
          (write-region "core" nil quake-core)
          (write-region "core" nil mrboom-core)
          ;; Build offline nested-tree zip and tar.gz archives via stdlib Python.
          (should
           (= 0 (call-process
                 py nil nil nil "-c"
                 "import io, sys, tarfile, zipfile
with zipfile.ZipFile(sys.argv[1], 'w') as zf:
    zf.writestr('id1/pak0.pak', b'PACK-TEST-DATA')
    zf.writestr('id1/config.cfg', b'bind w +forward\\n')
with tarfile.open(sys.argv[2], 'w:gz') as tf:
    payload = b'SKY-TAR-DATA'
    info = tarfile.TarInfo('data/sky.cpt')
    info.size = len(payload)
    tf.addfile(info, io.BytesIO(payload))"
                 zip-path tgz-path)))
          ;; Before extraction: multi-file games are not yet installed; ROM-less core is.
          (should-not (egfx-retro-game-installed-path "test-quake"))
          (should-not (egfx-retro-game-installed-path "test-tar"))
          (should (eq (egfx-retro-game-installed-path "test-mrboom") t))
          ;; Install multi-file zip via file:// URL preserving nested directories.
          (let* ((res (egfx-retro-install-game "test-quake" nil))
                 (entry-path (plist-get res :rom))
                 (sibling-cfg (expand-file-name "id1/config.cfg"
                                                (expand-file-name "test-quake" roms-dir))))
            (should (stringp entry-path))
            (should (file-regular-p entry-path))
            (should (string-suffix-p "id1/pak0.pak" entry-path))
            (should (file-regular-p sibling-cfg))
            (should (equal (egfx-retro-game-installed-path "test-quake") entry-path))
            (with-temp-buffer
              (insert-file-contents-literally entry-path)
              (should (equal (buffer-string) "PACK-TEST-DATA"))))
          ;; Install multi-file .tar.gz via file:// URL preserving nested directories.
          (let* ((res (egfx-retro-install-game "test-tar" nil))
                 (entry-path (plist-get res :rom)))
            (should (stringp entry-path))
            (should (file-regular-p entry-path))
            (should (string-suffix-p "data/sky.cpt" entry-path))
            (should (equal (egfx-retro-game-installed-path "test-tar") entry-path)))
          ;; Verify :post-install-file creates ScummVM launcher file cleanly.
          (let* ((egfx-retro-game-catalog
                  (list
                   (list :id "test-scumm"
                         :title "Test ScummVM"
                         :core "tyrquake"
                         :extract-dir "test-scumm"
                         :entry-file "data/sky.scummvm"
                         :post-install-file '("data/sky.scummvm" . "sky\n")
                         :url tgz-url)))
                 (res (egfx-retro-install-game "test-scumm" nil))
                 (scumm-path (plist-get res :rom)))
            (should (stringp scumm-path))
            (should (string-suffix-p "data/sky.scummvm" scumm-path))
            (should (file-regular-p scumm-path))
            (with-temp-buffer
              (insert-file-contents scumm-path)
              (should (equal (buffer-string) "sky\n"))))
          ;; Launch multi-file game with :core-options and ROM-less game cleanly.
          (egfx-retro-install-game "test-quake" t)
          (push (current-buffer) bufs)
          (should (derived-mode-p 'egfx-retro-mode))
          (should (string-match-p "Test Quake" (buffer-name)))
          (egfx-retro-install-game "test-mrboom" t)
          (push (current-buffer) bufs)
          (should (derived-mode-p 'egfx-retro-mode))
          (should (string-match-p "Test MrBoom" (buffer-name))))
      (dolist (b bufs)
        (when (buffer-live-p b)
          (kill-buffer b)))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-retro-test-options-shader-and-save-slots-ui ()
  (let ((egfx-default-backend 'mock)
        (egfx-retro-saves-directory (make-temp-file "egfx-retro-slots-" t))
        (buf nil)
        (slots-buf nil))
    (unwind-protect
        (progn
          (setq buf (egfx-retro-demo))
          (should (buffer-live-p buf))
          (with-current-buffer buf
            ;; Core options RPC + validation
            (should (equal (egfx-retro-set-option "tyrquake_resolution" "640x480")
                           '("tyrquake_resolution" . "640x480")))
            (should-error (egfx-retro-set-option "   " "on") :type 'user-error)
            ;; Shader cycling + bilingual HUD reflection
            (let ((render-hl
                   (lambda ()
                     (if (eq (car-safe header-line-format) :eval)
                         (eval (cadr header-line-format))
                       (format-mode-line header-line-format)))))
              (let ((egfx-game-language 'en))
                (should (string-match-p "Slots" (funcall render-hl)))
                (should (string-match-p "Pause" (funcall render-hl))))
              (let ((egfx-game-language 'zh-cn))
                (should (string-match-p "槽位" (funcall render-hl)))
                (should (string-match-p "暂停" (funcall render-hl))))
              (should (eq (egfx-retro-cycle-shader) 'crt))
              (should (string-match-p "CRT" (funcall render-hl)))
              (should (eq (egfx-retro-cycle-shader) 'lcd))
              (should (string-match-p "LCD" (funcall render-hl)))
              (should (eq (egfx-retro-cycle-shader) 'none)))
            ;; Unified egfx-game-shell session registration & pause tracking
            (when (fboundp 'egfx-game-shell-active-sessions)
              (let ((sess (cl-find buf (egfx-game-shell-active-sessions)
                                   :key (lambda (s) (plist-get s :buffer)))))
                (should sess)
                (should (equal (plist-get sess :game-id) "retro/builtin-demo"))
                (should-not (plist-get sess :paused)))
              (egfx-retro-pause t)
              (let ((sess (cl-find buf (egfx-game-shell-active-sessions)
                                   :key (lambda (s) (plist-get s :buffer)))))
                (should (plist-get sess :paused)))
              (egfx-retro-pause nil))
            ;; Populate slot 2 state file and companion .tiff thumbnail
            (let* ((saved (egfx-retro-save-state 2))
                   (thumb (concat saved ".tiff")))
              (write-region "STATE-BYTES" nil saved)
              (write-region "II*\0" nil thumb)
              (let* ((slots (egfx-retro-state-slots))
                     (s2 (nth 2 slots)))
                (should (eq (plist-get s2 :exists) t))
                (should (equal (plist-get s2 :thumbnail) thumb)))
              ;; Open visual save-slot picker and verify slot listing + thumbnail discovery
              (setq slots-buf (egfx-retro-save-slots))
              (should (buffer-live-p slots-buf))
              (should (string= (buffer-name slots-buf) "*egfx-retro-slots*"))
              (with-current-buffer slots-buf
                (let ((txt (buffer-string))
                      (found-thumb nil))
                  (should (string-match-p "0" txt))
                  (should (string-match-p "2" txt))
                  (should (string-match-p "9" txt))
                  (should (string-match-p "\\[IMG\\]\\|\\[缩略\\]" txt))
                  (goto-char (point-min))
                  (while (and (not found-thumb) (< (point) (point-max)))
                    (let ((v (get-text-property (point) 'egfx-retro-slot-thumb)))
                      (when (equal v thumb)
                        (setq found-thumb v)))
                    (goto-char (or (next-single-property-change (point) 'egfx-retro-slot-thumb)
                                   (point-max))))
                  (should (equal found-thumb thumb)))
                ;; Pressing '2' + 'd' deletes both state file and companion .tiff
                (funcall (lookup-key (current-local-map) (kbd "2")))
                (funcall (lookup-key (current-local-map) (kbd "d")))
                (should-not (file-exists-p saved))
                (should-not (file-exists-p thumb)))))
          ;; Killing owner game buffer also cleans up *egfx-retro-slots*
          (kill-buffer buf)
          (setq buf nil)
          (should-not (buffer-live-p slots-buf)))
      (when (buffer-live-p slots-buf)
        (kill-buffer slots-buf))
      (when (buffer-live-p buf)
        (kill-buffer buf))
      (ignore-errors (delete-directory egfx-retro-saves-directory t)))))

(provide 'egfx-retro-tests)
;;; egfx-retro-tests.el ends here
