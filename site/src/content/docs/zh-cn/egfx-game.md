---
title: 用 egfx-game 开发 GPU 游戏
description: 使用 egfx-new-game 脚手架、Sprite Atlas、Tiled 地图、GPU 后处理与保存即热重载，在 Emacs Lisp 中编写 60 FPS 原生 GPU 游戏。
---

`egfx-game` 是构建在 `egfx`、`egfx-wgpu` 2.0 与 `egfx-audio` 之上的 L1 通用游戏开发框架，内置 60 Hz 固定时间步长主循环、键盘与手柄边缘触发输入、场景栈、PNG Sprite Atlas 切片、Tiled `.tmj` 瓦片地图碰撞、平滑跟踪与震屏摄像机、粒子池、JSON 存档槽位、GPU 后处理滤镜与文件保存热重载。

## 1. 一键生成可运行工程

执行 `M-x egfx-new-game` 自动生成完整项目骨架：

```elisp
M-x egfx-new-game RET star-hopper RET ~/games/ RET
```

生成的目录包含：

- `star-hopper.el`：可直接运行的 `egfx-game-start` 入口、固定步长 `:on-update`、合批渲染 `:on-draw` 与 `egfx-arcade-register-game` 大厅自动注册。
- `assets/tuning.el`：通过 `egfx-game-watch-file` 监听的实时调参文件。
- `Makefile` 与 `README.md`：批处理字节编译目标与使用说明。

加载 `star-hopper.el` 后执行 `M-x star-hopper`，即可在 Emacs 窗口内启动 60 FPS GPU 游戏。

## 2. 场景栈与固定步长循环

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
                (egfx-game-draw-rect batch x y 16.0 16.0 0.35 0.85 1.0 1.0)))))

(egfx-game-start
 :id 'my-game
 :title "My GPU Game"
 :virtual-w 320 :virtual-h 180
 :postfx 'crt
 :initial-scene (my-game-make-scene))
```

## 3. Sprite Atlas、Tiled `.tmj` 地图与碰撞

直接将 PNG 图集上传到 GPU（像素风选 `'nearest`，高清画风选 `'linear`），配合 Tiled JSON `.tmj` 地图解析与轴向分离碰撞：

```elisp
(let* ((atlas (egfx-game-atlas-load cv "/path/to/tiles.png" 18 18 'nearest))
       (tmap  (egfx-game-tilemap-load "/path/to/level1.tmj" "Solid"))
       (res   (egfx-game-move-and-collide tmap px py 12.0 16.0 vx vy dt)))
  ;; 返回 (:x X :y Y :vx VX :vy VY :grounded BOOL :hit-x BOOL :hit-y BOOL)
  (egfx-game-draw-tilemap batch tmap atlas cam "Solid")
  (egfx-game-draw-tile batch atlas 0 (plist-get res :x) (plist-get res :y)))
```

每帧全部精灵打包成单一连续浮点数组提交给 `egfx-wgpu`，单次 GPU 实例化绘制最多支持 16,384 个精灵。

## 4. 音频、粒子、存档与 GPU 后处理

- **多声道音频（`egfx-audio`）**：支持 `egfx-audio-load-wav` 加载音效或 `egfx-audio-make-tone` 合成芯片音效，通过 `egfx-audio-play` / `egfx-audio-play-bgm` 并发混音 32 路声道。
- **粒子系统**：`egfx-game-particles-make` 建池，`egfx-game-particles-burst` 爆发粒子，`egfx-game-particles-update` 与 `egfx-game-draw-particles` 更新并合批绘制。
- **JSON 存档**：用 `(egfx-game-save-data "my-game" plist 1)` 与 `(egfx-game-load-data "my-game" 1)` 读写多槽位进度。
- **全屏 GPU 后处理**：运行中按 `x`（`M-x egfx-game-cycle-postfx`）即时切换 `none`、`crt`（扫描线 + 曲率）、`bloom` 与 `vignette`。

## 5. Emacs 原生实时热重载

通过 `egfx-game-watch-file` 监听参数文件、Tiled 地图或 WGSL 着色器：

```elisp
(egfx-game-watch-file
 app
 "/path/to/assets/tuning.el"
 (lambda (_app file)
   (load file nil t)))
```

在相邻窗口修改重力、跳跃初速度或关卡布局后按 `C-x C-s`，正在以 60 FPS 运行的游戏画面立即生效，无需重启也不丢失当前进度。

## 6. 接入 `egfx-arcade` 封面墙

一行注册即可把自制游戏纳入统一游戏大厅：

```elisp
(when (fboundp 'egfx-arcade-register-game)
  (egfx-arcade-register-game
   (list :id "custom/my-game"
         :title "My GPU Game"
         :engine 'game
         :offline t
         :genre "2D 动作"
         :installed t
         :goal "自制 60 FPS Elisp GPU 作品"
         :summary "基于 egfx-game 编写并注册进 EGFX ARCADE"
         :key-profile 'game
         :launch-fn #'my-game)))
```
