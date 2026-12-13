;;; egfx-arcade-manifest.el --- Curated boutique game manifest & cover catalog -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Aggregates curated, visually verified games across the `emacs-gfx' game
;; ecosystem behind one uniform manifest contract with 16:9 HD cover art,
;; bilingual EN/ZH goal & controls metadata, and live `egfx-game-keys' sync:
;;   1. L1 Built-in   (`egfx-game' Starlight Meadow, Neon Survivors + user entries)
;;   2. L2 Native 3D  (`egfx-doom' Freedoom Phase 1 & 2, `egfx-bevy' Prism Orbit 3D)
;;   3. L2 Retro      (`egfx-retro' Celeste Classic, Apotris, Cave Story,
;;                     LibreQuake, Celeste Classic 2, Beneath a Steel Sky,
;;                     Tobu Tobu Girl Deluxe, uCity, Mr. Boom)
;;   4. L3 WebGL/HTML5 (`egfx-arcade-webgame' Slow Roads, Townscaper, PolyTrack,
;;                      Sandspiel, shapez, TETR.IO, Lichess, A Dark Room, HexGL,
;;                      2048 + local HTML5/WASM bundles)

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egfx-game)
(require 'egfx-arcade-webgame)

(declare-function egfx-game-neon-play "egfx-game" (&optional start-loop))
(declare-function egfx-bevy-play "egfx-bevy" (&optional start-loop))
(declare-function egfx-doom-discover-wads "egfx-doom" ())
(declare-function egfx-doom-install-freedoom "egfx-doom" (&optional force phase))
(declare-function egfx-doom-play "egfx-doom" (&optional wad pwads))
(declare-function egfx-tyrian-data-ready-p "egfx-tyrian" (&optional dir))
(declare-function egfx-tyrian-install-data "egfx-tyrian" (&optional force))
(declare-function egfx-tyrian-play "egfx-tyrian" (&optional data-dir))
(declare-function egfx-retro-install-game "egfx-retro" (game-id &optional launch))
(declare-function egfx-retro-game-installed-path "egfx-retro" (game-id))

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
       (if (equal game-id "game/neon-survivors")
           (format (egfx-game-t
                    "WASD / %s%s%s%s Move   %s / Space Dash   1/2/3 Upgrade   %s Pause"
                    "WASD / %s%s%s%s 移动   %s / 空格 冲刺   1/2/3 升级   %s 暂停")
                   (egfx-game-keys-action-label 'game 'up)
                   (egfx-game-keys-action-label 'game 'down)
                   (egfx-game-keys-action-label 'game 'left)
                   (egfx-game-keys-action-label 'game 'right)
                   (egfx-game-keys-action-label 'game 'dash)
                   (egfx-game-keys-action-label 'game 'pause))
         (format (egfx-game-t
                  "%s %s Move   %s / %s Jump   %s Dash   %s Pause"
                  "%s %s 移动   %s / %s 跳跃   %s 冲刺   %s 暂停")
                 (egfx-game-keys-action-label 'game 'left)
                 (egfx-game-keys-action-label 'game 'right)
                 (egfx-game-keys-action-label 'game 'jump)
                 (egfx-game-keys-action-label 'game 'jump-alt)
                 (egfx-game-keys-action-label 'game 'dash)
                 (egfx-game-keys-action-label 'game 'pause))))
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
      ('tyrian
       (format (egfx-game-t
                "%s%s%s%s / Mouse Fly   %s Fire   %s Rear Mode   %s / %s Sidekicks"
                "%s%s%s%s / 鼠标 飞行   %s 开火   %s 切换后炮   %s / %s 僚机")
               (egfx-game-keys-action-label 'tyrian 'up)
               (egfx-game-keys-action-label 'tyrian 'down)
               (egfx-game-keys-action-label 'tyrian 'left)
               (egfx-game-keys-action-label 'tyrian 'right)
               (egfx-game-keys-action-label 'tyrian 'fire)
               (egfx-game-keys-action-label 'tyrian 'change-fire)
               (egfx-game-keys-action-label 'tyrian 'left-sidekick)
               (egfx-game-keys-action-label 'tyrian 'right-sidekick)))
      ('retro
       (pcase game-id
         ("retro/apotris-gba"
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
         ("retro/celeste-gba"
          (format (egfx-game-t
                   "%s%s%s%s Move   %s Jump   %s Dash   %s Start"
                   "%s%s%s%s 移动   %s 跳跃   %s 冲刺   %s 开始")
                  (egfx-game-keys-action-label 'retro 'up)
                  (egfx-game-keys-action-label 'retro 'down)
                  (egfx-game-keys-action-label 'retro 'left)
                  (egfx-game-keys-action-label 'retro 'right)
                  (egfx-game-keys-action-label 'retro 'b)
                  (egfx-game-keys-action-label 'retro 'a)
                  (egfx-game-keys-action-label 'retro 'start)))
         ("retro/celeste2-pico8"
          (format (egfx-game-t
                   "%s%s%s%s Move   %s Jump   %s Grapple   %s Start"
                   "%s%s%s%s 移动   %s 跳跃   %s 抓钩   %s 开始")
                  (egfx-game-keys-action-label 'retro 'up)
                  (egfx-game-keys-action-label 'retro 'down)
                  (egfx-game-keys-action-label 'retro 'left)
                  (egfx-game-keys-action-label 'retro 'right)
                  (egfx-game-keys-action-label 'retro 'b)
                  (egfx-game-keys-action-label 'retro 'a)
                  (egfx-game-keys-action-label 'retro 'start)))
         ("retro/cave-story"
          (format (egfx-game-t
                   "%s%s%s%s Move   %s Jump   %s Shoot   %s / %s Weapon   %s Menu"
                   "%s%s%s%s 移动   %s 跳跃   %s 射击   %s / %s 换枪   %s 菜单")
                  (egfx-game-keys-action-label 'retro 'up)
                  (egfx-game-keys-action-label 'retro 'down)
                  (egfx-game-keys-action-label 'retro 'left)
                  (egfx-game-keys-action-label 'retro 'right)
                  (egfx-game-keys-action-label 'retro 'b)
                  (egfx-game-keys-action-label 'retro 'a)
                  (egfx-game-keys-action-label 'retro 'l)
                  (egfx-game-keys-action-label 'retro 'r)
                  (egfx-game-keys-action-label 'retro 'start)))
         ("retro/tobu-tobu-girl-dx"
          (format (egfx-game-t
                   "%s %s Move   %s Jump/Flap   %s Dash   %s Start"
                   "%s %s 移动   %s 跳跃/扑翼   %s 冲刺   %s 开始")
                  (egfx-game-keys-action-label 'retro 'left)
                  (egfx-game-keys-action-label 'retro 'right)
                  (egfx-game-keys-action-label 'retro 'b)
                  (egfx-game-keys-action-label 'retro 'a)
                  (egfx-game-keys-action-label 'retro 'start)))
         ("retro/ucity-gbc"
          (format (egfx-game-t
                   "%s%s%s%s Cursor   %s Build   %s Cancel   %s Menu   %s Pause"
                   "%s%s%s%s 光标   %s 建造   %s 取消   %s 菜单   %s 暂停")
                  (egfx-game-keys-action-label 'retro 'up)
                  (egfx-game-keys-action-label 'retro 'down)
                  (egfx-game-keys-action-label 'retro 'left)
                  (egfx-game-keys-action-label 'retro 'right)
                  (egfx-game-keys-action-label 'retro 'a)
                  (egfx-game-keys-action-label 'retro 'b)
                  (egfx-game-keys-action-label 'retro 'select)
                  (egfx-game-keys-action-label 'retro 'start)))
         ("retro/mrboom"
          (format (egfx-game-t
                   "%s%s%s%s Move   %s Bomb   %s Detonate   %s Start   4P Gamepad"
                   "%s%s%s%s 移动   %s 炸弹   %s 引爆   %s 开始   4 路手柄")
                  (egfx-game-keys-action-label 'retro 'up)
                  (egfx-game-keys-action-label 'retro 'down)
                  (egfx-game-keys-action-label 'retro 'left)
                  (egfx-game-keys-action-label 'retro 'right)
                  (egfx-game-keys-action-label 'retro 'b)
                  (egfx-game-keys-action-label 'retro 'a)
                  (egfx-game-keys-action-label 'retro 'start)))
         (_ nil)))
      (_ nil))))

