---
title: 纯 Elisp 交互画布（egfx-canvas）
description: 挂载画布、保留式图元、自动避让连线、相机平移缩放与 60 FPS 纯 Elisp 动画。
---

`egfx-canvas` 是面向日常 Emacs 扩展与可视化工具的主入口，无需写一行 C 或着色器即可在窗口或正文中构建 60 FPS 交互画布。

## 创建与挂载画布

用 `egfx-canvas` 一步完成创建与挂载：

```elisp
(require 'egfx)

;; 内嵌在光标处（默认）
(egfx-canvas :columns 64 :rows 18 :background "#0f172a")

;; 铺满当前 Emacs window，开启拖拽平移与光标中心缩放
(egfx-canvas :in (selected-window)
             :margins '(8 8 8 8)
             :background "#0f172a"
             :pan t :zoom t)

;; 附着到 overlay、frame 或自定义布局回调
(egfx-canvas :in my-overlay)
(egfx-canvas :in (list :rect-fn #'my-rect-fn :buffer (current-buffer)))
```

需要作用域自动清理时用 `egfx-with-canvas`；手动关闭调用 `(egfx-close cv)`。杀掉所属 buffer 也会自动清理全部动画与底层资源。

## 保留式图元与自动连线

在 `egfx-batch` 中批量写入图元，合并为单次 GPU 提交：

```elisp
(let ((cv (egfx-canvas :in (selected-window)
                       :background "#0f172a"
                       :pan t :zoom t)))
  (egfx-batch cv
    (egfx-add cv 'parse :box :at '(60 80) :size '(180 68) :radius 10
              :fill "#1e293b" :stroke "#38bdf8" :line-width 2
              :text "语法解析" :subtext "parser.el"
              :draggable t
              :hover-style '(:fill "#263449" :stroke "#7dd3fc")
              :focus-style '(:stroke "#f59e0b" :line-width 3)
              :on-click (lambda (ev) (message "点击了 %s" (plist-get ev :id))))
    (egfx-add cv 'render :box :at '(340 120) :size '(180 68) :radius 10
              :fill "#1e293b" :stroke "#22c55e" :line-width 2
              :text "GPU 渲染" :subtext "egfx-canvas"
              :draggable t
              :hover-style '(:fill "#263449"))
    (egfx-connect cv 'e1 'parse 'render :curve t :arrow t)))
```

支持的图元类型：`:box`、`:circle`、`:line`、`:polyline`、`:curve`、`:triangle`、`:polygon`、`:arc`、`:pie`、`:text` 与 `:image`（支持 `:file` 路径或原始 `:rgba` 字节 + `:img-size`，可选 `:radius` 与 `:opacity`）。

## 相机与 Emacs 优先焦点

- 传 `:pan t` 与 `:zoom t` 即可开启拖动画布平移和光标锚定缩放。
- 用 `(egfx-camera cv)`、`(egfx-camera cv :x 0 :y 0 :zoom 1.0)` 或 `(egfx-camera cv :center-on 'parse)` 查询或定位视角。
- 默认 `:key-mode 'emacs` 保持全部 Emacs 快捷键畅通；在 buffer 按键表把 `TAB` / `S-TAB` 绑到 `(egfx-focus-next cv)` 与 `(egfx-focus-next cv t)` 即可全键盘切换焦点图元。

## 静息 0% 到 60 FPS 动画

- **属性补间**：`(egfx-animate cv 'parse :at '(120 180) :fill "#22c55e" :duration 0.3 :easing 'spring)` 自动以 60 FPS 补间位置、尺寸、透明度与十六进制颜色，结束后自动回收定时器。
- **自定义帧循环**：`(egfx-on-frame cv (lambda (c elapsed dt) (egfx-draw c ...)) 60)` 驱动频谱、粒子与小游戏；传入 `nil` 立即停止并回归 0% CPU。

## 直接像素流、零落盘截图与完整示例

- `egfx-present-pixels` 支持从内存字节或原始像素文件（`:file`）直接呈现 `rgba8`、`bgra8`、`rgb24`、`gray8` 画面，零 Elisp 堆分配。
- `(egfx-snapshot cv :format 'image)`（或 `'rgba8` / `'tiff`）在内存中直接抓取当前渲染画面，无需写磁盘。
- 完整的首页同款交互示例（坐标网格、径向光晕、可拖拽节点、彩色弧线箭头与 60 FPS GPU 实时频谱）位于 `packages/egfx/examples/egfx-hero-showcase.el`，加载后执行 `M-x egfx-hero-showcase` 即可运行。
