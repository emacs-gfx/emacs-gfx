;;; egfx-retro-install.el --- 1-click Libretro core & legal open-source ROM installer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Platform-aware downloader for official Libretro Buildbot cores (mGBA,
;; Snes9x, FCEUmm, TIC-80, WASM-4, 2048, etc.) and curated legal free/open-source
;; homebrew ROMs, multi-file game archives, and ROM-less fantasy/arcade cores.
;; Uses system `curl' (or Emacs `url-copy-file'), direct `file://' copy for
;; offline archives, and `unzip'/`tar' with zero extra dependencies.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url)
(require 'url-util)
(require 'egfx-game)
(require 'egfx-retro-backend)
(require 'egfx-retro-app)

(defcustom egfx-retro-buildbot-base-url
  "https://buildbot.libretro.com/nightly"
  "Base URL for official Libretro nightly core builds."
  :type 'string
  :group 'egfx-retro)

(defcustom egfx-retro-core-catalog
  '((:id "mgba"     :name "mGBA"     :system "Game Boy Advance"           :exts (".gba" ".gb" ".gbc"))
    (:id "snes9x"   :name "Snes9x"   :system "Super Nintendo"             :exts (".sfc" ".smc"))
    (:id "fceumm"   :name "FCEUmm"   :system "NES / Famicom"              :exts (".nes"))
    (:id "tic80"    :name "TIC-80"   :system "TIC-80 Fantasy Console"     :exts (".tic"))
    (:id "wasm4"    :name "WASM-4"   :system "WASM-4 Fantasy Console"     :exts (".wasm"))
    (:id "2048"     :name "2048"     :system "Built-in Puzzle (ROM-less)" :exts ())
    (:id "nxengine" :name "NXEngine" :system "Cave Story Engine"          :exts (".exe"))
    (:id "tyrquake" :name "TyrQuake" :system "Quake 1 / LibreQuake"       :exts (".pak"))
    (:id "retro8"   :name "Retro8"   :system "PICO-8 Fantasy Console"     :exts (".p8" ".png"))
    (:id "scummvm"  :name "ScummVM"  :system "Point & Click Adventures"   :exts (".scummvm" ".cpt"))
    (:id "gambatte" :name "Gambatte" :system "Game Boy / Game Boy Color"  :exts (".gb" ".gbc"))
    (:id "mrboom"   :name "Mr. Boom" :system "8-Player Bomberman (ROM-less)" :exts ()))
  "Curated catalog of official Libretro cores available for 1-click install."
  :type '(repeat plist)
  :group 'egfx-retro)

(defcustom egfx-retro-game-catalog
  '((:id "celeste-gba"
     :title "Celeste Classic"
     :core "mgba"
     :filename "Celeste-Classic.gba"
     :url "https://github.com/JeffRuLz/Celeste-Classic-GBA/releases/download/v1.2/Celeste.Classic.v1.2.Homebrew.gba"
     :license "Open-source homebrew"
     :summary (:en "Original PICO-8 pixel climber ported to GBA — precision jumps and 8-way air dashes up Celeste Mountain"
               :zh "PICO-8 原版像素攀岩动作，精准跳跃与空中冲刺攀登塞莱斯特山")
     :goal (:en "Guide Madeline up Celeste Mountain with crisp jumps and 8-way air dashes, collecting strawberries across 30 rooms."
            :zh "操控 Madeline 攀登塞莱斯特山，用跳跃与八方向冲刺跨越机关、收集草莓到达山顶。")
     :controls-note (:en "Arrows Move   Z Jump   X Dash   Enter Start"
                     :zh "↑↓←→ 移动   Z 跳跃   X 冲刺   Enter 开始"))
    (:id "apotris-gba"
     :title "Apotris"
     :core "mgba"
     :filename "Apotris.gba"
     :zip-member "Apotris.gba"
     :url "https://apotrisstorage.blob.core.windows.net/binaries/Apotris-v4.2.0GBA.zip"
     :license "Freeware / Open-source GBA Homebrew"
     :summary (:en "Modern gamepad-tuned block stacker with hold queue, ghost piece, and 12 modes including 40-line Sprint"
               :zh "面向手柄与键盘优化的现代俄罗斯方块，支持暂存、幽灵落点与多种模式")
     :goal (:en "Rotate and stack falling tetrominoes to clear lines across 12 modes including Sprint, Blitz, Dig, and Zen."
            :zh "左右移动与旋转下落方块拼满整行消除，支持暂存、落点预览与 40 行竞速等 12 种模式。")
     :controls-note (:en "← → Move   ↑ Hard Drop   ↓ Soft Drop   Z / X Rotate   Q / E Hold   Enter Start"
                     :zh "← → 移动   ↑ 硬降   ↓ 软降   Z / X 旋转   Q / E 暂存   Enter 确认"))
    (:id "cave-story"
     :title "Cave Story"
     :core "nxengine"
     :extract-dir "cave-story"
     :entry-file "CaveStory/Doukutsu.exe"
     :url "https://www.cavestory.org/downloads/cavestoryen.zip"
     :license "Freeware (Studio Pixel)"
     :summary (:en "Acclaimed indie Metroidvania action-adventure with weapon leveling, bosses, and chiptune soundtrack"
               :zh "殿堂级独立像素银河城动作冒险，武器升级系统、丰富 Boss 战与经典原声")
     :goal (:en "Explore a mysterious floating island of caves, level up your weapons with energy crystals, and rescue the Mimigas."
            :zh "探索悬浮岛屿的地下洞穴，收集经验晶体升级武器、解开谜团并守护米米加族。")
     :controls-note (:en "Arrows Move/Aim   Z Jump   X Shoot   Q / E Switch Weapon   Enter Map/Menu"
                     :zh "↑↓←→ 移动/瞄准   Z 跳跃   X 射击   Q / E 切换武器   Enter 菜单"))
    (:id "librequake"
     :title "LibreQuake"
     :core "tyrquake"
     :extract-dir "librequake"
     :entry-file "lite/id1/pak0.pak"
     :url "https://github.com/lavenderdotpet/LibreQuake/releases/download/v0.09-beta/lite.zip"
     :post-install-fn egfx-retro--ensure-librequake-colormap
     :core-options (("tyrquake_resolution" . "640x480"))
     :license "BSD-3-Clause"
     :summary (:en "Full-3D BSD-licensed open-source Quake 1 FPS campaign running at 640×480 on native TyrQuake"
               :zh "BSD 开源全 3D 雷神之锤第一人称射击战役，原生 TyrQuake 引擎 640×480 运行")
     :goal (:en "Battle through dark 3D gothic fortresses and eldritch arenas, collect heavy weapons, and locate each level's slipgate."
            :zh "穿梭哥特要塞与暗黑 3D 关卡，收集火箭筒与雷电枪击败怪物并找到传送门过关。")
     :controls-note (:en "Arrows Move/Turn   Z Fire   X Jump   Q / E Strafe   Enter Menu"
                     :zh "↑↓←→ 移动与转向   Z 开火   X 跳跃   Q / E 平移   Enter 菜单"))
    (:id "celeste2-pico8"
     :title "Celeste Classic 2"
     :core "retro8"
     :extract-dir "celeste2-pico8"
     :entry-file "Celeste2-main/celeste2-retro8.p8"
     :url "https://github.com/EXOK/Celeste2/archive/refs/heads/main.zip"
     :post-install-fn egfx-retro--build-celeste2-retro8-cart
     :license "Freeware / Open Source (EXOK Games)"
     :summary (:en "Official PICO-8 sequel by EXOK Games — Lani's Trek swaps the air dash for a snappy grappling hook"
               :zh "EXOK 官方 PICO-8 续作《拉尼的旅途》，用抓钩摆荡取代冲刺的硬核像素攀岩")
     :goal (:en "Guide Lani across treacherous chasms using her grappling hook to latch onto walls, chests, and snowballs."
            :zh "操控 Lani 挥出抓钩勾住岩壁、宝箱与雪球，在全新的 PICO-8 关卡中挑战高难度攀登。")
     :controls-note (:en "Arrows Move   Z Jump   X Grapple Hook   Enter Pause/Start"
                     :zh "↑↓←→ 移动   Z 跳跃   X 发射抓钩   Enter 开始/暂停"))
    (:id "beneath-a-steel-sky"
     :title "Beneath a Steel Sky"
     :core "scummvm"
     :extract-dir "beneath-a-steel-sky"
     :entry-file "bass-cd-1.2/sky.scummvm"
     :url "https://downloads.scummvm.org/frs/extras/Beneath%20a%20Steel%20Sky/bass-cd-1.2.zip"
     :post-install-file ("bass-cd-1.2/sky.scummvm" . "sky\n")
     :core-options (("scummvm_video_hw_acceleration" . "disabled"))
     :license "Freeware (Revolution Software)"
     :summary (:en "Classic full-voice cyberpunk point-and-click adventure designed with Watchmen artist Dave Gibbons"
               :zh "经典全语音赛博朋克点击式冒险名作，由《守望者》画师 Dave Gibbons 联合打造")
     :goal (:en "Escape security forces in dystopian Union City alongside your sarcastic robot Joey and uncover the secret of LINC."
            :zh "与毒舌机器人 Joey 搭档逃离反乌托邦联合城的追捕，调查庞大中央电脑 LINC 的秘密。")
     :controls-note (:en "Mouse / Arrows Cursor   Left Click / Z Walk & Look   Right Click / X Use   Enter Skip"
                     :zh "鼠标 / 方向键 移动光标   左键 / Z 移动与查看   右键 / X 交互使用   Enter 跳过"))
    (:id "tobu-tobu-girl-dx"
     :title "Tobu Tobu Girl Deluxe"
     :core "gambatte"
     :filename "Tobu-Tobu-Girl-Deluxe.gbc"
     :url "https://raw.githubusercontent.com/gbdev/database/master/entries/tobutobugirldeluxe/tobudx.gb"
     :license "MIT / CC-BY-4.0 (Tangram Games)"
     :summary (:en "Vibrant Game Boy Color arcade climber — bounce off sky creatures and dash upward to rescue your floating cat"
               :zh "色彩明快的 GBC 精品街机攀登，踩踏空中生物并冲刺升空营救飘走的猫咪")
     :goal (:en "Chain stomps, double-jumps, and dashes to climb into the stratosphere before the timer runs out."
            :zh "在倒计时归零前连续踩踏云端生物并施展冲刺，一路跃升至平流层救回你的猫咪。")
     :controls-note (:en "← → Move   Z Jump / Flap   X Dash   Enter Start"
                     :zh "← → 左右移动   Z 跳跃 / 扑翼   X 冲刺   Enter 开始"))
    (:id "ucity-gbc"
     :title "uCity"
     :core "gambatte"
     :filename "uCity.gbc"
     :url "https://github.com/AntonioND/ucity/releases/download/v1.3/ucity.gbc"
     :license "GPL-3.0 (Antonio Niño Díaz)"
     :summary (:en "Open-source SimCity-style city builder for Game Boy Color with power grids, traffic, taxes, and disasters"
               :zh "GPL 开源 GBC 城市建造模拟，涵盖电力管网、交通规划、税率调节与灾害应对")
     :goal (:en "Zone residential, commercial, and industrial districts, wire power plants, and balance your growing city's budget."
            :zh "规划住宅、商业与工业区，铺设道路与发电厂，平衡财政预算打造繁荣大都市。")
     :controls-note (:en "Arrows Move Cursor   X Build / Confirm   Z Cancel / Back   Tab Menu   Enter Pause"
                     :zh "↑↓←→ 移动光标   X 建造/确认   Z 取消/返回   Tab 工具菜单   Enter 暂停"))
    (:id "mrboom"
     :title "Mr. Boom"
     :core "mrboom"
     :romless t
     :license "MIT (Remdy Software / Libretro)"
     :summary (:en "ROM-less MIT 8-player Bomberman arena supporting 4-port native gamepads, AI bots, and power-ups"
               :zh "免 ROM 开源八人炸弹人乱斗，原生支持 4 路手柄同屏对战、AI 机器人与丰富道具")
     :goal (:en "Blast brick walls to uncover speed, range, and remote-bomb upgrades, and outlast rival bombers in fast arenas."
            :zh "炸开砖块收集火力、速度与遥控炸弹道具，在快节奏竞技场中击败所有对手与 AI。")
     :controls-note (:en "Arrows Move   Z Drop Bomb   X Detonate / Kick   Enter Start   4P Gamepad Ready"
                     :zh "↑↓←→ 移动   Z 放炸弹   X 引爆/踢飞   Enter 开始   支持 4 路手柄")))
  "Curated boutique catalog of high-aesthetic free/open-source retro games."
  :type '(repeat plist)
  :group 'egfx-retro)

(defun egfx-retro--install-cores-dir ()
  "Return writable directory where `egfx-retro-install-core' stores cores."
  (let ((default-dir (expand-file-name "egfx-retro/cores" user-emacs-directory)))
    (if (stringp egfx-retro-cores-directory)
        (expand-file-name egfx-retro-cores-directory)
      (or (cl-find-if (lambda (d)
                        (and (stringp d)
                             (string-match-p "egfx-retro" d)))
                      egfx-retro-cores-directory)
          default-dir))))

(defun egfx-retro--buildbot-platform-subpath (&optional sys-type sys-config)
  "Return Libretro Buildbot platform subpath for SYS-TYPE and SYS-CONFIG."
  (let ((st (or sys-type system-type))
        (cfg (downcase (or sys-config system-configuration ""))))
    (pcase st
      ('darwin
       (if (string-match-p "aarch64\\|arm64" cfg)
           "apple/osx/arm64"
         "apple/osx/x86_64"))
      ('windows-nt
       (if (string-match-p "x86_64\\|amd64\\|64" cfg)
           "windows/x86_64"
         "windows/x86"))
      (_
       (if (string-match-p "aarch64\\|arm64" cfg)
           "linux/arm64"
         "linux/x86_64")))))

(defun egfx-retro-core-download-url (core-id &optional sys-type sys-config)
  "Return official Libretro Buildbot zip URL for CORE-ID.
Optional SYS-TYPE and SYS-CONFIG override host platform detection."
  (let* ((st (or sys-type system-type))
         (ext (pcase st
                ('darwin "dylib")
                ('windows-nt "dll")
                (_ "so")))
         (subpath (egfx-retro--buildbot-platform-subpath st sys-config))
         (base (string-remove-suffix "/" egfx-retro-buildbot-base-url)))
    (format "%s/%s/latest/%s_libretro.%s.zip" base subpath core-id ext)))

(defun egfx-retro--file-url-to-path (url)
  "Convert a `file://' URL into a local filesystem path, or nil if not `file://'.
Handles standard `file:///abs/path', `file://localhost/abs/path', and Windows
drive paths (`file:///C:/...' and `file://C:/...')."
  (when (and (stringp url)
             (string-match "\\`file://\\([^/]*\\)\\(/.*\\)\\'" url))
    (let* ((host (match-string 1 url))
           (raw (url-unhex-string (match-string 2 url))))
      (cond
       ;; Windows drive encoded in host segment: file://C:/path
       ((string-match "\\`[A-Za-z]:\\'" host)
        (concat host raw))
       ;; Windows drive encoded with leading slash: file:///C:/path
       ((and (or (string-empty-p host) (string= (downcase host) "localhost"))
             (string-match "\\`/\\([A-Za-z]:/.*\\)\\'" raw))
        (match-string 1 raw))
       ((or (string-empty-p host) (string= (downcase host) "localhost"))
        raw)
       (t (concat "//" host raw))))))

(defun egfx-retro--archive-extension (url)
  "Infer archive file extension from URL, defaulting to `.zip'."
  (let ((clean (downcase (replace-regexp-in-string "[?#].*\\'" "" (or url "")))))
    (cond
     ((string-suffix-p ".tar.gz" clean) ".tar.gz")
     ((string-suffix-p ".tgz" clean) ".tgz")
     ((string-suffix-p ".tar.xz" clean) ".tar.xz")
     ((string-suffix-p ".tar.bz2" clean) ".tar.bz2")
     ((string-suffix-p ".tar" clean) ".tar")
     (t ".zip"))))

(defun egfx-retro--download-file (url dest)
  "Download URL to local path DEST using `file://', `curl', or `url-copy-file'."
  (make-directory (file-name-directory dest) t)
  (let ((tmp (concat dest ".part"))
        (local-src (egfx-retro--file-url-to-path url)))
    (when (file-exists-p tmp) (delete-file tmp))
    (unwind-protect
        (progn
          (cond
           (local-src
            (unless (file-exists-p local-src)
              (signal 'egfx-retro-error
                      (list (format "Local archive not found: %s" local-src))))
            (copy-file local-src tmp t))
           ((executable-find "curl")
            (let ((rc (call-process (executable-find "curl") nil nil nil
                                    "-fsSL" "--connect-timeout" "15"
                                    "--max-time" "120"
                                    "-o" tmp url)))
              (unless (and (integerp rc) (= rc 0))
                (signal 'egfx-retro-error
                        (list (format "Download failed (curl exit %s): %s" rc url))))))
           (t
            (url-copy-file url tmp t)))
          (unless (and (file-exists-p tmp) (> (file-attribute-size (file-attributes tmp)) 0))
            (signal 'egfx-retro-error (list (format "Downloaded empty file from %s" url))))
          (rename-file tmp dest t)
          dest)
      (when (file-exists-p tmp)
        (ignore-errors (delete-file tmp))))))

(defun egfx-retro--tar-extract (archive-path dest-dir)
  "Extract ARCHIVE-PATH into DEST-DIR with `tar' (safe for Windows drive letters)."
  (let* ((win-bsdtar (and (eq system-type 'windows-nt)
                          (let ((sys (expand-file-name "System32/tar.exe"
                                                       (or (getenv "SystemRoot") "C:/Windows"))))
                            (and (file-executable-p sys) sys))))
         (tar (or win-bsdtar (executable-find "tar"))))
    (unless tar
      (signal 'egfx-retro-error
              '("`tar' not found to extract archive")))
    (if (and (eq system-type 'windows-nt) (not win-bsdtar))
        (call-process tar nil nil nil "--force-local" "-xf" archive-path "-C" dest-dir)
      (call-process tar nil nil nil "-xf" archive-path "-C" dest-dir))))

(defun egfx-retro--extract-archive (archive-path dest-dir &optional preserve-tree)
  "Extract ARCHIVE-PATH into DEST-DIR.
Supports `.zip' (using `unzip -o' with subdirectory tree preserved when
PRESERVE-TREE is non-nil or `-j' flat extraction when nil, falling back to
`tar -xf') and `.tar.gz' / `.tgz' / `.tar.xz' / `.tar.bz2' / `.tar' (`tar -xf')."
  (make-directory dest-dir t)
  (let* ((lower (downcase archive-path))
         (is-tar (string-match-p "\\.\\(tar\\(\\.\\(gz\\|xz\\|bz2\\)\\)?\\|tgz\\)\\'" lower))
         (rc
          (cond
           (is-tar
            (egfx-retro--tar-extract archive-path dest-dir))
           ((executable-find "unzip")
            (if preserve-tree
                (call-process (executable-find "unzip") nil nil nil
                              "-o" archive-path "-d" dest-dir)
              (call-process (executable-find "unzip") nil nil nil
                            "-o" "-j" archive-path "-d" dest-dir)))
           ((or (and (eq system-type 'windows-nt)
                     (file-executable-p (expand-file-name "System32/tar.exe"
                                                          (or (getenv "SystemRoot") "C:/Windows"))))
                (executable-find "tar"))
            (egfx-retro--tar-extract archive-path dest-dir))
           (t
            (signal 'egfx-retro-error
                    '("Neither `unzip' nor `tar' found to extract archive"))))))
    (unless (and (integerp rc) (= rc 0))
      (signal 'egfx-retro-error
              (list (format "Failed to extract %s (exit %s)" archive-path rc))))))

(defun egfx-retro--extract-zip (zip-path dest-dir)
  "Extract ZIP-PATH flat into DEST-DIR."
  (egfx-retro--extract-archive zip-path dest-dir nil))

(defun egfx-retro--roms-dir ()
  "Return expanded directory storing downloaded ROMs and game data folders."
  (expand-file-name (or egfx-retro-roms-directory "egfx-retro/roms")
                    user-emacs-directory))

(defun egfx-retro--resolve-entry-file (base-dir entry-file)
  "Locate ENTRY-FILE under BASE-DIR (directly or one top-level folder deep)."
  (when (and (stringp base-dir) (stringp entry-file)
             (not (string-empty-p entry-file))
             (file-directory-p base-dir))
    (let ((direct (expand-file-name entry-file base-dir)))
      (if (and (file-regular-p direct)
               (> (file-attribute-size (file-attributes direct)) 0))
          direct
        (catch 'found
          (dolist (child (directory-files base-dir t "\\`[^.]"))
            (when (and (file-directory-p child)
                       (not (string= (file-name-nondirectory child) "__MACOSX")))
              (let ((cand (expand-file-name entry-file child)))
                (when (and (file-regular-p cand)
                           (> (file-attribute-size (file-attributes cand)) 0))
                  (throw 'found cand)))))
          nil)))))

(defun egfx-retro--read-u32-le (str offset)
  "Read unsigned 32-bit little-endian integer from unibyte STR at OFFSET."
  (+ (aref str offset)
     (ash (aref str (+ offset 1)) 8)
     (ash (aref str (+ offset 2)) 16)
     (ash (aref str (+ offset 3)) 24)))

(defun egfx-retro--encode-u32-le (n)
  "Encode unsigned 32-bit integer N into a 4-byte little-endian unibyte string."
  (unibyte-string (logand n #xff)
                  (logand (ash n -8) #xff)
                  (logand (ash n -16) #xff)
                  (logand (ash n -24) #xff)))

(defun egfx-retro--read-file-slice (file beg end)
  "Read unibyte slice [BEG, END) from FILE."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let ((coding-system-for-read 'no-conversion))
      (insert-file-contents-literally file nil beg end))
    (buffer-string)))

(defun egfx-retro--ensure-librequake-colormap (target-dir)
  "Generate TyrQuake-compatible `pak2.pak' with 16385-byte `gfx/colormap.lmp'.
LibreQuake ships a 16384-byte `gfx/colormap.lmp', whereas TyrQuake strictly
asserts 16385 bytes (64x256 light table plus 1 fullbright index byte)."
  (when-let* ((pak0 (egfx-retro--resolve-entry-file target-dir "id1/pak0.pak")))
    (let ((pak2 (expand-file-name "pak2.pak" (file-name-directory pak0))))
      (unless (file-exists-p pak2)
        (let ((hdr (egfx-retro--read-file-slice pak0 0 12)))
          (when (and (= (length hdr) 12)
                     (string= (substring hdr 0 4) "PACK"))
            (let* ((dir-off (egfx-retro--read-u32-le hdr 4))
                   (dir-len (egfx-retro--read-u32-le hdr 8))
                   (dir (egfx-retro--read-file-slice pak0 dir-off (+ dir-off dir-len)))
                   (pos 0)
                   (found nil))
              (while (and (not found) (<= (+ pos 64) (length dir)))
                (let* ((name-raw (substring dir pos (+ pos 56)))
                       (nul (cl-position 0 name-raw))
                       (name (if nul (substring name-raw 0 nul) name-raw)))
                  (when (string= (downcase name) "gfx/colormap.lmp")
                    (let ((f-off (egfx-retro--read-u32-le dir (+ pos 56)))
                          (f-len (egfx-retro--read-u32-le dir (+ pos 60))))
                      (when (= f-len 16384)
                        (let ((slice (egfx-retro--read-file-slice
                                      pak0 f-off (+ f-off f-len))))
                          (when (= (length slice) 16384)
                            (setq found (concat slice (unibyte-string 0)))))))))
                (setq pos (+ pos 64)))
              (when found
                (let* ((entry-name "gfx/colormap.lmp")
                       (padded-name (concat entry-name
                                            (make-string (- 56 (length entry-name)) 0)))
                       (data-len (length found))
                       (pak-bytes
                        (concat "PACK"
                                (egfx-retro--encode-u32-le (+ 12 data-len))
                                (egfx-retro--encode-u32-le 64)
                                found
                                padded-name
                                (egfx-retro--encode-u32-le 12)
                                (egfx-retro--encode-u32-le data-len)))
                       (coding-system-for-write 'no-conversion))
                  (with-temp-file pak2
                    (set-buffer-multibyte nil)
                    (insert pak-bytes)))))))))))

(defun egfx-retro--build-celeste2-retro8-cart (target-dir)
  "Flatten `#include' files from EXOK `celeste2.p8' for `retro8' compatibility.
Produces a self-contained `celeste2-retro8.p8' alongside `celeste2.p8' and
translates the PICO-8 0.2.2+ bit/modulo syntax in `px9_decomp.lua' into
standard PICO-8 0.1.x Lua supported by `retro8'."
  (when-let* ((src (egfx-retro--resolve-entry-file target-dir "celeste2.p8")))
    (let* ((dir (file-name-directory src))
           (dst (expand-file-name "celeste2-retro8.p8" dir))
           (old-getval
            (concat
             "    local cache,cache_bits=0,0\n"
             "    function getval(bits)\n"
             "        if cache_bits<16 then\n"
             "            -- cache next 16 bits\n"
             "            cache+=%src>>>16-cache_bits\n"
             "            cache_bits+=16\n"
             "            src+=2\n"
             "        end\n"
             "        -- clip out the bits we want\n"
             "        -- and shift to integer bits\n"
             "        local val=cache<<32-bits>>>16-bits\n"
             "        -- now shift those bits out\n"
             "        -- of the cache\n"
             "        cache=cache>>>bits\n"
             "        cache_bits-=bits\n"
             "        return val\n"
             "    end"))
           (new-getval
            (concat
             "    local cache,cache_bits=0,0\n"
             "    function getval(bits)\n"
             "        while cache_bits<bits do\n"
             "            cache+=peek(src)*(2^cache_bits)\n"
             "            cache_bits+=8\n"
             "            src+=1\n"
             "        end\n"
             "        local m=2^bits\n"
             "        local val=cache%m\n"
             "        cache=flr(cache/m)\n"
             "        cache_bits-=bits\n"
             "        return val\n"
             "    end")))
      (with-temp-buffer
        (insert-file-contents src)
        ;; Normalize CRLF so exact block replacement works across platforms.
        (goto-char (point-min))
        (while (search-forward "\r\n" nil t)
          (replace-match "\n" t t))
        ;; Inline all `#include <file>' directives from sibling Lua modules.
        (goto-char (point-min))
        (while (re-search-forward "^#include[ \t]+\\([^ \t\r\n]+\\)[ \t]*$" nil t)
          (let* ((inc (match-string 1))
                 (inc-path (expand-file-name inc dir)))
            (when (file-readable-p inc-path)
              (let ((body (with-temp-buffer
                            (insert-file-contents inc-path)
                            (goto-char (point-min))
                            (while (search-forward "\r\n" nil t)
                              (replace-match "\n" t t))
                            (buffer-string))))
                (replace-match body t t)))))
        ;; Rewrite PICO-8 0.2.2+ operators in px9_decomp for retro8 0.1.x.
        (dolist (pair (list (cons old-getval new-getval)
                            (cons "until vv<(1<<bits)-1" "until vv<(2^bits)-1")
                            (cons "y+=x\\w" "y+=flr(x/w)")
                            (cons "x%=w" "x=x%w")))
          (goto-char (point-min))
          (while (search-forward (car pair) nil t)
            (replace-match (cdr pair) t t)))
        (write-region (point-min) (point-max) dst nil 'silent)))))

(defun egfx-retro--run-post-install (entry target-dir)
  "Run optional `:post-install-file' and `:post-install-fn' hooks on TARGET-DIR."
  (when-let* ((pfile (plist-get entry :post-install-file)))
    (when (and (consp pfile) (stringp (car pfile)) (stringp (cdr pfile)))
      (let ((out (expand-file-name (car pfile) target-dir)))
        (make-directory (file-name-directory out) t)
        (with-temp-file out
          (insert (cdr pfile))))))
  (when-let* ((pfn (plist-get entry :post-install-fn)))
    (when (functionp pfn)
      (funcall pfn target-dir))))

(defun egfx-retro--game-entry-romless-p (entry)
  "Return non-nil when catalog ENTRY declares a ROM-less core."
  (and (or (plist-get entry :romless) (plist-get entry :rom-less)) t))

(defun egfx-retro--game-content-path (entry)
  "Return installed on-disk entry file path for catalog ENTRY, or nil."
  (let ((extract-dir (plist-get entry :extract-dir))
        (entry-file (plist-get entry :entry-file))
        (filename (plist-get entry :filename))
        (roms-dir (egfx-retro--roms-dir)))
    (cond
     ((and (stringp extract-dir) (not (string-empty-p extract-dir))
           (stringp entry-file) (not (string-empty-p entry-file)))
      (egfx-retro--resolve-entry-file
       (expand-file-name extract-dir roms-dir) entry-file))
     ((and (stringp filename) (not (string-empty-p filename)))
      (let ((dest (expand-file-name filename roms-dir)))
        (when (and (file-regular-p dest)
                   (> (file-attribute-size (file-attributes dest)) 0))
          dest)))
     (t nil))))

(defun egfx-retro--find-installed-core (core-id)
  "Return installed shared-library path for CORE-ID, or nil."
  (let ((target (format "%s_libretro.%s" core-id (egfx-retro--module-extension))))
    (cl-find-if (lambda (p)
                  (string= (file-name-nondirectory p) target))
                (egfx-retro-discover-cores))))

(defun egfx-retro-game-installed-path (game-id)
  "Return installed entry path for catalog GAME-ID, `t' for ROM-less cores, or nil.
Returns non-nil only when both the matching Libretro core and game content
\(when required) are present on disk."
  (when-let* ((entry (cl-find-if (lambda (g) (equal (plist-get g :id) game-id))
                                 egfx-retro-game-catalog))
              (core-id (plist-get entry :core)))
    (when (egfx-retro--find-installed-core core-id)
      (if (egfx-retro--game-entry-romless-p entry)
          t
        (egfx-retro--game-content-path entry)))))

(defun egfx-retro-install-core (core-id &optional force)
  "Download and install official Libretro core CORE-ID from Libretro Buildbot.
When FORCE is non-nil (or with prefix arg), re-download even if installed.
Returns the installed core shared library path."
  (interactive
   (let* ((choices
           (mapcar (lambda (c)
                     (cons (format "%-8s %-10s  %s"
                                   (plist-get c :id)
                                   (plist-get c :name)
                                   (plist-get c :system))
                           (plist-get c :id)))
                   egfx-retro-core-catalog))
          (pick (completing-read
                 (egfx-game-t "Install Libretro core: " "安装 Libretro 核心: ")
                 choices nil nil)))
     (list (or (cdr (assoc pick choices)) (string-trim pick))
           current-prefix-arg)))
  (let* ((id (string-trim (format "%s" core-id)))
         (existing (and (not force) (egfx-retro--find-installed-core id))))
    (if existing
        (progn
          (message "%s" (egfx-game-t
                         (format "egfx-retro: core %s already installed at %s" id existing)
                         (format "egfx-retro：核心 %s 已安装于 %s" id existing)))
          existing)
      (let* ((dest-dir (egfx-retro--install-cores-dir))
             (ext (egfx-retro--module-extension))
             (lib-path (expand-file-name (format "%s_libretro.%s" id ext) dest-dir))
             (url (egfx-retro-core-download-url id))
             (zip-file (make-temp-file (format "egfx-retro-%s-" id) nil ".zip")))
        (unwind-protect
            (progn
              (message "%s" (egfx-game-t
                             (format "egfx-retro: downloading %s..." url)
                             (format "egfx-retro：正在下载 %s..." url)))
              (egfx-retro--download-file url zip-file)
              (egfx-retro--extract-archive zip-file dest-dir nil)
              (unless (file-exists-p lib-path)
                (signal 'egfx-retro-error
                        (list (format "Core archive did not contain %s"
                                      (file-name-nondirectory lib-path)))))
              (when (and (eq system-type 'darwin) (executable-find "codesign"))
                (ignore-errors
                  (call-process "codesign" nil nil nil "--force" "--sign" "-" lib-path)))
              (message "%s" (egfx-game-t
                             (format "egfx-retro: installed %s -> %s" id lib-path)
                             (format "egfx-retro：已安装 %s -> %s" id lib-path)))
              lib-path)
          (when (file-exists-p zip-file)
            (ignore-errors (delete-file zip-file))))))))

(defun egfx-retro-install-game (game-id &optional launch)
  "Install legal open-source game GAME-ID and its matching Libretro core.
Supports single ROM entries (`:filename' with optional `:zip-member'),
multi-file archive directories (`:extract-dir' and `:entry-file'),
optional `:post-install-file' / `:post-install-fn' setup hooks, and
ROM-less cores (`:romless t').  Any `:core-options' alist declared on the
catalog entry is applied automatically when launching.
When LAUNCH is non-nil (default when called interactively), launch the game
immediately after installation.  Returns plist `(:id ID :core PATH :rom PATH)'."
  (interactive
   (let* ((choices
           (mapcar (lambda (g)
                     (cons (format "%-30s [%s]  %s"
                                   (plist-get g :title)
                                   (plist-get g :core)
                                   (or (egfx-game-t (plist-get g :summary)) ""))
                           (plist-get g :id)))
                   egfx-retro-game-catalog))
          (pick (completing-read
                 (egfx-game-t "Install & play free retro game: " "安装并游玩免费复古游戏: ")
                 choices nil t)))
     (list (cdr (assoc pick choices)) t)))
  (let ((entry (cl-find-if (lambda (g) (equal (plist-get g :id) game-id))
                           egfx-retro-game-catalog)))
    (unless entry
      (user-error "%s" (egfx-game-t
                        (format "Unknown retro catalog game: %s" game-id)
                        (format "未知复古游戏条目：%s" game-id))))
    (let* ((core-id (plist-get entry :core))
           (core-path (egfx-retro-install-core core-id))
           (romless (egfx-retro--game-entry-romless-p entry))
           (rom-path nil))
      (unless romless
        (setq rom-path (egfx-retro--game-content-path entry))
        (unless rom-path
          (let ((extract-dir (plist-get entry :extract-dir))
                (entry-file (plist-get entry :entry-file))
                (roms-dir (egfx-retro--roms-dir))
                (url (plist-get entry :url)))
            (message "%s" (egfx-game-t
                           (format "egfx-retro: downloading %s..." (plist-get entry :title))
                           (format "egfx-retro：正在下载 %s..." (plist-get entry :title))))
            (cond
             ((and (stringp extract-dir) (not (string-empty-p extract-dir))
                   (stringp entry-file) (not (string-empty-p entry-file)))
              (let* ((target-dir (expand-file-name extract-dir roms-dir))
                     (ext (egfx-retro--archive-extension url))
                     (tmp-archive (make-temp-file "egfx-retro-pkg-" nil ext)))
                (unwind-protect
                    (progn
                      (egfx-retro--download-file url tmp-archive)
                      (egfx-retro--extract-archive tmp-archive target-dir t)
                      (egfx-retro--run-post-install entry target-dir)
                      (let ((resolved (egfx-retro--resolve-entry-file target-dir entry-file)))
                        (unless resolved
                          (signal 'egfx-retro-error
                                  (list (format "Game archive did not contain %s" entry-file))))
                        (setq rom-path resolved)))
                  (when (file-exists-p tmp-archive)
                    (ignore-errors (delete-file tmp-archive))))))
             (t
              (let* ((dest (expand-file-name (plist-get entry :filename) roms-dir))
                     (zip-member (plist-get entry :zip-member)))
                (if (and (stringp zip-member) (not (string-empty-p zip-member)))
                    (let* ((ext (egfx-retro--archive-extension url))
                           (tmp-archive (make-temp-file "egfx-retro-rom-" nil ext))
                           (tmp-dir (make-temp-file "egfx-retro-rom-dir-" t))
                           (preserve (and (string-match-p "/" zip-member) t)))
                      (unwind-protect
                          (progn
                            (egfx-retro--download-file url tmp-archive)
                            (egfx-retro--extract-archive tmp-archive tmp-dir preserve)
                            (let ((extracted (or (egfx-retro--resolve-entry-file tmp-dir zip-member)
                                                 (expand-file-name zip-member tmp-dir))))
                              (unless (file-exists-p extracted)
                                (signal 'egfx-retro-error
                                        (list (format "ROM archive did not contain %s" zip-member))))
                              (make-directory roms-dir t)
                              (copy-file extracted dest t)))
                        (when (file-exists-p tmp-archive) (ignore-errors (delete-file tmp-archive)))
                        (when (file-directory-p tmp-dir) (ignore-errors (delete-directory tmp-dir t)))))
                  (egfx-retro--download-file url dest))
                (setq rom-path dest)))))))
      (when launch
        (egfx-retro--launch-session
         core-path rom-path
         (or (plist-get entry :title) game-id)
         nil
         (plist-get entry :core-options)
         game-id))
      (list :id game-id :core core-path :rom rom-path))))

(provide 'egfx-retro-install)
;;; egfx-retro-install.el ends here
