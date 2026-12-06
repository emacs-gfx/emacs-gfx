;;; egfx-arcade-manifest.el --- Curated boutique game manifest & cover catalog -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Aggregates curated, visually verified games across the `emacs-gfx' game
;; ecosystem behind one uniform manifest contract with 16:9 HD cover art,
;; Chinese goal & controls metadata, and live `egfx-game-keys' integration:
;;   1. L1 Built-in   (`egfx-game' Starlight Meadow + user registrations)
;;   2. L2 Retro GBA  (`egfx-retro' Celeste Classic & Apotris via mGBA)
;;   3. L2 Native 3D  (`egfx-doom' Freedoom: Phase 1)
;;   4. L3 WebGL/HTML5 (`egfx-arcade-webgame' Slow Roads, Townscaper, shapez,
;;                      TETR.IO, Lichess, 2048 + local HTML5/WASM bundles)

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egfx-game)
(require 'egfx-arcade-webgame)

(declare-function egfx-doom-discover-wads "egfx-doom" ())
(declare-function egfx-doom-install-freedoom "egfx-doom" (&optional force phase))
(declare-function egfx-doom-play "egfx-doom" (&optional wad pwads))
(declare-function egfx-retro-discover-cores "egfx-retro" ())
(declare-function egfx-retro-install-game "egfx-retro" (game-id &optional launch))

(defgroup egfx-arcade nil
  "Unified GPU cover-wall game launcher and hub for Emacs."
  :group 'games
  :prefix "egfx-arcade-")

(defvar egfx-arcade--custom-games nil
  "User-registered game manifest plists added via `egfx-arcade-register-game'.")

(defconst egfx-arcade--package-dir
  (let ((src (or (bound-and-true-p byte-compile-current-file)
                 load-file-name
                 (locate-library "egfx-arcade")
                 buffer-file-name)))
    (if (stringp src)
        (let ((dir (file-name-directory src)))
          (if (string= (file-name-nondirectory (directory-file-name dir)) "lisp")
              (file-name-directory (directory-file-name dir))
            dir))
      default-directory))
  "Root directory of the `egfx-arcade' package (containing `assets/covers/').")

(defun egfx-arcade--cover-path (slug)
  "Return absolute path to 16:9 PNG cover asset for SLUG, or nil if absent."
  (when (and (stringp slug) (not (string-empty-p slug)))
    (let* ((root (or (let ((lib (locate-library "egfx-arcade")))
                       (and lib (file-name-directory lib)))
                     egfx-arcade--package-dir))
           (file (expand-file-name (format "assets/covers/%s.png" slug) root)))
      (and (file-readable-p file) file))))

(defun egfx-arcade-register-game (manifest)
  "Register a custom game MANIFEST plist into `egfx-arcade'.
MANIFEST must include `:id', `:title', `:engine', and `:launch-fn'."
  (unless (and (listp manifest)
               (stringp (plist-get manifest :id))
               (stringp (plist-get manifest :title))
               (functionp (plist-get manifest :launch-fn)))
    (user-error "Invalid egfx-arcade manifest (needs :id, :title, :launch-fn)"))
  (setq egfx-arcade--custom-games
        (cons manifest
              (cl-remove (plist-get manifest :id) egfx-arcade--custom-games
                         :key (lambda (m) (plist-get m :id))
                         :test #'equal)))
  manifest)

(defun egfx-arcade--safe-require (feat)
  "Try requiring FEAT quietly; return non-nil if available."
  (or (featurep feat) (ignore-errors (require feat nil t))))

(defun egfx-arcade--bilingual-badge (prefix-en prefix-zh genre)
  "Build bilingual `(:en ... :zh ...)' badge from PREFIX-EN, PREFIX-ZH & GENRE."
  (let ((g-en (if (and (listp genre) (or (plist-member genre :en) (plist-member genre :zh)))
                  (or (plist-get genre :en) (plist-get genre :zh) "")
                (or genre "")))
        (g-zh (if (and (listp genre) (or (plist-member genre :en) (plist-member genre :zh)))
                  (or (plist-get genre :zh) (plist-get genre :en) "")
                (or genre ""))))
    (list :en (format "%s · %s" prefix-en g-en)
          :zh (format "%s · %s" prefix-zh g-zh))))

(defun egfx-arcade--controls-for-profile (profile &optional game-id)
  "Return concise live controls hint string for key PROFILE and optional GAME-ID."
  (when (memq profile (egfx-game-keys-profiles))
    (pcase profile
      ('game
       (format (egfx-game-t
                "%s %s Move   %s / %s Jump   %s Dash   %s Pause"
                "%s %s 移动   %s / %s 跳跃   %s 冲刺   %s 暂停")
               (egfx-game-keys-action-label 'game 'left)
               (egfx-game-keys-action-label 'game 'right)
               (egfx-game-keys-action-label 'game 'jump)
               (egfx-game-keys-action-label 'game 'jump-alt)
               (egfx-game-keys-action-label 'game 'dash)
               (egfx-game-keys-action-label 'game 'pause)))
      ('doom
       (format (egfx-game-t
                "%s %s %s %s Move/Turn   %s Fire   %s Use   %s Run"
                "%s %s %s %s 移动与转向   %s 开火   %s 交互   %s 奔跑")
               (egfx-game-keys-action-label 'doom 'forward)
               (egfx-game-keys-action-label 'doom 'backward)
               (egfx-game-keys-action-label 'doom 'turn-left)
               (egfx-game-keys-action-label 'doom 'turn-right)
               (egfx-game-keys-action-label 'doom 'fire)
               (egfx-game-keys-action-label 'doom 'use)
               (egfx-game-keys-action-label 'doom 'run)))
      ('retro
       (cond
        ((equal game-id "retro/apotris-gba")
         (format (egfx-game-t
                  "%s %s Move   %s Hard Drop   %s Soft Drop   %s / %s Rotate   %s / %s Hold   %s Start"
                  "%s %s 移动   %s 硬降   %s 软降   %s / %s 旋转   %s / %s 暂存   %s 确认")
                 (egfx-game-keys-action-label 'retro 'left)
                 (egfx-game-keys-action-label 'retro 'right)
                 (egfx-game-keys-action-label 'retro 'up)
                 (egfx-game-keys-action-label 'retro 'down)
                 (egfx-game-keys-action-label 'retro 'b)
                 (egfx-game-keys-action-label 'retro 'a)
                 (egfx-game-keys-action-label 'retro 'l)
                 (egfx-game-keys-action-label 'retro 'r)
                 (egfx-game-keys-action-label 'retro 'start)))
        (t
         (format (egfx-game-t
                  "%s%s%s%s Move   %s Jump   %s Dash   %s Start"
                  "%s%s%s%s 移动   %s 跳跃   %s 冲刺   %s 开始")
                 (egfx-game-keys-action-label 'retro 'up)
                 (egfx-game-keys-action-label 'retro 'down)
                 (egfx-game-keys-action-label 'retro 'left)
                 (egfx-game-keys-action-label 'retro 'right)
                 (egfx-game-keys-action-label 'retro 'b)
                 (egfx-game-keys-action-label 'retro 'a)
                 (egfx-game-keys-action-label 'retro 'start)))))
      (_ nil))))

(defun egfx-arcade--collect-native-and-3d ()
  "Collect built-in Starlight Meadow (`egfx-game') and `egfx-doom' titles."
  (let ((out nil))
    ;; Starlight Meadow — built-in 3-world CC0 pixel platformer inside `egfx-game'
    (push (list :id "game/pixel-platformer"
                :title "Starlight Meadow"
                :engine 'game
                :offline t
                :genre '(:en "Platformer" :zh "平台跳跃")
                :accent "#34d399" :accent2 "#065f46"
                :badge '(:en "Local · Platformer" :zh "本地 · 平台跳跃")
                :cover (egfx-arcade--cover-path "starlight-meadow")
                :installed t
                :key-profile 'game
                :summary '(:en "3-world pixel platformer: collect coins & gems, bounce off springs, and reach each goal flag"
                           :zh "三座主题世界的横版像素跳跃，收集金币宝石、借弹簧跨越地形抵达终点")
                :goal '(:en "Leap across three handcrafted pixel worlds, gather coins and gems, use springs, and reach the exit flag."
                        :zh "三座主题世界的横版像素跳跃，收集金币宝石、借弹簧跨越地形抵达终点。")
                :launch-fn (lambda () (egfx-game-starlight-play t)))
          out)
    ;; Freedoom: Phase 1 (& Phase 2) — Optional L2 C 3D FPS backend
    (when (or (egfx-arcade--safe-require 'egfx-doom)
              (fboundp 'egfx-doom-play))
      (let* ((wads (and (fboundp 'egfx-doom-discover-wads) (egfx-doom-discover-wads)))
             (inst (and wads t)))
        (push (list :id "doom/freedoom1"
                    :title "Freedoom: Phase 1"
                    :engine 'doom
                    :offline t
                    :genre '(:en "First-Person Shooter" :zh "第一人称射击")
                    :accent "#f97316" :accent2 "#7c2d12"
                    :badge '(:en "Local · 3D FPS" :zh "本地 · 第一人称射击")
                    :cover (egfx-arcade--cover-path "freedoom")
                    :installed inst
                    :key-profile 'doom
                    :summary '(:en "Classic 36-level 3D FPS campaign with OPL/FM music, DMX SFX, Pointer Lock mouse look & PWADs"
                               :zh "经典 36 关第一人称射击战役，原生 3D 渲染、OPL/FM 音乐与 DMX 音效，支持鼠标转向与 PWAD")
                    :goal '(:en "Explore base labyrinths with arrows or locked mouse turning, collect weapons and keycards, and reach each exit."
                            :zh "探索基地迷宫，方向键或锁定鼠标转向，收集武器与钥匙卡找到每关出口。")
                    :install-fn (lambda () (require 'egfx-doom) (egfx-doom-install-freedoom))
                    :launch-fn (lambda ()
                                 (require 'egfx-doom)
                                 (let ((found (egfx-doom-discover-wads)))
                                   (unless found
                                     (egfx-doom-install-freedoom)
                                     (setq found (egfx-doom-discover-wads)))
                                   (let ((preferred
                                          (or (cl-find-if
                                               (lambda (p)
                                                 (string-match-p "freedoom1\\.wad\\'" (downcase p)))
                                               found)
                                              (car found))))
                                     (egfx-doom-play preferred)))))
              out)))
    (nreverse out)))

(defun egfx-arcade--collect-retro ()
  "Collect curated boutique GBA games from optional L2 `egfx-retro'."
  (let ((out nil))
    (when (egfx-arcade--safe-require 'egfx-retro)
      (let* ((cores (egfx-retro-discover-cores))
             (roms-dir (and (boundp 'egfx-retro-roms-directory) egfx-retro-roms-directory)))
        (when (boundp 'egfx-retro-game-catalog)
          (dolist (g egfx-retro-game-catalog)
            (let* ((gid (plist-get g :id))
                   (cid (plist-get g :core))
                   (fname (plist-get g :filename))
                   (rom-less (plist-get g :rom-less))
                   (has-core (cl-some (lambda (p)
                                        (string-prefix-p (concat cid "_libretro")
                                                         (file-name-nondirectory p)))
                                      cores))
                   (rom-file (and fname roms-dir (expand-file-name fname roms-dir)))
                   (has-rom (or rom-less (and rom-file (file-exists-p rom-file))))
                   (cover-slug (pcase gid
                                 ("celeste-gba" "celeste-classic")
                                 ("apotris-gba" "apotris")
                                 (_ gid)))
                   (accent (if (equal gid "apotris-gba") "#a78bfa" "#fb7185"))
                   (accent2 (if (equal gid "apotris-gba") "#3b0764" "#881337"))
                   (genre (if (equal gid "apotris-gba")
                              '(:en "Modern Block Stacker" :zh "现代方块")
                            '(:en "Pixel Climber" :zh "像素攀岩"))))
              (push (list :id (concat "retro/" gid)
                          :title (plist-get g :title)
                          :engine 'retro
                          :offline t
                          :genre genre
                          :accent accent :accent2 accent2
                          :badge (egfx-arcade--bilingual-badge "Local" "本地" genre)
                          :cover (egfx-arcade--cover-path cover-slug)
                          :installed (and has-core has-rom t)
                          :key-profile 'retro
                          :summary (plist-get g :summary)
                          :goal (plist-get g :goal)
                          :controls-note (plist-get g :controls-note)
                          :install-fn (let ((id gid))
                                        (lambda () (egfx-retro-install-game id nil)))
                          :launch-fn (let ((id gid))
                                       (lambda () (egfx-retro-install-game id t))))
                    out))))))
    (nreverse out)))

(defun egfx-arcade--collect-webgames ()
  "Collect curated ad-free WebGL/HTML5 gems and local bundles."
  (let ((out nil))
    (dolist (g (egfx-arcade-webgame-catalog-entries))
      (let* ((gid (plist-get g :id))
             (eng (plist-get g :engine))
             (is-local (and (plist-get g :dir) t))
             (pal (pcase eng
                    ('webgl     '("#38bdf8" "#0c4a6e" "Web"   "网页"))
                    ('local-web '("#4ade80" "#14532d" "Local" "本地"))
                    (_          '("#60a5fa" "#1e3a8a" "Web"   "网页"))))
             (genre (or (plist-get g :genre) '(:en "Web Game" :zh "网页游戏")))
             (controls (plist-get g :controls))
             (ctrl-note
              (when (and (listp controls) controls)
                (let ((sub (cl-subseq controls 0 (min 4 (length controls)))))
                  (list :en (mapconcat
                             (lambda (pair)
                               (let ((k (car pair)) (d (cdr pair)))
                                 (format "%s %s"
                                         (if (and (listp k) (plist-member k :en)) (plist-get k :en) k)
                                         (if (and (listp d) (plist-member d :en)) (plist-get d :en) d))))
                             sub "   ")
                        :zh (mapconcat
                             (lambda (pair)
                               (let ((k (car pair)) (d (cdr pair)))
                                 (format "%s %s"
                                         (if (and (listp k) (plist-member k :zh)) (plist-get k :zh) k)
                                         (if (and (listp d) (plist-member d :zh)) (plist-get d :zh) d))))
                             sub "   "))))))
        (push (list :id (concat "web/" gid)
                    :title (plist-get g :title)
                    :engine 'webgame
                    :offline is-local
                    :genre genre
                    :accent (nth 0 pal) :accent2 (nth 1 pal)
                    :badge (egfx-arcade--bilingual-badge (nth 2 pal) (nth 3 pal) genre)
                    :cover (egfx-arcade--cover-path gid)
                    :installed t
                    :summary (plist-get g :summary)
                    :goal (plist-get g :goal)
                    :controls controls
                    :controls-note ctrl-note
                    :launch-fn (let ((id gid))
                                 (lambda () (egfx-arcade-webgame-play id))))
              out)))
    (nreverse out)))

(defun egfx-arcade-catalog ()
  "Return the complete curated boutique list of game manifests across all engines."
  (append (copy-sequence egfx-arcade--custom-games)
          (egfx-arcade--collect-native-and-3d)
          (egfx-arcade--collect-retro)
          (egfx-arcade--collect-webgames)))

(defun egfx-arcade-find-game (id-or-title)
  "Find unified game manifest matching ID-OR-TITLE, or nil."
  (cl-find-if (lambda (g)
                (or (equal (plist-get g :id) id-or-title)
                    (equal (plist-get g :title) id-or-title)))
              (egfx-arcade-catalog)))

(provide 'egfx-arcade-manifest)
;;; egfx-arcade-manifest.el ends here
