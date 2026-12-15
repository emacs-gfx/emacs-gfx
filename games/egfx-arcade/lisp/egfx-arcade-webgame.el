;;; egfx-arcade-webgame.el --- Curated WebGL/HTML5 game catalog & chromeless runner -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hosts curated ad-free WebGL/HTML5 games and local Godot 4 / itch.io bundles
;; inside `egfx-browser''s native OS WebView (lazy-required at launch time so
;; `egfx-arcade' remains usable even when `egfx-browser' is absent).  Uses
;; `egfx-game-guide-show' for centered controls popups and the built-in
;; COOP/COEP localhost server for local bundles.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url)
(require 'url-util)
(require 'egfx)
(require 'egfx-game)
(require 'egfx-arcade-webgame-server)

(declare-function egfx-browser-open-in-profile "egfx-browser" (profile url &optional reuse))
(declare-function egfx-browser-focus-web "egfx-browser" ())
(declare-function egfx-browser-focus-emacs "egfx-browser" ())
(declare-function egfx-browser-state "egfx-browser" (&optional buffer))
(declare-function egfx-browser-toggle-mute "egfx-browser" ())
(declare-function egfx-browser-reload "egfx-browser" (&optional ignore-cache))
(declare-function egfx-browser-close "egfx-browser" ())

(defvar egfx-browser-tab-style)
(defvar egfx-browser-dark-mode)
(defvar egfx-browser-font-override)

(defcustom egfx-arcade-webgame-directory
  (expand-file-name "egfx-webgame/games" user-emacs-directory)
  "Local directory scanned for unzipped HTML5 / Godot-Web / WASM game bundles.
Each subdirectory containing an `index.html' is discovered automatically."
  :type 'directory
  :group 'egfx-arcade)

