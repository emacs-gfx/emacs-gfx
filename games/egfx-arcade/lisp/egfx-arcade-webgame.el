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
     :genre (:en "Island Builder" :zh "海岛建造")
     :url "https://oskarstalberg.com/Townscaper/"
     :summary (:en "Click on calm water to build colorful coastal towns with automatic arches, roofs, and lighthouses"
               :zh "在海面上点击砌筑彩色小镇，算法自动衔接屋檐、拱桥与灯塔")
     :goal (:en "Click on the sea to conjure cozy European cottages, stone bridges, courtyards, and lighthouses that snap together organically."
            :zh "在平静海面上点击建造欧式小屋、拱桥、灯塔与庭院，建筑细节自动生长衔接。")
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
     :summary (:en "MIT Rust/WASM falling-sand chemistry & elemental physics sandbox with fire, water, plants, and lava"
               :zh "MIT 开源 Rust/WASM 落沙物理沙盒，自由混合水火、岩浆、酸液与植物生态")
     :goal (:en "Paint with sand, water, oil, fire, plants, acid, and lava to spark chain reactions and living cellular ecosystems."
            :zh "用沙子、水、火、酸液、熔岩与种子作画，观察真实物理流动与元素连锁反应。")
     :controls (((:en "Left Drag" :zh "左键拖拽") . (:en "Paint Element" :zh "绘制元素"))
                ((:en "Toolbar" :zh "工具栏") . (:en "Pick Element & Size" :zh "切换元素与笔刷"))
                ((:en "Pause" :zh "暂停") . (:en "Freeze Physics" :zh "暂停模拟"))
                ((:en "Clear" :zh "清空") . (:en "Reset Canvas" :zh "重置画布"))
                ("ESC" . (:en "Return to Emacs" :zh "返回 Emacs"))))
    (:id "shapez"
     :title "shapez"
     :engine html5
     :genre (:en "Factory Puzzle" :zh "工厂解谜")
     :url "https://shapez.io/"
     :summary (:en "Extract geometric shapes and design automated conveyor, cutter, rotator, and painter factories"
               :zh "几何图形开采与流水线自动化解谜，搭建传送带与加工机器")
     :goal (:en "Mine shapes, lay conveyor belts, and build cutting, rotating, and painting pipelines delivering targets to the central hub."
            :zh "开采几何图形、搭建传送带与切割、旋转、染色流水线，持续向中央枢纽交付目标图形。")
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
(defvar-local egfx-arcade--wg-server-root nil)
(defvar-local egfx-arcade--wg-muted nil)
(defvar-local egfx-arcade--wg-goal nil)
(defvar-local egfx-arcade--wg-controls nil)

(defun egfx-arcade-webgame-catalog-entries ()
  "Return combined list of local bundles and curated online WebGL/HTML5 games."
  (let ((root (and (stringp egfx-arcade-webgame-directory)
                   (expand-file-name egfx-arcade-webgame-directory)))
        (found nil))
    (when (and root (file-directory-p root))
      (dolist (entry (directory-files root t "\\`[^.]"))
        (when (and (file-directory-p entry)
                   (file-readable-p (expand-file-name "index.html" entry)))
          (let ((name (file-name-nondirectory entry)))
            (push (list :id (concat "local/" name)
                        :title name
                        :engine 'local-web
                        :genre '(:en "Local Web Bundle" :zh "本地 Web 包")
                        :dir entry
                        :summary (list :en (format "Local HTML5/WASM offline bundle (%s)" name)
                                       :zh (format "本地 HTML5/WASM 离线包 (%s)" name)))
                  found)))))
    (append (nreverse found) (copy-sequence egfx-arcade-webgame-catalog))))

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
                            (cons "C-c g q" (egfx-game-t "Close" "关闭")))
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
        (sep (propertize "  │  " 'face 'shadow))
        (mute-lbl (if egfx-arcade--wg-muted
                      (egfx-game-t "Muted" "静音")
                    (egfx-game-t "Audio" "声音"))))
    (concat
     "  "
     (propertize title 'face '(:weight bold :foreground "#f8fafc"))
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
      (egfx-game-t "Close" "关闭")
      (lambda () (ignore-errors (egfx-browser-close)))
      (egfx-game-t "Close game (C-c g q)" "关闭游戏 (C-c g q)")
      '(:weight medium)))))

(defun egfx-arcade--wg-cleanup ()
  "Release localhost static HTTP server when a local webgame buffer is killed."
  (when egfx-arcade--wg-server-root
    (egfx-arcade--webgame-server-release egfx-arcade--wg-server-root)
    (setq egfx-arcade--wg-server-root nil)))

(defvar egfx-arcade-webgame-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c g f") (lambda () (interactive) (ignore-errors (egfx-browser-focus-web))))
    (define-key map (kbd "C-c g e") (lambda () (interactive) (ignore-errors (egfx-browser-focus-emacs))))
    (define-key map (kbd "C-c g m") (lambda () (interactive) (egfx-arcade--wg-sync-mute (not egfx-arcade--wg-muted))))
    (define-key map (kbd "C-c g r") (lambda () (interactive) (ignore-errors (egfx-browser-reload t))))
    (define-key map (kbd "C-c g q") (lambda () (interactive) (ignore-errors (egfx-browser-close))))
    (define-key map (kbd "C-c g ?") (lambda () (interactive) (egfx-arcade--wg-toggle-guide)))
    (define-key map (kbd "?") (lambda () (interactive) (egfx-arcade--wg-toggle-guide)))
    (define-key map (kbd "b") #'egfx-game-open-hub)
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
        (force-mode-line-update))
    (remove-hook 'kill-buffer-hook #'egfx-arcade--wg-cleanup t)))