(defun egfx-arcade--collect-native-and-3d ()
  "Collect built-in `egfx-game', `egfx-doom', and `egfx-bevy' flagship titles."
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
    ;; Neon Survivors — built-in 60 FPS GPU bullet-heaven roguelite inside `egfx-game'
    (push (list :id "game/neon-survivors"
                :title "Neon Survivors"
                :engine 'game
                :offline t
                :genre '(:en "Bullet-Heaven Roguelite" :zh "霓虹弹幕肉鸽")
                :accent "#e879f9" :accent2 "#581c87"
                :badge '(:en "Local · Roguelite" :zh "本地 · 霓虹肉鸽")
                :cover (egfx-arcade--cover-path "neon-survivors")
                :installed t
                :key-profile 'game
                :summary '(:en "60 FPS GPU neon bullet-heaven roguelite with auto-fire plasma, 1/2/3 upgrade drafts, and Wave 5 Boss"
                           :zh "60 FPS 原生 GPU 霓虹弹幕肉鸽，自动齐射、三选一构筑升级与第 5 波 Boss 激战")
                :goal '(:en "Glide with WASD or arrows, dash with Shift/Space, collect emerald XP gems for 1/2/3 upgrades, and defeat the Wave 5 Apex Overlord."
                        :zh "用 WASD 或方向键走位、Shift/空格无敌冲刺，收集经验宝石三选一升级，击败第 5 波霓虹霸主。")
                :launch-fn (lambda () (egfx-game-neon-play t)))
          out)
    ;; Freedoom: Phase 1 & Phase 2 — Optional L2 C 3D FPS backend
    (when (or (egfx-arcade--safe-require 'egfx-doom)
              (fboundp 'egfx-doom-play))
      (let* ((wads (and (fboundp 'egfx-doom-discover-wads) (egfx-doom-discover-wads)))
             (has-p1 (and (cl-some (lambda (p)
                                     (string-match-p "freedoom1\\.wad\\'" (downcase p)))
                                   wads)
                          t))
             (has-p2 (and (cl-some (lambda (p)
                                     (string-match-p "freedoom2\\.wad\\'" (downcase p)))
                                   wads)
                          t)))
        (push (list :id "doom/freedoom1"
                    :title "Freedoom: Phase 1"
                    :engine 'doom
                    :offline t
                    :genre '(:en "First-Person Shooter" :zh "第一人称射击")
                    :accent "#f97316" :accent2 "#7c2d12"
                    :badge '(:en "Local · 3D FPS" :zh "本地 · 第一人称射击")
                    :cover (egfx-arcade--cover-path "freedoom")
                    :installed (or has-p1 (and wads t))
                    :key-profile 'doom
                    :summary '(:en "Classic 36-level 3D FPS campaign with OPL/FM music, DMX SFX, Pointer Lock mouse look & PWADs"
                               :zh "经典 36 关第一人称射击战役，原生 3D 渲染、OPL/FM 音乐与 DMX 音效，支持鼠标转向与 PWAD")
                    :goal '(:en "Explore base labyrinths with arrows or locked mouse turning, collect weapons and keycards, and reach each exit."
                            :zh "探索基地迷宫，方向键或锁定鼠标转向，收集武器与钥匙卡找到每关出口。")
                    :install-fn (lambda () (require 'egfx-doom) (egfx-doom-install-freedoom nil 1))
                    :launch-fn (lambda ()
                                 (require 'egfx-doom)
                                 (let* ((found (egfx-doom-discover-wads))
                                        (p1 (cl-find-if
                                             (lambda (p)
                                               (string-match-p "freedoom1\\.wad\\'" (downcase p)))
                                             found)))
                                   (unless (or p1 found)
                                     (setq p1 (egfx-doom-install-freedoom nil 1)))
                                   (egfx-doom-play (or p1 (car found))))))
              out)
        (push (list :id "doom/freedoom2"
                    :title "Freedoom: Phase 2"
                    :engine 'doom
                    :offline t
                    :genre '(:en "First-Person Shooter" :zh "第一人称射击")
                    :accent "#ef4444" :accent2 "#7f1d1d"
                    :badge '(:en "Local · 3D FPS" :zh "本地 · 第一人称射击")
                    :cover (egfx-arcade--cover-path "freedoom2")
                    :installed has-p2
                    :key-profile 'doom
                    :summary '(:en "32-map Doom II-compatible urban & hellscape campaign with Double-Barreled Shotgun and PWAD support"
                               :zh "兼容 Doom II 的 32 关大地图战役，配备双管霰弹枪、新敌人与海量社区 PWAD 模组支持")
                    :goal '(:en "Fight across 32 sprawling industrial, city, and hellish maps wielding the Super Shotgun and heavy arsenal."
                            :zh "在 32 张工业都市与炼狱大地图中突围，解锁超级双管霰弹枪迎战高阶恶魔群。")
                    :install-fn (lambda () (require 'egfx-doom) (egfx-doom-install-freedoom nil 2))
                    :launch-fn (lambda ()
                                 (require 'egfx-doom)
                                 (let* ((found (egfx-doom-discover-wads))
                                        (p2 (cl-find-if
                                             (lambda (p)
                                               (string-match-p "freedoom2\\.wad\\'" (downcase p)))
                                             found)))
                                   (unless p2
                                     (setq p2 (egfx-doom-install-freedoom nil 2)))
                                   (egfx-doom-play p2))))
              out)))
    ;; OpenTyrian — Optional L2 pure-C vertical shoot-'em-up with OPL2 FM synth
    (when (or (egfx-arcade--safe-require 'egfx-tyrian)
              (fboundp 'egfx-tyrian-play))
      (let ((ready (and (fboundp 'egfx-tyrian-data-ready-p)
                        (egfx-tyrian-data-ready-p)
                        t)))
        (push (list :id "tyrian/opentyrian"
                    :title "OpenTyrian"
                    :engine 'tyrian
                    :offline t
                    :genre '(:en "Arcade Shoot-'Em-Up" :zh "经典纵版空战")
                    :accent "#f59e0b" :accent2 "#78350f"
                    :badge '(:en "Local · Shmup" :zh "本地 · 纵版射击")
                    :cover (egfx-arcade--cover-path "opentyrian")
                    :installed ready
                    :key-profile 'tyrian
                    :summary '(:en "1995 classic vertical shoot-'em-up across 4 episodes with deep ship/weapon upgrades & authentic OPL2 FM music"
                               :zh "1995 年经典纵版卷轴空战名作，4 大战役、丰富战机与武器改装商店以及原汁原味 OPL2 FM 合成配乐")
                    :goal '(:en "Pilot your fighter across 4 episodes, upgrade front/rear cannons and sidekicks between missions, and blast through waves."
                            :zh "驾驶战机征战 4 大战役，在关卡间隙改装主炮、后炮与左右僚机，迎击潮水般的机械军团与巨型 Boss。")
                    :install-fn (lambda () (require 'egfx-tyrian) (egfx-tyrian-install-data))
                    :launch-fn (lambda ()
                                 (require 'egfx-tyrian)
                                 (unless (egfx-tyrian-data-ready-p)
                                   (egfx-tyrian-install-data))
                                 (egfx-tyrian-play)))
              out)))
    ;; Prism Orbit 3D — Optional L2 zero-copy Bevy 0.15 ECS 3D action game
    (let ((bevy-ready (and (or (featurep 'egfx-bevy)
                               (locate-library "egfx-bevy"))
                           t)))
      (push (list :id "bevy/prism-orbit"
                  :title "Prism Orbit 3D"
                  :engine 'bevy
                  :offline t
                  :genre '(:en "3D ECS Action" :zh "3D 棱镜动作")
                  :accent "#38bdf8" :accent2 "#1e3a8a"
                  :badge '(:en "Local · Bevy 3D" :zh "本地 · Bevy 3D")
                  :cover (egfx-arcade--cover-path "prism-orbit")
                  :installed bevy-ready
                  :summary '(:en "Zero-copy Bevy 0.15 ECS 3D arena action with orbit camera, prism combos, and live Emacs ECS inspector"
                             :zh "零拷贝 Bevy 0.15 ECS 原生 3D 动作竞技，自由轨道视角、棱镜连击与 Emacs 实时实体编辑")
                  :goal '(:en "Glide across floating 3D stages, collect every prism crystal for combos, leap over crimson sentinels, and edit live ECS entities."
                          :zh "在悬浮 3D 平台上收集全部金色与翡翠棱镜触发连击，跳跃躲避猩红哨兵，并实时编辑 Bevy 实体。")
                  :controls '(("WASD / ↑↓←→" . (:en "Move (camera-relative)" :zh "移动（对齐视角）"))
                              ("Space" . (:en "Jump / Restart" :zh "跳跃 / 重开"))
                              ((:en "Mouse Drag" :zh "鼠标拖拽") . (:en "Orbit 3D Camera" :zh "旋转 3D 视角"))
                              ((:en "Scroll" :zh "滚轮") . (:en "Zoom Camera" :zh "缩放镜头"))
                              ("i" . (:en "Live ECS Editor" :zh "打开 ECS 编辑器"))
                              ("ESC" . (:en "Return to Emacs" :zh "返回 Emacs")))
                  :controls-note '(:en "WASD/Arrows Move   Space Jump   Drag Orbit 3D   i ECS Editor   ESC Emacs"
                                   :zh "WASD/方向键 移动   空格 跳跃   拖拽 旋转 3D   i 实体编辑   ESC 返回")
                  :launch-fn (lambda ()
                               (unless (or (egfx-arcade--safe-require 'egfx-bevy)
                                           (and (not noninteractive)
                                                (fboundp 'egfx-install-ensure)
                                                (y-or-n-p
                                                 (egfx-game-t
                                                  "Install `egfx-bevy' from egfx archive now? "
                                                  "立即从 egfx 归档源安装 `egfx-bevy' 吗？ "))
                                                (progn
                                                  (egfx-install-ensure 'egfx-bevy)
                                                  (egfx-arcade--safe-require 'egfx-bevy))))
                                 (user-error "%s"
                                             (egfx-game-t
                                              "Prism Orbit 3D requires `egfx-bevy' (run M-x egfx-install RET egfx-bevy)"
                                              "运行 Prism Orbit 3D 需先安装 `egfx-bevy'（执行 M-x egfx-install 选择 egfx-bevy）")))
                               (egfx-bevy-play t)))
            out))
    (nreverse out)))

