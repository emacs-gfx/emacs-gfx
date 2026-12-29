# Reel

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://github.com/emacs-gfx/emacs-gfx">Emacs GFX Monorepo</a>
</p>

**Reel**（`M-x reel`）面向 **GNU Emacs 29.1+**，基于 [`egaf`](../../packages/egaf) 与 [`egfx`](../../packages/egfx) 构建，集 60 FPS GPU 录屏视觉包装、丝滑 Auto-Zoom 推进运镜、离线词级听写剪片与多素材多轨非线性视频合成于一体。

## 核心能力

- **常驻 VideoToolbox 硬件帧引擎与 `mpv` 音频主时钟**：macOS 常驻 `AVAssetImageGenerator` 守护进程以毫秒级解码长视频任意时间戳精确帧，配合 `mpv` JSON IPC `time-pos` 硬件声卡时钟回授与 `j / k / l` 双向变速穿梭（`-4x` 至 `+4x`），长片预览音画零漂移。
- **三区舞台、双联切点监视器与光标遥测运镜**：左侧多素材与特效抽屉、中央 60 FPS 所见即所得监视器（支持切点出点/入点 50/50 **双联修剪对比视图**、10 款工作室渐变背景、三分构图安全框、片头片尾卡预览）与右侧四态属性检视器；录屏自动旁路采集光标点击与组合修饰键（`<video>.telemetry.jsonl`），亦可对既有视频检测画面交互热点，一键生成跟随运镜与点击波纹光圈。
- **离线 `whisper.cpp` 词级听写与「删字即剪片」**：直连本机 Metal 加速 `whisper-cli` 离线输出词级时间戳字幕并识别口癖停顿词（`嗯 / 呃 / 那个 / um / uh`）；在台词表、`C-x C-q` 原地编辑模式或 `*Reel Transcript*` 文稿 buffer（`C-c C-k` / `C-c C-c`）删句即可反向在 `V1` 执行非破坏性剃刀波纹剪除。
- **7 轨磁性吸附时间轴（`egaf-ui-timeline`）**：涵盖 `V1 视频与转场`（5 种 `xfade` 与尾部定格帧）、`A1 原声包络`、`M1 背景配乐`、`Z1 推进运镜`、`N1 聚光灯/框注/马赛克打码`、`C1 双语字幕` 与 `K1 按键气泡`，拖拽切点自动磁吸播放头与章节锚点。
- **`.cube` 3D LUT、RGB/LUFS 实时示波器与多端批量交付矩阵**：内置 3 套工作室 `.cube` 3D LUT 并支持挂载外部达芬奇 `.cube`，检视器内嵌 32 桶 RGB 分量示波器与 EBU R128 `-16 LUFS` / 真峰值表；支持**竖屏 `9:16` / 方屏 `1:1` 智能焦点重构图**（自动横向追踪运镜与光标中心）与一键后台**多平台批量交付队列**（`Q`：一次输出 16:9 母带、9:16 竖版、双比例封面、预算 GIF 与 `3x3` 分镜质检表）。

## 快速上手

```elisp
(require 'reel)

;; 打开完整三栏式 Reel 视频剪辑工作台（或右侧停靠快捷录屏侧栏）：
;; M-x reel RET
;; M-x reel-sidebar RET
```
