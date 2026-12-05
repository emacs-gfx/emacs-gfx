---
title: 跨平台原生渲染架构
description: L0 微内核、L1 内置 GPU 渲染管线、子 frame 实时遮挡挖洞与全环境降级后端。
---

`egfx` 内部采用严格的三层架构，上层 Elisp 只需调用公开接口，完全不接触 C 指针、着色器源码或系统窗口句柄。

## 1. L0 原生宿主微内核

L0 层（`packages/egfx/native/core/`）负责托管与 Emacs 窗口、buffer 几何实时同步的操作系统子视图：

- **macOS（`egfx_host_macos.m`）**：Cocoa 子视图挂载 `CAMetalLayer`，支持 `NSTrackingCursorUpdate` 光标切换、突发表征合并呈现与 `CAShapeLayer` 奇偶遮挡挖洞。
- **Windows（`egfx_host_win32.c`）**：共享 Direct3D 11 设备（自动 WARP 回退）、经 DirectComposition 合成的 DXGI Flip-Model 交换链、`GetDpiForWindow` 多屏 DPI 对齐与 `SetWindowRgn` 裁切挖洞。
- **Linux（`egfx_host_linux.c`）**：运行时 `dlopen("libvulkan.so.1")` 加载 Vulkan 1.0+ WSI（零 `-dev` 头文件）、32 位 ARGB TrueColor X11 视图 + `XShape` 挖洞、Wayland 异步 `wl_subsurface`，兼容 GTK4 与 GTK3 窗口发现。

### 核心能力

- **局部滚动裁切与 Z 序叠放**：画布严格裁切在 window 边界内，绝不遮盖 `header-line`、`mode-line` 或相邻分屏。
- **浮动子 frame 实时挖洞**：弹出 `which-key`、`corfu`、`posframe` 或浮动 `transient` 菜单时，GPU 层与原生容器自动挖洞避让。
- **零轮询 `< 1 ms` 事件通道**：原生鼠标、滚轮、捏合缩放与原始物理按键通过 `make-pipe-process` + `env->open_channel` 直接唤醒 Emacs，零轮询定时器。
- **全环境优雅降级**：无硬件 GPU 时自动回退到 Emacs 32 `:type canvas`、内存图像、Kitty 终端协议、24 位半块字符、ASCII 或无头测试 `mock`。

## 2. L1 内置 GPU 渲染引擎

内置 `egfx-2d` 与 `pixels` 提供方严格针对 `egfx_abi.h` 编译，共用同一套平台无关 GPU 契约，底层分别落在 Metal（MSL）、Direct3D 11（HLSL SM 5.0）与 Vulkan（离线 SPIR-V）：

1. **实例化 SDF 2D 矢量通道**：解析抗锯齿矩形、圆角矩形、解析投影阴影、圆、线段、折线、三次贝塞尔曲线、三角形、耳切多边形、圆弧与扇形、线性/径向渐变，带逐图元与分组裁剪。
2. **GPU 纹理圆角图片**：内置 LRU 纹理缓存，走各平台原生图像解码（`ImageIO`、`dlopen` `GdkPixbuf`、`WIC`）与直接 RGBA8 上传。
3. **HiDPI UTF-8 / CJK 字形图集**：`2048 × 2048` 货架式字形图集与 epoch 复位恢复，调用系统原生字体引擎光栅化与测量（`CoreText`、`dlopen` `Pango`/`Cairo`、`DirectWrite`/`Direct2D`）。
4. **零每帧分配像素直传（`pixels`）**：双缓冲指针交换暂存区，支撑 60 FPS 视频帧、模拟器与外部渲染器。

## 3. 高层纯 Elisp 画布层

`lisp/egfx-canvas.el` 提供统一声明式 `egfx-canvas` 接口：

- 按声明的交互回调自动升级指针路由策略（`pass-through` → `hover` → `capture`）。
- 键盘焦点默认留在 Emacs（`:key-mode 'emacs`），仅在实时街机或游戏画布传入 `:key-mode 'raw`。
- 静态画布持有**零 Emacs 定时器**与 **0% 空闲 CPU**；关闭画布或杀掉所属 buffer 立即停止全部动画并释放原生系统资源。