(defconst egfx-arcade--retro-presentation
  '(("celeste-gba"         "celeste-classic"     "#fb7185" "#881337" (:en "Pixel Climber"        :zh "像素攀岩"))
    ("apotris-gba"         "apotris"             "#a78bfa" "#3b0764" (:en "Modern Block Stacker" :zh "现代方块"))
    ("cave-story"          "cave-story"          "#60a5fa" "#1e3a8a" (:en "Metroidvania Action"  :zh "银河城动作"))
    ("librequake"          "librequake"          "#d97706" "#451a03" (:en "Classic 3D FPS"       :zh "经典 3D 射击"))
    ("celeste2-pico8"      "celeste2-pico8"      "#f472b6" "#831843" (:en "PICO-8 Platformer"    :zh "PICO-8 攀岩"))
    ("beneath-a-steel-sky" "beneath-a-steel-sky" "#22d3ee" "#164e63" (:en "Cyberpunk Adventure"  :zh "赛博朋克冒险"))
    ("tobu-tobu-girl-dx"   "tobu-tobu-girl-dx"   "#4ade80" "#14532d" (:en "Arcade Climber"       :zh "街机跳跃"))
    ("ucity-gbc"           "ucity-gbc"           "#facc15" "#713f12" (:en "City Builder"         :zh "城市建造"))
    ("mrboom"              "mrboom"              "#fb923c" "#7c2d12" (:en "8P Arena Bomber"      :zh "八人炸弹竞技")))
  "Curated cover slug, accent palette, and bilingual genre per `egfx-retro' ID.")