(defun egfx-arcade--wg-launch (url title engine &optional server-root goal controls game-id)
  "Open URL titled TITLE for ENGINE in a chromeless WebGame buffer.
Optional SERVER-ROOT, GOAL, CONTROLS, and GAME-ID configure local server,
popup guide, and `egfx-game-shell' session registration."
  (unless (require 'egfx-browser nil t)
    (user-error "%s"
                (egfx-game-t
                 "WebGL games require `egfx-browser' on `load-path'"
                 "运行网页游戏需要先将 `egfx-browser' 加入 `load-path'")))
  (let* ((egfx-browser-tab-style 'none)
         (egfx-browser-dark-mode 'never)
         (egfx-browser-font-override 'never)
         (buf (egfx-browser-open-in-profile egfx-arcade-webgame-profile url)))
    (with-current-buffer buf
      (rename-buffer (generate-new-buffer-name (format "*egfx-webgame: %s*" title)))
      (setq egfx-arcade--wg-title title
            egfx-arcade--wg-engine engine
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

(defun egfx-arcade-webgame-open-dir (directory &optional title entry-file)
  "Serve local HTML5 / Godot 4 / itch.io bundle DIRECTORY over localhost HTTP.
Optional TITLE sets buffer name; ENTRY-FILE defaults to `index.html'."
  (interactive "DLocal WebGame directory: ")
  (let ((dir (expand-file-name directory)))
    (unless (file-directory-p dir)
      (user-error "Directory not found: %s" dir))
    (let* ((entry (or entry-file "index.html"))
           (idx (expand-file-name entry dir)))
      (unless (file-readable-p idx)
        (user-error "Missing %s in %s" entry dir))
      (let* ((dir-slug (file-name-nondirectory (directory-file-name dir)))
             (srv (egfx-arcade--webgame-server-acquire dir entry dir-slug))
             (root (car srv))
             (url (cdr srv))
             (label (or title dir-slug))
             (gid (concat "web/local/" dir-slug)))
        (condition-case err
            (egfx-arcade--wg-launch url label 'local-web root nil nil gid)
          (error
           (egfx-arcade--webgame-server-release root)
           (signal (car err) (cdr err))))))))

(defun egfx-arcade-webgame-play (&optional game)
  "Play a curated or locally discovered WebGL/HTML5 GAME.
GAME may be a catalog ID, title, or nil to prompt interactively."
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
                              (cons (format "%-22s [%s]  %s"
                                            (plist-get g :title)
                                            (or (egfx-game-t (plist-get g :genre)) "")
                                            (or (egfx-game-t (plist-get g :summary)) ""))
                                    g))
                            entries))
                   (picked (completing-read
                            (egfx-game-t "Play WebGame: " "选择网页游戏: ")
                            labels nil t)))
              (cdr (assoc picked labels))))))
    (if-let* ((dir (plist-get choice :dir)))
        (egfx-arcade-webgame-open-dir dir (plist-get choice :title))
      (egfx-arcade--wg-launch (plist-get choice :url)
                              (plist-get choice :title)
                              (plist-get choice :engine)
                              nil
                              (plist-get choice :goal)
                              (plist-get choice :controls)
                              (concat "web/" (plist-get choice :id))))))

(provide 'egfx-arcade-webgame)
;;; egfx-arcade-webgame.el ends here
