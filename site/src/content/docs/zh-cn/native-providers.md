---
title: 原生 C / Rust Provider 开发指南
description: 基于 egfx_abi.h v3 编写零交叉链接动态模块，将模拟器、游戏引擎、浏览器与硬件解码器接入 Emacs。
---

外部包只需引入一份 260 行的纯 C99 头文件（`packages/egfx/native/include/egfx_abi.h`），就能向 `egfx` 注册 C、C++ 或 Rust 原生渲染器，无需包含系统 GUI 头文件，也**不与 `egfx-core` 交叉链接**。

## 三种原生接入路径

| 路径 | `vtable->render` 写法 | 适用场景 | 需自写平台 GPU 代码 |
| --- | --- | --- | --- |
| **A. 像素直传（起步首选）** | 返回 `false`，游戏线程调 `host->upload_pixels` | Libretro 模拟器（NES / GBA / PS1 / PICO-8）、DOOM / Quake、PDFium、软渲染器 | **零**，自动复用 `egfx` 内置 Metal / D3D11 / Vulkan blitter 与 `egfx-snapshot` |
| **B. 共享 GPU 直出** | 返回 `true`，通过 `egfx_gpu_desc_t` 绘制 | 硬件解码视频（`libmpv` IOSurface / D3D11VA）、自定义 3D 着色器与原生引擎 | 按平台分支（`EGFX_GPU_METAL` / `EGFX_GPU_D3D11` / `EGFX_GPU_VULKAN`） |
| **C. 纯原生子容器** | 置 `NULL`（`:backend 'native-container`） | 系统 WebView（`egfx-browser`）、自带独立 SwapChain 的 Rust `wgpu` / Bevy 引擎 | 调 `host->get_raw_handle` 取兼容 Rust `raw-window-handle` 的子容器句柄 |

## 零链接注册握手流程

1. 你的 Emacs 动态模块导出 `plugin_is_GPL_compatible` 与 `emacs_module_init`，绑定注册函数 `(my-provider--register abi-handle)`。
2. Elisp 层先 `module-load` 动态库，再调 `(egfx-register-native-module #'my-provider--register)`。
3. `egfx` 传入不透明 `(egfx-abi-handle)` `user-ptr`；原生侧校验 `api->abi_version == EGFX_ABI_VERSION`（当前为 `3`）后调用 `api->register_provider(&g_vtable)`。
4. 挂载画布：
   ```elisp
   (egfx-canvas :in (selected-window)
                :native-renderer 'my-provider
                :native-args init-string
                :key-mode 'raw
                :on-click #'ignore
                :on-native-event #'my-handle-event)
   ```

## 四条关键工程契约

### 1. 焦点陷阱：`:key-mode 'raw` 必须配指针回调

`egfx-canvas` 在未传任何鼠标回调时默认把指针策略设为 `'pass-through`，macOS 与 Windows 上点击画布不会交出键盘焦点。使用 `:key-mode 'raw` 时务必同时传至少一个指针回调（哪怕是 `:on-click #'ignore`）。

### 2. 跨平台多线程边界

| 回调 | 调用线程 | 约束 |
| --- | --- | --- |
| `create` / `resize` / `render` / `grab_rgba` / `destroy` | **GPU 呈现线程** | 不可回调 Elisp；`destroy` 中必须先 `join` 全部工作线程再释放状态 |
| `call`（`egfx-native-call`） | **Emacs 主线程** | 不可直接碰 GPU 上下文，需经 `host->run_on_gpu(surf, fn, ctx)` 派发 |
| `on_input` | **OS 窗口事件线程** | 仅写原子状态或无锁队列，不可阻塞或跑物理步进 |

### 3. 物理键码与裸 `ESC` 归还焦点

- `egfx_input_event_t.code` 上报各平台原生硬件键码（macOS `keyCode`、Win32 `VK_*`、X11 `keycode`），需在 Provider 内部按系统映射成统一逻辑游戏键。
- 三端宿主已硬编码**无修饰 `ESC` 自动把键盘焦点还给 Emacs**，防止用户被困在画布里。收到裸 `ESC` 或 `visible == false` 时应顺势暂停并弹出 Emacs `transient` 菜单。

### 4. Rust `cdylib` 与音频 / 手柄建议

Rust 项目配置 `crate-type = ["cdylib"]`，用 `bindgen` 直接生成 `egfx_abi.h` 绑定，所有暴露给 C 的回调必须用 `std::panic::catch_unwind` 包住防止 panic 跨 FFI 栈帧。音频与手柄放在原生线程独立运行（C 用单头文件 `miniaudio.h`，Rust 用 `cpal` / `kira` + `gilrs`），与 Emacs 主循环彻底解耦。