(defun egfx-arcade--collect-retro ()
  "Collect all curated free/open-source games from optional L2 `egfx-retro'."
  (let ((out nil))
    (when (egfx-arcade--safe-require 'egfx-retro)
      (when (boundp 'egfx-retro-game-catalog)
        (dolist (g egfx-retro-game-catalog)
          (let* ((gid (plist-get g :id))
                 (meta (cdr (assoc gid egfx-arcade--retro-presentation)))
                 (cover-slug (or (nth 0 meta) gid))
                 (accent (or (nth 1 meta) "#818cf8"))
                 (accent2 (or (nth 2 meta) "#312e81"))
                 (genre (or (nth 3 meta) '(:en "Retro Classic" :zh "复古经典")))
                 (installed (and (fboundp 'egfx-retro-game-installed-path)
                                 (egfx-retro-game-installed-path gid)
                                 t)))
            (push (list :id (concat "retro/" gid)
                        :title (plist-get g :title)
                        :engine 'retro
                        :offline t
                        :genre genre
                        :accent accent :accent2 accent2
                        :badge (egfx-arcade--bilingual-badge "Local" "本地" genre)
                        :cover (egfx-arcade--cover-path cover-slug)
                        :installed installed
                        :key-profile 'retro
                        :summary (plist-get g :summary)
                        :goal (plist-get g :goal)
                        :controls-note (plist-get g :controls-note)
                        :install-fn (let ((id gid))
                                      (lambda () (egfx-retro-install-game id nil)))
                        :launch-fn (let ((id gid))
                                     (lambda () (egfx-retro-install-game id t))))
                  out)))))
    (nreverse out)))

(defconst egfx-arcade--webgame-palettes
  '(("slowroads"   "#38bdf8" "#0c4a6e")
    ("townscaper"  "#fb7185" "#881337")
    ("polytrack"   "#f97316" "#7c2d12")
    ("sandspiel"   "#f59e0b" "#78350f")
    ("spelunky-hd" "#fb923c" "#7c2d12")
    ("shapez"      "#34d399" "#065f46")
    ("tetrio"      "#a78bfa" "#3b0764")
    ("lichess"     "#94a3b8" "#1e293b")
    ("adarkroom"   "#cbd5e1" "#111827")
    ("hexgl"       "#22d3ee" "#164e63")
    ("2048"        "#fbbf24" "#78350f"))
  "Curated accent palette pairs for WebGL/HTML5 titles.")

(defun egfx-arcade--collect-webgames ()
  "Collect curated ad-free WebGL/HTML5 gems and offline local bundles."
  (let ((out nil))
    (dolist (g (egfx-arcade-webgame-catalog-entries))
      (let* ((gid (plist-get g :id))
             (eng (plist-get g :engine))
             (is-local (and (plist-get g :dir) t))
             (has-archive (and (stringp (plist-get g :archive-url))
                               (not (string-empty-p (plist-get g :archive-url)))))
             (offline-capable (or is-local
                                  (and has-archive
                                       (or egfx-arcade-webgame-prefer-offline
                                           (null (plist-get g :url))))))
             (is-demo (and (plist-get g :demo) t))
             (custom-pal (cdr (assoc gid egfx-arcade--webgame-palettes)))
             (lbl-en (cond (offline-capable "Local")
                           (is-demo "Web Demo")
                           (t "Web")))
             (lbl-zh (cond (offline-capable "本地")
                           (is-demo "网页试玩")
                           (t "网页")))
             (pal (cond
                   (custom-pal      (list (nth 0 custom-pal) (nth 1 custom-pal) lbl-en lbl-zh))
                   (is-local        '("#4ade80" "#14532d" "Local" "本地"))
                   ((eq eng 'webgl) (list "#38bdf8" "#0c4a6e" lbl-en lbl-zh))
                   (t               (list "#60a5fa" "#1e3a8a" lbl-en lbl-zh))))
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
                    :offline offline-capable
                    :demo is-demo
                    :genre genre
                    :accent (nth 0 pal) :accent2 (nth 1 pal)
                    :badge (egfx-arcade--bilingual-badge (nth 2 pal) (nth 3 pal) genre)
                    :cover (egfx-arcade--cover-path gid)
                    :installed (if offline-capable is-local t)
                    :summary (plist-get g :summary)
                    :goal (plist-get g :goal)
                    :controls controls
                    :controls-note ctrl-note
                    :install-fn (when has-archive
                                  (let ((id gid))
                                    (lambda () (egfx-arcade-webgame-install id nil))))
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
