---
title: 高性能保留式场景协议（egfx-scene）
description: 通过 egfx-scene-apply 单次二进制增量 RPC、三层脏标记与原生文字测量驱动高密度 60 FPS 场景。
---

面向高密度画布、可滚动 GPU 文档或包含数百个动态对象的 60 FPS 画面，推荐使用 `egfx-scene-apply` 增量协议，避开每帧重传整张绘制列表的开销。

## 单次增量二进制 RPC

`egfx-scene-apply` 在单遍 Elisp 扫描中把分组、图形、阴影、文本、图片与删除指令打包成紧凑二进制流，一次 FFI 调用提交到原生 GPU 场景：

```elisp
(egfx-scene-apply
 cv
 `((:bg "#0f172a")
   (:group 1 :tx 0.0 :ty -120.0 :scale 1.0 :opacity 1.0)
   (:box 101 :group 1 :z 1 :x 40 :y 40 :w 220 :h 72
         :radius 10 :fill "#1e293b" :stroke "#38bdf8" :line-width 1.5)
   (:text 102 :group 1 :z 2 :x 58 :y 64 :size 15.0
          :color "#e2e8f0" :text "原生 CoreText / DirectWrite / Pango")))
```

支持的操作码：`:clear`、`:bg`、`:group`、`:remove-group`、`:box`、`:shadow`、`:circle`、`:line`、`:curve`、`:triangle`、`:arc`、`:pie`、`:text`、`:image`、`:remove`。

## C 端三层脏标记优化

原生场景在 C 层维护按整型 ID 索引的 O(1) 分组与图元哈希表，把渲染更新按代价拆成三档：

| 档位 | 触发条件 | 开销 |
| --- | --- | --- |
| **纯变换（`xform_gen`）** | 仅改 `:group` 的 `:tx`、`:ty`、`:scale`、`:opacity` 或 `:clip` | **O(groups)**，只更新 GPU 分组矩阵缓冲，零图元遍历、零排序 |
| **原地更新（`patch_gen`）** | 已有图元保持 `(group, z, order, kind)` 不变，仅改几何或颜色 | **O(patches)**，原地覆写单条 GPU 槽位（`gl_idx`），零重建 |
| **结构重建（`structure_gen`）** | 新增、删除图元或更改 Z 层级 / 分组归属 | 重排可见层切片并按 2 的幂复用 GPU 缓冲容量 |

### 性能实践：固定 ID 对象池

写 60 FPS 粒子、子弹或实时监控条时，预先分配固定整数 ID；回收时设为 `:opacity 0` 或移出视口，不要每帧 `:remove` 再重建，可稳稳落在 O(patches) 快路径，避免触发 `qsort` 抖动。

## 原生文字测量与系统光标

- **`egfx-measure-text`**：调用平台原生 GPU 字体引擎（`CoreText`、`Pango/Cairo` 或 `DirectWrite`）测量 UTF-8/CJK 文本并返回带缓存的逻辑像素尺寸 `(:width W :height H :ascent A :descent D)`：
  ```elisp
  (egfx-measure-text "GPU 渲染" :size 15.0 :weight 'semibold)
  ```
- **`egfx-set-cursor`**：切换画布上的系统原生鼠标光标（`default`、`hand`、`text`、`ew-resize`、`ns-resize`、`move`）。
- **`egfx-scene-stats`**：返回当前保留场景计数 `(:items N :groups G :gen K)`。
