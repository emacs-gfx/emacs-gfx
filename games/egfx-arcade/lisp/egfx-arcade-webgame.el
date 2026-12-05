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
     :genre "3D 禅意驾驶"
     :url "https://slowroads.io/"
     :summary "极致氛围感的 3D 无尽风景公路驾驶，Steam 级独立审美"
     :goal "点击 begin 后沿着程序生成的山谷、海岸与暮色公路自由巡航，也可随时切换天气、时段与载具。"
     :controls (("↑ / ↓" . "油门加速 / 刹车倒车")
                ("← / →" . "左右转向")
                ("Space" . "手刹漂移")
                ("C" . "切换驾驶视角")
                ("R" . "重置回到公路")
                ("ESC" . "归还焦点给 Emacs")))
    (:id "townscaper"
     :title "Townscaper"
     :engine webgl
     :genre "治愈海岛建造"
     :url "https://oskarstalberg.com/Townscaper/"
     :summary "Oskar Stålberg 经典治愈系海岛小镇建造，随手点出童话水城"
     :goal "在平静海面上随心点击建造彩色欧式小屋、拱桥、灯塔与庭院，算法自动生成绝美建筑细节。"
     :controls (("鼠标左键" . "在海面或屋顶建造房屋")
                ("鼠标右键" . "拆除当前方块")
                ("拖拽画面" . "自由旋转俯瞰视角")
                ("滚轮" . "缩放镜头")
                ("左侧色盘" . "切换建筑配色")
                ("ESC" . "归还焦点给 Emacs")))
    (:id "shapez"
     :title "shapez"
     :engine html5
     :genre "极简工厂自动化"
     :url "https://shapez.io/"
     :summary "Steam 好评如潮的极简几何工厂自动化解谜（右上角可切中文）"
     :goal "开采几何图形、搭建传送带与切割/旋转/染色流水线，持续向中央枢纽输送目标图形升级。"
     :controls (("方向键 / 鼠标拖拽" . "平移工厂画布")
                ("滚轮" . "自由缩放地图")
                ("鼠标左键 / 右键" . "放置建筑 / 拆除建筑")
                ("R" . "顺时针旋转建筑方向")
                ("1 - 9" . "快速切换传送带与机器")
                ("ESC" . "归还焦点给 Emacs")))
    (:id "tetrio"
     :title "TETR.IO"
     :engine webgl
     :genre "现代方块竞技"
     :url "https://tetr.io/"
     :summary "极简暗黑美学的顶级现代俄罗斯方块，零广告、支持单人 40 行与禅模式"
     :goal "点击 JOIN 匿名进入（无需注册），选择 SOLO 单人模式体验 40 LINES 竞速、BLITZ 或 ZEN 无限消除。"
     :controls (("← / →" . "左右移动方块")
                ("↓" . "软降加速")
                ("Space" . "硬降瞬间落底")
                ("↑ / X" . "顺时针旋转")
                ("Z" . "逆时针旋转")
                ("C / Shift" . "暂存方块（Hold）")))
    (:id "lichess"
     :title "Lichess"
     :engine html5
     :genre "国际象棋"
     :url "https://lichess.org/"
     :summary "全球口碑最佳的零广告开源国际象棋，支持 1 秒匹配或挑战 Stockfish AI"
     :goal "点击右侧 Play against computer 立即人机对弈，或选时间制与全球棋手无广告快棋对战。"
     :controls (("鼠标左键拖拽/点击" . "选中棋子并落子")
                ("鼠标右键拖拽" . "在棋盘画战术箭头")
                ("方向键 ← / →" . "复盘前进/回退着法")
                ("ESC" . "归还焦点给 Emacs")))
    (:id "2048"
     :title "2048"
     :engine html5
     :genre "数字滑块解谜"
     :url "https://play2048.co/"
     :summary "Gabriele Cirulli 原版极简数字滑块，温润配色、丝滑动画、方向键即玩"
     :goal "用方向键滑动全部数字方块，相同数字相撞合并翻倍，挑战合成 2048 乃至更高分数。"
     :controls (("↑ / ↓ / ← / →" . "向四个方向滑动合并数字")
                ("点击 New Game" . "重新开局")
                ("ESC" . "归还焦点给 Emacs"))))
  "Curated boutique catalog of high-aesthetic ad-free WebGL/HTML5 games."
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
                        :genre "本地 Web 包"
                        :dir entry
                        :summary (format "本地 HTML5/WASM 离线包 (%s)" name))
                  found)))))
    (append (nreverse found) (copy-sequence egfx-arcade-webgame-catalog))))

