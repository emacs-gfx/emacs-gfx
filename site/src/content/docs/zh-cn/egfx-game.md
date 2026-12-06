---
title: 用 egfx-game 开发 GPU 游戏
description: 使用 egfx-new-game 脚手架、Sprite Atlas、Tiled 地图、5×7 像素点阵字、零 GC 粒子池、egfx-game-shell、egfx-game-i18n、GPU 后处理与保存即热重载，在 Emacs Lisp 中编写 60 FPS 原生 GPU 游戏。
---

`egfx-game` 是构建在 `egfx`、`egfx-wgpu` 2.0 与 `egfx-audio` 之上的 L1 游戏框架与公共底座，内置 60 Hz 固定时间步长主循环、键盘与手柄边缘触发输入、场景栈、PNG Sprite Atlas 切片、Tiled `.tmj` 瓦片地图碰撞、5×7 像素点阵字（`egfx-game-draw-text`）、平滑跟踪与震屏摄像机、零 GC 固定粒子池、JSON 存档槽位、GPU 后处理滤镜、文件保存热重载、统一会话与老板键壳层（`egfx-game-shell`）与双语工具（`egfx-game-i18n`）。

## 1. 一键生成可运行工程

执行 `M-x egfx-new-game` 自动生成完整项目骨架：

```elisp
M-x egfx-new-game RET star-hopper RET ~/games/ RET
```

生成的目录包含：

- `star-hopper.el`：可直接运行的 `M-x star-hopper-play` 入口（调用 `egfx-game-start`）、固定步长 `:on-update`、合批渲染 `:on-draw` 与 `with-eval-after-load 'egfx-arcade` 大厅自动注册（`egfx-arcade-register-game`）。
- `assets/tuning.el`：通过 `egfx-game-watch-file` 监听的实时调参文件。
- `tests/star-hopper-tests.el`：基于 `egfx-default-backend` `'mock` 与 `egfx-game-step-once` 的无头 ERT 冒烟测试。
- `Makefile` 与 `README.md`：批处理 `compile`、`test`、`check`、`clean` 目标与使用说明。

加载 `star-hopper.el` 后执行 `M-x star-hopper-play`，即可在 Emacs 窗口内启动 60 FPS GPU 游戏。

## 2. 场景栈、固定步长与内置像素字

每个场景都是包含 `:on-enter`、`:on-update`、`:on-draw`、`:on-exit` 回调的 plist，通过 `egfx-game-push-scene`、`egfx-game-pop-scene`、`egfx-game-replace-scene` 切换：

```elisp
(require 'egfx-game)

(defun my-game-make-scene ()
  (let ((x 140.0) (y 80.0))
    (list
     :on-enter (lambda (_app)
                 (egfx-audio-start))
     :on-update (lambda (app dt)
                  (let* ((inp (egfx-game-app-input app))
                         (dx (egfx-game-axis inp 'left 'right))
                         (dy (egfx-game-axis inp 'up 'down)))
                    (setq x (+ x (* dx 120.0 dt))
                          y (+ y (* dy 120.0 dt)))
                    (when (egfx-game-action-pressed-p inp 'jump)
                      (egfx-game-camera-shake (egfx-game-app-camera app) 0.4))))
     :on-draw (lambda (_app batch)
                (egfx-game-batch-begin batch 0.08 0.10 0.16)
                (egfx-game-draw-rect batch x y 16.0 16.0 0.35 0.85 1.0 1.0)
                (egfx-game-draw-text batch "SCORE 0100" 8.0 8.0
                                     :scale 1.0 :r 0.96 :g 0.98 :b 1.0 :shadow t)))))

(egfx-game-start
 :id "custom/my-game"
 :title '(:en "My GPU Game" :zh "我的 GPU 游戏")
 :virtual-w 320 :virtual-h 180
 :postfx 'crt
 :initial-scene (my-game-make-scene))
```

`egfx-game-draw-text` 在零 GC 精灵批次内直接绘制内置 5×7 像素点阵字，支持 `:scale`、`:r/:g/:b/:a`、`:align`（`'left`/`'center`/`'right`）与 `:shadow`。

## 3. Sprite Atlas、Tiled `.tmj` 地图与碰撞

直接将 PNG 图集上传到 GPU（像素风选 `'nearest`，高清画风选 `'linear`），配合 Tiled JSON `.tmj` 地图解析与轴向分离碰撞：

```elisp
(let* ((atlas (egfx-game-atlas-load cv "/path/to/tiles.png" 18 18 'nearest))
       (tmap  (egfx-game-tilemap-load "/path/to/level1.tmj" "Solid"))
       (res   (egfx-game-move-and-collide tmap px py 12.0 16.0 vx vy dt)))
  ;; 返回 (:x X :y Y :vx VX :vy VY :grounded BOOL :ceiling BOOL :wall BOOL)
  (egfx-game-draw-tilemap batch tmap atlas cam "Solid")
  (egfx-game-draw-tile batch atlas 0 (plist-get res :x) (plist-get res :y)))
```

每帧全部精灵打包成单一可复用浮点数组提交给 `egfx-wgpu`，单次 GPU 实例化绘制最多支持 16,384 个精灵，主循环零额外内存分配。