(defcustom egfx-arcade-webgame-profile "webgames"
  "Isolated `egfx-browser' profile name storing Web/WASM game saves."
  :type 'string
  :group 'egfx-arcade)

(defcustom egfx-arcade-webgame-prefer-offline t
  "When non-nil, open-source WebGL/HTML5 titles install offline by default.
Installed bundles are served from `egfx-arcade-webgame-directory' over the
fixed-port localhost COOP/COEP server so they start instantaneously offline
and retain persistent `localStorage'/`IndexedDB' saves across Emacs restarts."
  :type 'boolean
  :group 'egfx-arcade)

(defcustom egfx-arcade-webgame-catalog
  '((:id "slowroads"
     :title "Slow Roads"
     :engine webgl
     :genre (:en "Scenic Driving" :zh "公路驾驶")
     :url "https://slowroads.io/"
     :summary (:en "Endless procedurally generated scenic valley & coastal highway driving with dynamic weather and vehicles"
               :zh "程序生成的无尽山谷与海岸公路驾驶，可自由切换天气、时段与载具")
     :goal (:en "Click begin to cruise endless procedural mountain, coastal, and sunset roads with customizable weather, time, and vehicles."
            :zh "点击 begin 后沿山谷、海岸与暮色公路自由巡航，可随时切换天气、时段与载具。")
     :controls (("↑ / ↓" . (:en "Accelerate / Brake" :zh "油门 / 刹车"))
                ("← / →" . (:en "Steer" :zh "转向"))
                ("Space" . (:en "Handbrake Drift" :zh "手刹漂移"))
                ("C" . (:en "Switch Camera" :zh "切换视角"))
                ("R" . (:en "Reset to Road" :zh "回到公路"))
                ("ESC" . (:en "Return to Emacs" :zh "返回 Emacs"))))
    (:id "townscaper"
     :title "Townscaper"
     :engine webgl
     :demo t
     :genre (:en "Island Builder" :zh "海岛建造")
     :url "https://oskarstalberg.com/Townscaper/"
     :summary (:en "Official web demo (oskarstalberg.com): click on calm water to build colorful coastal towns (full game on Steam)"
               :zh "官方免费网页试玩版（Demo）：在海面上点击砌筑彩色小镇，自动衔接屋檐、拱桥与灯塔（完整版在 Steam）")
     :goal (:en "Official online web demo: click on the sea to conjure cozy coastal cottages, bridges, and lighthouses (full version on Steam)."
            :zh "官方在线免费试玩版：在平静海面上点击建造欧式小屋、拱桥与灯塔（网格范围受限，完整版在 Steam 售卖）。")
     :controls (((:en "Left Click" :zh "左键") . (:en "Build Block" :zh "建造方块"))
                ((:en "Right Click" :zh "右键") . (:en "Remove Block" :zh "拆除方块"))
                ((:en "Drag" :zh "拖拽") . (:en "Orbit Camera" :zh "旋转视角"))
                ((:en "Scroll" :zh "滚轮") . (:en "Zoom" :zh "缩放镜头"))
                ((:en "Palette" :zh "色盘") . (:en "Switch Color" :zh "切换配色"))
                ("ESC" . (:en "Return to Emacs" :zh "返回 Emacs"))))
    (:id "polytrack"
     :title "PolyTrack"
     :engine webgl
     :genre (:en "3D Time-Trial Racer" :zh "3D 竞速赛车")
     :url "https://www.kodub.com/apps/polytrack"
     :summary (:en "TrackMania-style low-poly WebGL2 stunt racing with loops, drifts, ghost replays, and a track editor"
               :zh "低多边形 3D 竞速飞车，支持环道漂移、幽灵车竞速与自定义赛道编辑")
     :goal (:en "Blast across stunt circuits packed with loops and jumps, chase gold medals against ghost cars, or design custom tracks."
            :zh "驾驶低多边形赛车在高速环道与飞跃赛道上刷圈冲金，挑战幽灵车或自建专属赛道。")
     :controls (("W / ↑" . (:en "Accelerate" :zh "加速"))
                ("S / ↓" . (:en "Brake / Reverse" :zh "刹车 / 倒车"))
                ("A D / ← →" . (:en "Steer" :zh "左右转向"))
                ("R" . (:en "Restart Track" :zh "重开赛道"))
                ("Enter" . (:en "Respawn Checkpoint" :zh "检查点重生"))
                ("ESC" . (:en "Return to Emacs" :zh "返回 Emacs"))))
    (:id "sandspiel"
     :title "Sandspiel"
     :engine webgl
     :genre (:en "Physics Sandbox" :zh "落沙物理沙盒")
     :url "https://sandspiel.club/"
     :archive-url "https://github.com/maxbittker/sandspiel/archive/refs/heads/gh-pages.zip"
     :entry-file "index.html"
     :post-install-fn egfx-arcade--wg-patch-sandspiel
     :license "MIT (Max Bittker)"
     :summary (:en "MIT Rust/WASM falling-sand chemistry & elemental physics sandbox with fire, water, plants, and lava"
               :zh "MIT 开源 Rust/WASM 落沙物理沙盒，自由混合水火、岩浆、酸液与植物生态")
     :goal (:en "Paint with sand, water, oil, fire, plants, acid, and lava to spark chain reactions and living cellular ecosystems."
            :zh "用沙子、水、火、酸液、熔岩与种子作画，观察真实物理流动与元素连锁反应。")
     :controls (((:en "Left Drag" :zh "左键拖拽") . (:en "Paint Element" :zh "绘制元素"))
                ((:en "Toolbar" :zh "工具栏") . (:en "Pick Element & Size" :zh "切换元素与笔刷"))
                ((:en "Pause" :zh "暂停") . (:en "Freeze Physics" :zh "暂停模拟"))
                ((:en "Clear" :zh "清空") . (:en "Reset Canvas" :zh "重置画布"))
                ("ESC" . (:en "Return to Emacs" :zh "返回 Emacs"))))
    (:id "spelunky-hd"
     :title "Spelunky Classic HD"
     :engine webgl
     :genre (:en "Roguelike Platformer" :zh "洞穴探险肉鸽")
     :url "https://yancharkin.github.io/SpelunkyClassicHDhtml5/"
     :archive-url "https://github.com/yancharkin/SpelunkyClassicHDhtml5/archive/refs/heads/gh-pages.zip"
     :entry-file "index.html"
     :license "Open Source / Freeware (Derek Yu / yancharkin)"
     :summary (:en "HD HTML5/WASM port of the legendary cave-diving roguelike platformer with whips, bombs, ropes, and traps"
               :zh "经典《洞穴探险》高清 HTML5/WASM 重制版，皮鞭炸弹绳索深入随机机关地牢")
     :goal (:en "Descend randomized caverns packed with treasure, traps, and monsters using your whip, bombs, and ropes to reach the exit."
            :zh "携带皮鞭、炸弹与绳索深入随机生成的危机洞穴，搜寻宝藏躲避陷阱并抵达出口。")
     :controls (("← / → / ↑ / ↓" . (:en "Move / Climb / Look" :zh "移动 / 攀爬 / 观察"))
                ("Z" . (:en "Jump" :zh "跳跃"))
                ("X" . (:en "Whip / Use Item" :zh "挥鞭 / 使用道具"))
                ("C" . (:en "Throw Bomb" :zh "投掷炸弹"))
                ("A / Shift" . (:en "Rope / Run" :zh "抛绳 / 奔跑"))
                ("ESC" . (:en "Return to Emacs" :zh "返回 Emacs"))))
    (:id "shapez"
     :title "shapez"
     :engine html5
     :demo t
     :genre (:en "Factory Puzzle" :zh "工厂解谜")
     :url "https://shapez.io/"
     :summary (:en "Official web demo (shapez.io): extract shapes and design automated conveyor, cutter, rotator, and painter factories (full game on Steam)"
               :zh "官方免费网页试玩版（Demo）：开采几何图形并搭建传送带与加工流水线（免费试玩前 7 关，完整版在 Steam）")
     :goal (:en "Official online web demo: mine shapes and build cutting, rotating, and painting pipelines (full version on Steam)."
            :zh "官方在线免费试玩版：开采几何图形并搭建传送带与切割、旋转、染色流水线（完整版在 Steam 售卖）。")
     :controls (((:en "Arrows / Drag" :zh "方向键 / 拖拽") . (:en "Pan Canvas" :zh "平移画布"))
                ((:en "Scroll" :zh "滚轮") . (:en "Zoom Map" :zh "缩放地图"))
                ((:en "L / R Click" :zh "左键 / 右键") . (:en "Place / Delete" :zh "放置 / 拆除"))
                ("R" . (:en "Rotate Building" :zh "旋转方向"))
                ("1 - 9" . (:en "Select Machine" :zh "切换机器"))
                ("ESC" . (:en "Return to Emacs" :zh "返回 Emacs"))))
    (:id "tetrio"
     :title "TETR.IO"
     :engine webgl
     :genre (:en "Arcade Stacker" :zh "方块竞技")
     :url "https://tetr.io/"
     :summary (:en "Low-latency modern competitive block stacker featuring 40 Lines sprint, Blitz, and Zen modes"
               :zh "低延迟现代方块竞技，支持单人 40 行竞速、限时与禅模式")
     :goal (:en "Click JOIN anonymously, then pick SOLO for 40 LINES sprint, BLITZ score attack, or endless ZEN."
            :zh "点击 JOIN 匿名进入，在 SOLO 单人模式中选择 40 LINES 竞速、BLITZ 或 ZEN 无限模式。")
     :controls (("← / →" . (:en "Move Left / Right" :zh "左右移动"))
                ("↓" . (:en "Soft Drop" :zh "软降"))
                ("Space" . (:en "Hard Drop" :zh "硬降"))
                ("↑ / X" . (:en "Rotate CW" :zh "顺时针旋转"))
                ("Z" . (:en "Rotate CCW" :zh "逆时针旋转"))
                ("C / Shift" . (:en "Hold Piece" :zh "暂存方块"))))
    (:id "lichess"
     :title "Lichess"
     :engine html5
     :genre (:en "Chess" :zh "国际象棋")
     :url "https://lichess.org/"
     :summary (:en "Ad-free open-source chess platform with Stockfish AI, puzzles, game analysis, and live matches"
               :zh "无广告开源国际象棋平台，支持人机对弈、复盘与在线快棋")
     :goal (:en "Pick Play against computer to challenge Stockfish, solve tactics puzzles, or analyze games."
            :zh "选择 Play against computer 与 Stockfish 对弈，或在线匹配快棋与复盘分析。")
     :controls (((:en "Left Click" :zh "左键") . (:en "Select & Move Piece" :zh "选子与落子"))
                ((:en "Right-Drag" :zh "右键拖拽") . (:en "Draw Arrows" :zh "绘制箭头"))
                ("← / →" . (:en "Step Moves" :zh "回退 / 前进着法"))
                ("ESC" . (:en "Return to Emacs" :zh "返回 Emacs"))))
    (:id "adarkroom"
     :title "A Dark Room"
     :engine html5
     :genre (:en "Minimalist RPG" :zh "极简文字生存")
     :url "https://adarkroom.doublespeakgames.com/"
     :archive-url "https://github.com/doublespeakgames/adarkroom/archive/refs/heads/main.zip"
     :entry-file "index.html"
     :post-install-fn egfx-arcade--wg-patch-adarkroom
     :license "MPL-2.0 (Doublespeak Games)"
     :summary (:en "MPL-2.0 acclaimed minimalist text survival evolving from a flickering fire into town building & ASCII exploration"
               :zh "MPL-2.0 经典极简文字生存冒险，从点燃微弱篝火逐步发展为聚落建设与荒原探索")
     :goal (:en "Stoke the fire in a cold room, gather supplies, grow a settlement, and explore a mysterious ASCII wasteland."
            :zh "在冰冷房间里添柴生火、采集资源吸引旅人共建聚落，并深入神秘的字符荒原探险。")
     :controls (((:en "Left Click" :zh "左键点击") . (:en "Stoke Fire & Manage Town" :zh "生火与建设村落"))
                ("WASD / ↑↓←→" . (:en "Explore World Map" :zh "探索荒原地图"))
                ("Space" . (:en "Confirm Event" :zh "确认事件"))
                ("ESC" . (:en "Return to Emacs" :zh "返回 Emacs"))))
    (:id "hexgl"
     :title "HexGL"
     :engine webgl
     :genre (:en "Futuristic Racer" :zh "科幻反重力赛车")
     :url "https://hexgl.bkcore.com/play/"
     :archive-url "https://github.com/BKcore/HexGL/archive/refs/heads/master.zip"
     :entry-file "index.html"
     :post-install-fn egfx-arcade--wg-patch-hexgl
     :license "MIT (Thibaut Despoulain)"
     :summary (:en "MIT open-source Wipeout-inspired futuristic WebGL anti-gravity hovercraft racer at smooth 60 FPS"
               :zh "MIT 开源未来感反重力飞艇竞速，经典 Wipeout 风格 WebGL 高速过弯体验")
     :goal (:en "Pilot an anti-gravity hovercraft along neon futuristic circuits, use airbrakes on tight corners, and hit boost pads."
            :zh "驾驶科幻反重力飞艇在霓虹赛道上高速狂飙，巧用气刹切弯并踩上加速带刷新纪录。")
     :controls (("↑ / W" . (:en "Thrust" :zh "推进加速"))
                ("← / →" . (:en "Steer Craft" :zh "左右转向"))
                ("A / D" . (:en "Left / Right Airbrake" :zh "左右气刹过弯"))
                ("R" . (:en "Restart Race" :zh "重新开始"))
                ("ESC" . (:en "Return to Emacs" :zh "返回 Emacs"))))
    (:id "2048"
     :title "2048"
     :engine html5
     :genre (:en "Number Puzzle" :zh "数字滑块")
     :url "https://play2048.co/"
     :archive-url "https://github.com/gabrielecirulli/2048/archive/refs/heads/master.zip"
     :entry-file "index.html"
     :license "MIT (Gabriele Cirulli)"
     :summary (:en "Classic 4×4 sliding tile puzzle — merge matching numbers to reach 2048 and beyond"
               :zh "经典 4×4 数字滑块合并解谜，方向键滑动合成更高数值")
     :goal (:en "Slide numbered tiles with the arrow keys to merge matching powers of two toward 2048 and a high score."
            :zh "用方向键滑动数字方块，相同数值相撞合并翻倍，合成 2048 并刷新高分。")
     :controls (("↑ ↓ ← →" . (:en "Slide & Merge Tiles" :zh "滑动合并数字"))
                ("New Game" . (:en "Restart" :zh "重新开局"))
                ("ESC" . (:en "Return to Emacs" :zh "返回 Emacs")))))
  "Curated catalog of ad-free WebGL and HTML5 games."
  :type '(repeat plist)
  :group 'egfx-arcade)

(defvar-local egfx-arcade--wg-title nil)
(defvar-local egfx-arcade--wg-engine nil)
(defvar-local egfx-arcade--wg-demo nil)
(defvar-local egfx-arcade--wg-server-root nil)
(defvar-local egfx-arcade--wg-muted nil)
(defvar-local egfx-arcade--wg-goal nil)
(defvar-local egfx-arcade--wg-controls nil)

;; ---------------------------------------------------------------------------
;; Offline HTML5 / WASM Bundle Installer & Sanitizers
;; ---------------------------------------------------------------------------

(defun egfx-arcade--wg-file-url-to-path (url)
  "Convert a `file://' URL into a local filesystem path, or nil if not `file://'."
  (when (and (stringp url)
             (string-match "\\`file://\\([^/]*\\)\\(/.*\\)\\'" url))
    (let* ((host (match-string 1 url))
           (raw (url-unhex-string (match-string 2 url))))
      (cond
       ((string-match "\\`[A-Za-z]:\\'" host)
        (concat host raw))
       ((and (or (string-empty-p host) (string= (downcase host) "localhost"))
             (string-match "\\`/\\([A-Za-z]:/.*\\)\\'" raw))
        (match-string 1 raw))
       ((or (string-empty-p host) (string= (downcase host) "localhost"))
        raw)
       (t (concat "//" host raw))))))

(defun egfx-arcade--wg-archive-extension (url)
  "Infer archive file extension from URL, defaulting to `.zip'."
  (let ((clean (downcase (replace-regexp-in-string "[?#].*\\'" "" (or url "")))))
    (cond
     ((string-suffix-p ".tar.gz" clean) ".tar.gz")
     ((string-suffix-p ".tgz" clean) ".tgz")
     ((string-suffix-p ".tar.xz" clean) ".tar.xz")
     ((string-suffix-p ".tar.bz2" clean) ".tar.bz2")
     ((string-suffix-p ".tar" clean) ".tar")
     (t ".zip"))))

(defun egfx-arcade--wg-download-file (url dest)
  "Download archive URL to DEST via `file://', `curl', or `url-copy-file'."
  (make-directory (file-name-directory dest) t)
  (let ((tmp (concat dest ".part"))
        (local-src (egfx-arcade--wg-file-url-to-path url)))
    (when (file-exists-p tmp) (delete-file tmp))
    (unwind-protect
        (progn
          (cond
           (local-src
            (unless (file-exists-p local-src)
              (user-error "Local webgame archive not found: %s" local-src))
            (copy-file local-src tmp t))
           ((executable-find "curl")
            (let ((rc (call-process (executable-find "curl") nil nil nil
                                    "-fsSL" "--retry" "3" "--retry-delay" "2"
                                    "--connect-timeout" "15" "--max-time" "180"
                                    "-o" tmp url)))
              (unless (and (integerp rc) (= rc 0))
                (error "Download failed (curl exit %s): %s" rc url))))
           (t
            (url-copy-file url tmp t)))
          (unless (and (file-exists-p tmp)
                       (> (file-attribute-size (file-attributes tmp)) 0))
            (error "Downloaded empty archive from %s" url))
          (rename-file tmp dest t)
          dest)
      (when (file-exists-p tmp)
        (ignore-errors (delete-file tmp))))))

(defun egfx-arcade--wg-extract-archive (archive-path dest-dir)
  "Extract ARCHIVE-PATH into DEST-DIR preserving directory hierarchy."
  (make-directory dest-dir t)
  (let* ((lower (downcase archive-path))
         (is-tar (string-match-p "\\.\\(tar\\(\\.\\(gz\\|xz\\|bz2\\)\\)?\\|tgz\\)\\'" lower))
         (win-bsdtar (and (eq system-type 'windows-nt)
                          (let ((sys (expand-file-name
                                      "System32/tar.exe"
                                      (or (getenv "SystemRoot") "C:/Windows"))))
                            (and (file-executable-p sys) sys))))
         (tar (or win-bsdtar (executable-find "tar")))
         (unzip (executable-find "unzip"))
         (rc
          (cond
           ((and is-tar tar)
            (if (and (eq system-type 'windows-nt) (not win-bsdtar))
                (call-process tar nil nil nil "--force-local" "-xf" archive-path "-C" dest-dir)
              (call-process tar nil nil nil "-xf" archive-path "-C" dest-dir)))
           ((and (not is-tar) unzip)
            (call-process unzip nil nil nil "-o" archive-path "-d" dest-dir))
           (tar
            (if (and (eq system-type 'windows-nt) (not win-bsdtar))
                (call-process tar nil nil nil "--force-local" "-xf" archive-path "-C" dest-dir)
              (call-process tar nil nil nil "-xf" archive-path "-C" dest-dir)))
           (t
            (error "Neither `unzip' nor `tar' found to extract webgame archive")))))
    (unless (and (integerp rc) (= rc 0))
      (error "Failed to extract %s (exit %s)" archive-path rc))))

(defun egfx-arcade--wg-unwrap-single-root (stage-dir target-dir)
  "Install extracted contents from STAGE-DIR into TARGET-DIR.
If STAGE-DIR contains a single top-level directory (as in GitHub archive zips),
promote that directory to TARGET-DIR cleanly."
  (let* ((children (cl-remove-if
                    (lambda (p)
                      (let ((bn (file-name-nondirectory p)))
                        (or (member bn '("." ".." "__MACOSX"))
                            (string-prefix-p "." bn))))
                    (directory-files stage-dir t)))
         (source (if (and (= (length children) 1)
                          (file-directory-p (car children)))
                     (car children)
                   stage-dir)))
    (make-directory (file-name-directory (directory-file-name target-dir)) t)
    (when (file-exists-p target-dir)
      (delete-directory target-dir t))
    (condition-case nil
        (rename-file source target-dir t)
      (error
       (copy-directory source target-dir t t nil)))
    target-dir))

(defun egfx-arcade--wg-rewrite-file (file fn)
  "Apply transformation FN to buffer text of FILE when readable."
  (when (and (stringp file) (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file)
      (funcall fn)
      (write-region (point-min) (point-max) file nil 'silent))))

(defun egfx-arcade--wg-patch-sandspiel (bundle-dir)
  "Make Sandspiel bundle self-contained and ad-free under `/games/sandspiel/'."
  (egfx-arcade--wg-rewrite-file
   (expand-file-name "index.html" bundle-dir)
   (lambda ()
     ;; Strip external ads, analytics, and remote fonts blocked by COEP/offline mode.
     (dolist (rx '("<script[^>]*adsbygoogle[^>]*>.*?</script>"
                   "<script[^>]*>[^<]*adsbygoogle[^<]*</script>"
                   "<ins[^>]*adsbygoogle[^>]*>.*?</ins>"
                   "<script[^>]*googletagmanager[^>]*>.*?</script>"
                   "<script[^>]*>[^<]*gtag([^<]*</script>"
                   "<script[^>]*a\\.sandspiel\\.club[^>]*>.*?</script>"
                   "<noscript>[^<]*a\\.sandspiel\\.club[^<]*</noscript>"
                   "<link[^>]*fonts\\.googleapis\\.com[^>]*>"))
       (goto-char (point-min))
       (while (re-search-forward rx nil t)
         (replace-match "" t t)))
     ;; Rewrite root-absolute URLs so assets resolve inside `/games/sandspiel/'.
     (dolist (pair '(("href=\"/" . "href=\"./")
                     ("src=\"/"  . "src=\"./")))
       (goto-char (point-min))
       (while (search-forward (car pair) nil t)
         (replace-match (cdr pair) t t)))))
  ;; Rewrite webpack publicPath `X.p="/"' -> `X.p="./"' so `.module.wasm' & chunks load locally.
  (dolist (js (directory-files bundle-dir t "\\`main[^/]*\\.js\\'"))
    (egfx-arcade--wg-rewrite-file
     js
     (lambda ()
       (goto-char (point-min))
       (while (re-search-forward "\\([A-Za-z0-9_$]+\\)\\.p=\"/\"" nil t)
         (replace-match "\\1.p=\"./\"" t))))))

(defun egfx-arcade--wg-patch-adarkroom (bundle-dir)
  "Make A Dark Room bundle load bundled `lib/jquery.min.js' immediately offline."
  (egfx-arcade--wg-rewrite-file
   (expand-file-name "index.html" bundle-dir)
   (lambda ()
     (goto-char (point-min))
     (while (re-search-forward "<script[^>]*ajax\\.googleapis\\.com[^>]*></script>" nil t)
       (replace-match "" t t))
     (goto-char (point-min))
     (while (re-search-forward "if(!window\\.jQuery)[ \t\r\n]*{" nil t)
       (replace-match "if(true){" t t)))))

(defun egfx-arcade--wg-patch-hexgl (bundle-dir)
  "Make HexGL bundle clean offline by removing analytics and remote favicon."
  (egfx-arcade--wg-rewrite-file
   (expand-file-name "index.html" bundle-dir)
   (lambda ()
     (goto-char (point-min))
     (while (search-forward "http://hexgl.bkcore.com/favicon.png" nil t)
       (replace-match "favicon.png" t t))
     (goto-char (point-min))
     (while (re-search-forward "<script[^>]*>\\(?:.\\|\n\\)*?google-analytics\\.com\\(?:.\\|\n\\)*?</script>" nil t)
       (replace-match "" t t)))))

(defun egfx-arcade--wg-find-curated (game-id)
  "Find curated entry in `egfx-arcade-webgame-catalog' matching GAME-ID or title."
  (cl-find-if (lambda (g)
                (or (equal (plist-get g :id) game-id)
                    (equal (plist-get g :title) game-id)))
              egfx-arcade-webgame-catalog))

(defun egfx-arcade-webgame-installed-dir (game-id)
  "Return local bundle directory for installed GAME-ID, or nil if absent."
  (let* ((root (and (stringp egfx-arcade-webgame-directory)
                    (expand-file-name egfx-arcade-webgame-directory)))
         (entry (egfx-arcade--wg-find-curated game-id))
         (slug (or (and entry (plist-get entry :id)) game-id))
         (entry-file (or (and entry (plist-get entry :entry-file)) "index.html"))
         (dir (and root (stringp slug) (not (string-empty-p slug))
                   (expand-file-name slug root))))
    (when (and dir
               (file-directory-p dir)
               (file-readable-p (expand-file-name entry-file dir)))
      dir)))

(defun egfx-arcade-webgame-install (game-id &optional launch force)
  "Download and install an offline HTML5/WASM bundle for curated GAME-ID.
Installs into `egfx-arcade-webgame-directory' under `<GAME-ID>/', applies any
post-install offline sanitizer, and launches over the shared fixed-port
COOP/COEP localhost server when LAUNCH is non-nil.  With FORCE (or prefix arg),
re-downloads even if already installed.  Returns the installed bundle directory."
  (interactive
   (let* ((installable (cl-remove-if-not (lambda (g) (plist-get g :archive-url))
                                         egfx-arcade-webgame-catalog))
          (choices (mapcar (lambda (g)
                             (cons (format "%-24s [%s]  %s"
                                           (plist-get g :title)
                                           (or (egfx-game-t (plist-get g :genre)) "")
                                           (or (egfx-game-t (plist-get g :summary)) ""))
                                   (plist-get g :id)))
                           installable))
          (pick (completing-read
                 (egfx-game-t "Install offline Web/WASM game: "
                              "安装离线 HTML5/WASM 游戏: ")
                 choices nil t)))
     (list (cdr (assoc pick choices)) t current-prefix-arg)))
  (let ((entry (egfx-arcade--wg-find-curated game-id)))
    (unless entry
      (user-error "Unknown curated WebGame: %s" game-id))
    (let* ((id (plist-get entry :id))
           (archive-url (plist-get entry :archive-url))
           (entry-file (or (plist-get entry :entry-file) "index.html"))
           (existing (and (not force) (egfx-arcade-webgame-installed-dir id))))
      (unless (and (stringp archive-url) (not (string-empty-p archive-url)))
        (user-error "WebGame `%s' does not provide an offline archive" id))
      (let ((bundle-dir
             (if existing
                 (progn
                   (message "%s"
                            (egfx-game-t
                             (format "egfx-arcade: %s offline bundle ready at %s"
                                     (plist-get entry :title) existing)
                             (format "egfx-arcade：%s 离线包已就绪于 %s"
                                     (plist-get entry :title) existing)))
                   existing)
               (let* ((root (expand-file-name egfx-arcade-webgame-directory))
                      (target (expand-file-name id root))
                      (ext (egfx-arcade--wg-archive-extension archive-url))
                      (tmp-archive (make-temp-file (format "egfx-wg-%s-" id) nil ext))
                      (tmp-stage (make-temp-file (format "egfx-wg-stage-%s-" id) t)))
                 (unwind-protect
                     (progn
                       (message "%s"
                                (egfx-game-t
                                 (format "egfx-arcade: downloading offline bundle for %s..."
                                         (plist-get entry :title))
                                 (format "egfx-arcade：正在下载 %s 离线包..."
                                         (plist-get entry :title))))
                       (egfx-arcade--wg-download-file archive-url tmp-archive)
                       (egfx-arcade--wg-extract-archive tmp-archive tmp-stage)
                       (egfx-arcade--wg-unwrap-single-root tmp-stage target)
                       (when-let* ((pfn (plist-get entry :post-install-fn)))
                         (when (functionp pfn)
                           (funcall pfn target)))
                       (unless (file-readable-p (expand-file-name entry-file target))
                         (error "Installed webgame archive for %s missing %s" id entry-file))
                       (message "%s"
                                (egfx-game-t
                                 (format "egfx-arcade: installed offline %s -> %s"
                                         (plist-get entry :title) target)
                                 (format "egfx-arcade：已安装离线 %s -> %s"
                                         (plist-get entry :title) target)))
                       target)
                   (when (file-exists-p tmp-archive)
                     (ignore-errors (delete-file tmp-archive)))
                   (when (file-directory-p tmp-stage)
                     (ignore-errors (delete-directory tmp-stage t))))))))
        (when launch
          (egfx-arcade--wg-open-local-entry
           bundle-dir
           (plist-get entry :title)
           entry-file
           id
           (plist-get entry :goal)
           (plist-get entry :controls)
           (concat "web/" id)))
        bundle-dir))))

(defun egfx-arcade-webgame-catalog-entries ()
  "Return combined list of local bundles and curated WebGL/HTML5 games.
Curated titles installed into `egfx-arcade-webgame-directory' attach `:dir' to
their curated manifest instead of duplicating as a separate `local/*' entry."
  (let* ((root (and (stringp egfx-arcade-webgame-directory)
                    (expand-file-name egfx-arcade-webgame-directory)))
         (curated-ids (mapcar (lambda (g) (plist-get g :id)) egfx-arcade-webgame-catalog))
         (found nil))
    (when (and root (file-directory-p root))
      (dolist (entry (directory-files root t "\\`[^.]"))
        (when (and (file-directory-p entry)
                   (file-readable-p (expand-file-name "index.html" entry)))
          (let ((name (file-name-nondirectory entry)))
            (unless (member name curated-ids)
              (push (list :id (concat "local/" name)
                          :title name
                          :engine 'local-web
                          :genre '(:en "Local Web Bundle" :zh "本地 Web 包")
                          :dir entry
                          :summary (list :en (format "Local HTML5/WASM offline bundle (%s)" name)
                                         :zh (format "本地 HTML5/WASM 离线包 (%s)" name)))
                    found))))))
    (append
     (nreverse found)
     (mapcar (lambda (g)
               (let* ((copy (copy-sequence g))
                      (inst (and (plist-get copy :archive-url)
                                 (egfx-arcade-webgame-installed-dir (plist-get copy :id)))))
                 (when inst
                   (setq copy (plist-put copy :dir inst)))
                 copy))
             egfx-arcade-webgame-catalog))))

(defun egfx-arcade--wg-resolve-controls (controls)
  "Resolve bilingual CONTROLS alist into plain `(STRING . STRING)' pairs."
  (mapcar (lambda (pair)
            (cons (or (egfx-game-t (car pair)) "")
                  (or (egfx-game-t (cdr pair)) "")))
          controls))

(defun egfx-arcade--wg-guide-spec ()
  "Build `egfx-game-guide-show' spec plist for current webgame buffer."
  (let ((buf (current-buffer)))
    (list :title (or egfx-arcade--wg-title "WebGame")
          :goal (or (egfx-game-t egfx-arcade--wg-goal)
                    (egfx-game-t
                     "Click the game canvas to play; press ESC anytime to return keyboard focus to Emacs."
                     "点击画面开始操作；按 ESC 可随时将键盘焦点归还给 Emacs。"))
          :controls (if egfx-arcade--wg-controls
                        (egfx-arcade--wg-resolve-controls egfx-arcade--wg-controls)
                      (list (cons (egfx-game-t "Mouse / Arrows" "鼠标 / 方向键")
                                  (egfx-game-t "Play directly inside the viewport"
                                               "在游戏画面内直接操控"))
                            (cons "ESC"
                                  (egfx-game-t "Return focus to Emacs"
                                               "归还焦点给 Emacs"))))
          :emacs-keys (list (cons "C-c g f" (egfx-game-t "Focus Game" "回到游戏"))
                            (cons "C-c g m" (egfx-game-t "Mute" "静音"))
                            (cons "C-c g r" (egfx-game-t "Reload" "刷新"))
                            (cons "?" (egfx-game-t "Controls" "隐/显说明"))
                            (cons "b" (egfx-game-t "Arcade" "返回大厅"))
                            (cons "q" (egfx-game-t "Quit" "退出游戏")))
          :owner buf
          :focus-fn (lambda ()
                      (when (buffer-live-p buf)
                        (with-current-buffer buf
                          (ignore-errors (egfx-browser-focus-web))))))))

(defun egfx-arcade--wg-toggle-guide ()
  "Toggle centered gameplay & controls popup for current webgame."
  (egfx-game-guide-show (egfx-arcade--wg-guide-spec) t))

(defun egfx-arcade--wg-sync-mute (muted)
  "Apply MUTED state to current webgame buffer via `egfx-browser'."
  (when (fboundp 'egfx-browser-state)
    (let* ((st (ignore-errors (egfx-browser-state (current-buffer))))
           (cur (and (plist-get st :muted) t))
           (want (and muted t)))
      (unless (eq cur want)
        (ignore-errors (egfx-browser-toggle-mute)))
      (setq egfx-arcade--wg-muted want)
      (force-mode-line-update)
      want)))

(defun egfx-arcade--wg-mute-all (muted)
  "Apply global Boss Key MUTED state to all live webgame buffers."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (bound-and-true-p egfx-arcade-webgame-mode)
          (egfx-arcade--wg-sync-mute muted))))))

(with-eval-after-load 'egfx-audio
  (add-hook 'egfx-audio-mute-hook #'egfx-arcade--wg-mute-all))

(defun egfx-arcade--wg-header-line ()
  "Render restrained product-grade HUD in `header-line' for webgame viewport."
  (let ((title (or egfx-arcade--wg-title "WebGame"))
        (demo-tag (when egfx-arcade--wg-demo
                    (concat " "
                            (propertize (egfx-game-t "[Web Demo]" "[网页试玩]")
                                        'face '(:foreground "#7dd3fc")))))
        (sep (propertize "  │  " 'face 'shadow))
        (mute-lbl (if egfx-arcade--wg-muted
                      (egfx-game-t "Muted" "静音")
                    (egfx-game-t "Audio" "声音"))))
    (concat
     "  "
     (propertize title 'face '(:weight bold :foreground "#f8fafc"))
     (or demo-tag "")
     sep
     (egfx-game-shell-hl-button
      (egfx-game-t "Focus" "聚焦")
      (lambda () (ignore-errors (egfx-browser-focus-web)))
      (egfx-game-t "Focus web viewport; press ESC to return to Emacs (C-c g f)"
                   "切入网页操控，按 ESC 返回 Emacs (C-c g f)")
      '(:weight medium))
     "  "
     (egfx-game-shell-hl-button
      (egfx-game-t "Reload" "刷新")
      (lambda () (ignore-errors (egfx-browser-reload t)))
      (egfx-game-t "Reload page (C-c g r)" "重新加载 (C-c g r)")
      '(:weight medium))
     "  "
     (egfx-game-shell-hl-button
      mute-lbl
      (lambda () (egfx-arcade--wg-sync-mute (not egfx-arcade--wg-muted)))
      (egfx-game-t "Toggle mute (C-c g m)" "切换静音 (C-c g m)")
      (if egfx-arcade--wg-muted 'warning '(:weight medium)))
     sep
     (egfx-game-shell-hl-button
      (egfx-game-t "Guide" "说明")
      #'egfx-arcade--wg-toggle-guide
      (egfx-game-t "Controls guide (?)" "操作说明 (?)")
      '(:weight medium))
     "  "
     (egfx-game-shell-hl-button
      (egfx-game-t "Hub" "返回")
      #'egfx-game-open-hub
      (egfx-game-t "Return to Arcade hub (b)" "返回游戏库 (b)")
      '(:weight medium))
     "  "
     (egfx-game-shell-hl-button
      (egfx-game-t "Quit" "退出")
      #'egfx-game-shell-quit
      (egfx-game-t "Quit game (q)" "退出游戏 (q)")
      '(:weight medium)))))

(defvar egfx-arcade--wg-gp-timer nil
  "Lightweight timer polling Home / Select+Start while a WebGame is active.")

(defvar egfx-arcade--wg-gp-prev-buttons nil
  "Previous gamepad button state per pad index for WebGame shell chords.")

(defun egfx-arcade--wg-live-visible-buffer ()
  "Return the currently visible `egfx-arcade-webgame-mode' buffer, or nil."
  (let ((sel-buf (window-buffer (selected-window))))
    (cond
     ((and (buffer-live-p sel-buf)
           (buffer-local-value 'egfx-arcade-webgame-mode sel-buf))
      sel-buf)
     (t
      (cl-find-if (lambda (b)
                    (and (buffer-live-p b)
                         (buffer-local-value 'egfx-arcade-webgame-mode b)
                         (get-buffer-window b t)))
                  (buffer-list))))))

(defun egfx-arcade--wg-any-live-p ()
  "Return non-nil if any live buffer has `egfx-arcade-webgame-mode' enabled."
  (cl-some (lambda (b)
             (and (buffer-live-p b)
                  (buffer-local-value 'egfx-arcade-webgame-mode b)))
           (buffer-list)))

(defun egfx-arcade--wg-gp-poll ()
  "Poll `egfx-gamepads' for menu/hub chords while a WebGame buffer is visible."
  (if (not (egfx-arcade--wg-any-live-p))
      (egfx-arcade--wg-gp-stop)
    (when-let* ((buf (egfx-arcade--wg-live-visible-buffer))
                (pads (and (fboundp 'egfx-gamepads) (ignore-errors (egfx-gamepads)))))
      (dolist (pad pads)
        (let* ((id (or (plist-get pad :id) 0))
               (btns (plist-get pad :buttons))
               (prev (cdr (assq id egfx-arcade--wg-gp-prev-buttons))))
          (setf (alist-get id egfx-arcade--wg-gp-prev-buttons) btns)
          (dolist (b prev)
            (unless (memq b btns)
              (egfx-game-shell-handle-gamepad
               buf (list :type 'gamepad-button-up :pad id :button b)
               #'egfx-arcade--wg-toggle-guide t)))
          (dolist (b btns)
            (unless (memq b prev)
              (egfx-game-shell-handle-gamepad
               buf (list :type 'gamepad-button-down :pad id :button b)
               #'egfx-arcade--wg-toggle-guide t)))
          (when (and (fboundp 'egfx-game-guide-visible-p)
                     (egfx-game-guide-visible-p))
            (let* ((axes (plist-get pad :axes))
                   (lx (cond
                        ((vectorp axes)
                         (and (> (length axes) 0) (aref axes 0)))
                        ((and (consp axes) (keywordp (car axes)))
                         (plist-get axes :left-x))
                        ((consp axes) (car axes))
                        (t nil))))
              (when (numberp lx)
                (egfx-game-shell-handle-gamepad
                 buf (list :type 'gamepad-axis :pad id :axis 'left-x
                           :value (float lx))
                 #'egfx-arcade--wg-toggle-guide t)))))))))

(defun egfx-arcade--wg-gp-start ()
  "Start lightweight 10 Hz gamepad shell watcher for active WebGame buffers."
  (unless (or noninteractive (timerp egfx-arcade--wg-gp-timer))
    (setq egfx-arcade--wg-gp-prev-buttons nil
          egfx-arcade--wg-gp-timer
          (run-at-time 0.1 0.1 #'egfx-arcade--wg-gp-poll))))

(defun egfx-arcade--wg-gp-stop ()
  "Stop WebGame gamepad shell watcher timer."
  (when (timerp egfx-arcade--wg-gp-timer)
    (cancel-timer egfx-arcade--wg-gp-timer))
  (setq egfx-arcade--wg-gp-timer nil
        egfx-arcade--wg-gp-prev-buttons nil))

(defun egfx-arcade--wg-cleanup ()
  "Release localhost static HTTP server when a local webgame buffer is killed."
  (when egfx-arcade--wg-server-root
    (egfx-arcade--webgame-server-release egfx-arcade--wg-server-root)
    (setq egfx-arcade--wg-server-root nil))
  (let ((dying (current-buffer)))
    (unless (cl-some (lambda (b)
                       (and (not (eq b dying))
                            (buffer-live-p b)
                            (buffer-local-value 'egfx-arcade-webgame-mode b)))
                     (buffer-list))
      (egfx-arcade--wg-gp-stop))))

(defvar egfx-arcade-webgame-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c g f") (lambda () (interactive) (ignore-errors (egfx-browser-focus-web))))
    (define-key map (kbd "C-c g e") (lambda () (interactive) (ignore-errors (egfx-browser-focus-emacs))))
    (define-key map (kbd "C-c g m") (lambda () (interactive) (egfx-arcade--wg-sync-mute (not egfx-arcade--wg-muted))))
    (define-key map (kbd "C-c g r") (lambda () (interactive) (ignore-errors (egfx-browser-reload t))))
    (define-key map (kbd "C-c g q") #'egfx-game-shell-quit)
    (define-key map (kbd "C-c g ?") (lambda () (interactive) (egfx-arcade--wg-toggle-guide)))
    (define-key map (kbd "<escape>") (lambda () (interactive) (egfx-arcade--wg-toggle-guide)))
    (define-key map (kbd "?") (lambda () (interactive) (egfx-arcade--wg-toggle-guide)))
    (define-key map (kbd "b") #'egfx-game-open-hub)
    (define-key map (kbd "q") #'egfx-game-shell-quit)
    (define-key map (kbd "Q") (lambda () (interactive) (egfx-game-shell-quit t)))
    map)
  "Keymap active inside `egfx-arcade-webgame-mode' buffers.")

(define-minor-mode egfx-arcade-webgame-mode
  "Minor mode marking an `egfx-browser' buffer as a chromeless WebGame viewport."
  :lighter " WebGame"
  :keymap egfx-arcade-webgame-mode-map
  (if egfx-arcade-webgame-mode
      (progn
        (setq-local header-line-format '(:eval (egfx-arcade--wg-header-line)))
        (add-hook 'kill-buffer-hook #'egfx-arcade--wg-cleanup nil t)
        (egfx-arcade--wg-gp-start)
        (force-mode-line-update))
    (remove-hook 'kill-buffer-hook #'egfx-arcade--wg-cleanup t)
    (unless (egfx-arcade--wg-any-live-p)
      (egfx-arcade--wg-gp-stop))))

(defun egfx-arcade--wg-launch (url title engine &optional server-root goal controls game-id demo)
  "Open URL titled TITLE for ENGINE in a chromeless WebGame buffer.
Optional SERVER-ROOT, GOAL, CONTROLS, GAME-ID, and DEMO configure local
server, popup guide, `egfx-game-shell' session registration, and demo badge."
  (unless (or (require 'egfx-browser nil t)
              (and (not noninteractive)
                   (fboundp 'egfx-install-ensure)
                   (y-or-n-p
                    (egfx-game-t
                     "Install `egfx-browser' from egfx archive now? "
                     "立即从 egfx 归档源安装 `egfx-browser' 吗？ "))
                   (progn
                     (egfx-install-ensure 'egfx-browser)
                     (require 'egfx-browser nil t))))
    (user-error "%s"
                (egfx-game-t
                 "WebGL games require `egfx-browser' (run M-x egfx-install RET egfx-browser)"
                 "运行网页游戏需先安装 `egfx-browser'（执行 M-x egfx-install 选择 egfx-browser）")))
  (let* ((egfx-browser-tab-style 'none)
         (egfx-browser-dark-mode 'never)
         (egfx-browser-font-override 'never)
         (buf (egfx-browser-open-in-profile egfx-arcade-webgame-profile url)))
    (with-current-buffer buf
      (rename-buffer (generate-new-buffer-name (format "*egfx-webgame: %s*" title)))
      (setq egfx-arcade--wg-title title
            egfx-arcade--wg-engine engine
            egfx-arcade--wg-demo (and demo t)
            egfx-arcade--wg-server-root server-root
            egfx-arcade--wg-goal goal
            egfx-arcade--wg-controls controls
            egfx-arcade--wg-muted nil)
      (egfx-arcade-webgame-mode 1)
      (egfx-game-shell-register-session
       :buffer buf
       :game-id (or game-id (concat "web/" (downcase title)))
       :title title
       :mute-fn (lambda (muted)
                  (when (buffer-live-p buf)
                    (with-current-buffer buf
                      (egfx-arcade--wg-sync-mute muted))))
       :focus-fn (lambda ()
                   (when (buffer-live-p buf)
                     (with-current-buffer buf
                       (ignore-errors (egfx-browser-focus-web))))))
      (unless (or noninteractive (eq egfx-default-backend 'mock))
        (if egfx-game-guide-auto-open
            (egfx-game-guide-show (egfx-arcade--wg-guide-spec))
          (ignore-errors (egfx-browser-focus-web)))))
    buf))

(defun egfx-arcade--wg-open-local-entry (directory title entry-file slug-hint
                                                   &optional goal controls game-id)
  "Serve local bundle DIRECTORY via the fixed-port server and open WebGame."
  (let ((dir (expand-file-name directory)))
    (unless (file-directory-p dir)
      (user-error "Directory not found: %s" dir))
    (let* ((entry (or entry-file "index.html"))
           (idx (expand-file-name entry dir)))
      (unless (file-readable-p idx)
        (user-error "Missing %s in %s" entry dir))
      (let* ((dir-slug (or slug-hint (file-name-nondirectory (directory-file-name dir))))
             (srv (egfx-arcade--webgame-server-acquire dir entry dir-slug))
             (root (car srv))
             (url (cdr srv))
             (label (or title dir-slug))
             (gid (or game-id (concat "web/local/" dir-slug))))
        (condition-case err
            (egfx-arcade--wg-launch url label 'local-web root goal controls gid)
          (error
           (egfx-arcade--webgame-server-release root)
           (signal (car err) (cdr err))))))))

(defun egfx-arcade-webgame-open-dir (directory &optional title entry-file)
  "Serve local HTML5 / Godot 4 / itch.io bundle DIRECTORY over localhost HTTP.
Optional TITLE sets buffer name; ENTRY-FILE defaults to `index.html'."
  (interactive "DLocal WebGame directory: ")
  (let* ((dir (expand-file-name directory))
         (dir-slug (file-name-nondirectory (directory-file-name dir))))
    (egfx-arcade--wg-open-local-entry dir (or title dir-slug)
                                      (or entry-file "index.html")
                                      dir-slug)))

(defun egfx-arcade-webgame-play (&optional game)
  "Play a curated or locally discovered WebGL/HTML5 GAME.
GAME may be a catalog ID, title, or nil to prompt interactively.  When GAME
is installed locally (or declares `:archive-url' with
`egfx-arcade-webgame-prefer-offline' enabled), it installs and runs offline
over the shared fixed-port COOP/COEP localhost server."
  (interactive)
  (let* ((entries (egfx-arcade-webgame-catalog-entries))
         (choice
          (if game
              (or (cl-find-if (lambda (g)
                                (or (equal (plist-get g :id) game)
                                    (equal (plist-get g :title) game)))
                              entries)
                  (user-error "Unknown WebGame: %s" game))
            (let* ((labels
                    (mapcar (lambda (g)
                              (let ((tag (concat
                                          (if (plist-get g :demo)
                                              (egfx-game-t "Web Demo · " "网页试玩 · ")
                                            "")
                                          (or (egfx-game-t (plist-get g :genre)) ""))))
                                (cons (format "%-22s [%s]  %s"
                                              (plist-get g :title)
                                              tag
                                              (or (egfx-game-t (plist-get g :summary)) ""))
                                      g)))
                            entries))
                   (picked (completing-read
                            (egfx-game-t "Play WebGame: " "选择网页游戏: ")
                            labels nil t)))
              (cdr (assoc picked labels)))))
         (gid (plist-get choice :id))
         (dir (plist-get choice :dir))
         (archive-url (plist-get choice :archive-url))
         (entry-file (or (plist-get choice :entry-file) "index.html"))
         (remote-url (plist-get choice :url)))
    (cond
     (dir
      (egfx-arcade--wg-open-local-entry
       dir
       (plist-get choice :title)
       entry-file
       (replace-regexp-in-string "\\`local/" "" gid)
       (plist-get choice :goal)
       (plist-get choice :controls)
       (if (string-prefix-p "local/" gid) (concat "web/" gid) (concat "web/" gid))))
     ((and archive-url (or egfx-arcade-webgame-prefer-offline (null remote-url)))
      (egfx-arcade-webgame-install gid t))
     (remote-url
      (egfx-arcade--wg-launch remote-url
                              (plist-get choice :title)
                              (plist-get choice :engine)
                              nil
                              (plist-get choice :goal)
                              (plist-get choice :controls)
                              (concat "web/" gid)
                              (plist-get choice :demo)))
     (t
      (user-error "WebGame `%s' has neither a local directory nor a launch URL" gid)))))

(provide 'egfx-arcade-webgame)
;;; egfx-arcade-webgame.el ends here