(defun egfx-arcade--wg-hl-btn (label fn help)
  "Build clickable header-line button LABEL running FN with tooltip HELP."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (let ((win (posn-window (event-start ev))))
                    (when (window-live-p win)
                      (with-selected-window win (funcall fn))))))
    (propertize label
                'face '(:weight medium)
                'mouse-face 'highlight
                'help-echo help
                'local-map map)))

(defun egfx-arcade--wg-guide-spec ()
  "Build `egfx-game-guide-show' spec plist for current webgame buffer."
  (let ((buf (current-buffer)))
    (list :title (or egfx-arcade--wg-title "WebGame")
          :goal (or egfx-arcade--wg-goal
                    "点击画面开始操作；按 ESC 可随时将键盘焦点归还给 Emacs。")
          :controls (or egfx-arcade--wg-controls
                        '(("鼠标 / 方向键" . "在游戏画面内直接操控")
                          ("ESC" . "归还焦点给 Emacs")))
          :emacs-keys '(("C-c g f" . "回到游戏") ("C-c g m" . "静音")
                        ("C-c g r" . "刷新") ("?" . "隐/显说明")
                        ("b" . "返回大厅") ("C-c g q" . "关闭"))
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
  "Render clean Chinese game HUD header-line for WebGL/HTML5 viewport."
  (let ((title (or egfx-arcade--wg-title "WebGame"))
        (eng (if egfx-arcade--wg-engine (upcase (symbol-name egfx-arcade--wg-engine)) "WEB"))
        (mute-lbl (if egfx-arcade--wg-muted "静音中" "音效")))
    (concat
     " "
     (propertize title 'face '(:weight bold :foreground "#38bdf8"))
     (propertize (format " [%s]" eng) 'face 'shadow)
     (propertize " │ " 'face 'shadow)
     (egfx-arcade--wg-hl-btn "? 玩法与按键" #'egfx-arcade--wg-toggle-guide "弹出/关闭玩法与按键说明 (?)")
     "  "
     (egfx-arcade--wg-hl-btn "▶ 聚焦操控" (lambda () (ignore-errors (egfx-browser-focus-web)))
                             "把键盘/鼠标焦点交给游戏 (ESC 退回 Emacs)")
     (propertize " │ " 'face 'shadow)
     (egfx-arcade--wg-hl-btn mute-lbl (lambda () (egfx-arcade--wg-sync-mute (not egfx-arcade--wg-muted)))
                             "静音切换 (C-c g m)")
     " "
     (egfx-arcade--wg-hl-btn "刷新" (lambda () (ignore-errors (egfx-browser-reload t)))
                             "重新加载游戏 (C-c g r)")
     " "
     (egfx-arcade--wg-hl-btn "大厅" #'egfx-game-open-hub "返回游戏大厅 (b)")
     " "
     (egfx-arcade--wg-hl-btn "关闭" (lambda () (ignore-errors (egfx-browser-close)))
                             "关闭游戏 (C-c g q)")
     (propertize " │ ESC 退回 Emacs" 'face 'shadow))))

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

(defun egfx-arcade--wg-launch (url title engine &optional server-root goal controls)
  "Open URL titled TITLE for ENGINE in a chromeless WebGame buffer.
Optional SERVER-ROOT, GOAL, and CONTROLS configure local server and popup."
  (unless (require 'egfx-browser nil t)
    (user-error "WebGL games require `egfx-browser' on `load-path'"))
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
      (let* ((srv (egfx-arcade--webgame-server-acquire dir entry))
             (root (car srv))
             (url (cdr srv))
             (label (or title (file-name-nondirectory (directory-file-name dir)))))
        (condition-case err
            (egfx-arcade--wg-launch url label 'local-web root)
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
                                            (plist-get g :genre)
                                            (plist-get g :summary))
                                    g))
                            entries))
                   (picked (completing-read "Play WebGame: " labels nil t)))
              (cdr (assoc picked labels))))))
    (if-let* ((dir (plist-get choice :dir)))
        (egfx-arcade-webgame-open-dir dir (plist-get choice :title))
      (egfx-arcade--wg-launch (plist-get choice :url)
                              (plist-get choice :title)
                              (plist-get choice :engine)
                              nil
                              (plist-get choice :goal)
                              (plist-get choice :controls)))))

(provide 'egfx-arcade-webgame)
;;; egfx-arcade-webgame.el ends here