## 4. 音频、零 GC 粒子池、存档与 GPU 后处理

- **多声道音频（`egfx-audio`）**：零外部库依赖，支持 `egfx-audio-load-wav` 加载 WAV、`egfx-audio-load-ogg` 与自动识别格式的 `egfx-audio-load-file` 加载 **OGG/Vorbis**，也支持 `egfx-audio-make-tone` 合成芯片音效，通过 `egfx-audio-play` / `egfx-audio-play-bgm` 并发混音 32 路声道。
- **零 GC 固定粒子池**：`(egfx-game-particles-make :capacity 128)` 预分配平坦浮点数组，`egfx-game-particles-burst` 爆发粒子，`egfx-game-particles-update` 原地 O(1) 交换压缩（零 cons / struct / vector 分配），`egfx-game-draw-particles` 合批绘制。
- **JSON 存档**：用 `(egfx-game-save-data "my-game" plist 1)` 与 `(egfx-game-load-data "my-game" 1)` 读写多槽位进度。
- **全屏 GPU 后处理**：运行中按 `x`（`M-x egfx-game-cycle-postfx`）即时切换 `none`、`crt`（扫描线 + 曲率）、`bloom` 与 `vignette`。

## 5. 共享壳层（`egfx-game-shell`）与双语（`egfx-game-i18n`）

`egfx-game` 为自身与全部 L2 / L3 引擎宿主（`egfx-retro`、`egfx-doom`、`egfx-bevy`、`egfx-arcade`）提供统一公共原语：

- **统一会话、时长与老板键（`egfx-game-shell`）**：`egfx-game-shell-register-session` 登记运行中的游戏 buffer，`egfx-game-shell-set-paused` 扣除暂停耗时，关闭时经 `egfx-game-playtime-hook` 自动广播游玩时长；`egfx-game-shell-boss-key` 解耦暂停并静音所有已登记会话；`egfx-game-shell-hl-button` 与 `egfx-game-shell-focus-indicator` 构造统一可点击 `header-line` 状态栏；`egfx-game-shell-grab-focus` 负责单层焦点接管。
- **轻量中英双语（`egfx-game-i18n`）**：通过 `egfx-game-language`（`'auto` / `'en` / `'zh-cn`）控制显示语言，`egfx-game-t` 解析双参文本或 `(:en "..." :zh "...")` plist，`egfx-game-format-duration` 格式化游玩时长。

## 6. Emacs 实时热重载与内置旗舰作品

通过 `egfx-game-watch-file` 监听参数文件、Tiled 地图或 WGSL 着色器：

```elisp
(egfx-game-watch-file
 app
 "/path/to/assets/tuning.el"
 (lambda (_app file)
   (load file nil t)))
```

在相邻窗口修改重力、射速或关卡布局后按 `C-x C-s`，正在以 60 FPS 运行的游戏画面立即生效，无需重启也不丢失当前进度。

![在运行中的 60 FPS egfx-game 窗口旁编辑 tuning.el 保存即时热重载](/showcase/arcade-live-coding.webp)

`egfx-game` 内置两款完整的 60 FPS GPU 旗舰作品，开箱可玩也可直接作为源码范例：

1. ***Starlight Meadow***（`M-x egfx-game-starlight-play`，实时调参 `M-x egfx-game-starlight-live-tune`）：内置 3 大主题世界（阳光草甸、暮色峡谷、星光雪峰）的 Kenney CC0 横版像素平台跳跃，包含 Tiled `.tmj` 关卡、弹簧踏板、土狼跳与跳跃缓冲、5×7 像素 HUD 横幅与芯片音乐。
2. ***Neon Survivors***（`M-x egfx-game-neon-play`，实时调参 `M-x egfx-game-neon-live-tune`）：零 GC 俯视角霓虹弹幕肉鸽，包含 4 类敌人（追击者、冲刺怪、猩红重装、紫罗兰环绕者）、第 5 波 Boss 霓虹霸主与无尽模式、HID `1`/`2`/`3` 升级三选一（射速、散射、环绕光刃）、Bloom/CRT/Vignette 后处理、实时 `assets/neon/tuning.el` 热重载与合成波配乐。

## 7. 接入 `egfx-arcade` 封面墙

通过 `with-eval-after-load` 注册，加载 `egfx-arcade` 时自动纳入 24 款作品封面墙：

```elisp
(with-eval-after-load 'egfx-arcade
  (egfx-arcade-register-game
   (list :id "game/star-hopper"
         :title "Star Hopper"
         :engine 'game
         :offline t
         :genre '(:en "2D Action" :zh "2D 动作")
         :cover "/path/to/star-hopper-cover.png" ;; 960x540 16:9 PNG
         :installed t
         :goal '(:en "Custom 60 FPS Elisp GPU title" :zh "自制 60 FPS Elisp GPU 作品")
         :summary '(:en "Built with egfx-game and registered into EGFX ARCADE"
                    :zh "基于 egfx-game 编写并注册进 EGFX ARCADE")
         :key-profile 'game
         :launch-fn (lambda () (star-hopper-play t)))))
```

完整接入规范与 960×540 封面图标准见 [Adding Games to EGFX ARCADE](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/adding-games.md)。
