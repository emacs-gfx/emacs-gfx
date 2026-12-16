# egfx-wgpu

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/">中文手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓库</a>
</p>

> **只读投影仓库。** 本仓库镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `packages/egfx-wgpu/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

面向原版 **GNU Emacs 29.1+** 的零拷贝 Rust `wgpu` 直连 GPU 管线、2D/3D 硬件渲染器与 WGSL 着色器热重载桥接层，基于 `egfx` ABI v3。

## 架构特点

- **真零拷贝 GPU 接管**：通过 `host->get_raw_handle` 直接接管 `egfx` 的三端原生图形句柄（macOS `CAMetalLayer`、Windows `HWND`、Linux X11 / Wayland surface），由 `wgpu` 直出画面（`render() => true`），零 CPU 像素回读拷贝。
- **非阻塞呈现与按需节流**：优先选用 `Mailbox` / `Immediate` 呈现模式，GPU 提交绝不卡住 Emacs 主线程，支持 `vsync` 与 `on-demand` 节奏，隐藏时回归 0% CPU。
- **2D Sprite 合批、3D 网格与后处理**：单次硬件实例化最多提交 16,384 个 2D 精灵（零每帧分配切片）、PNG 纹理上传、3D 深度缓冲网格渲染与内置 CRT / Bloom / Vignette 全屏后处理。
- **完整继承 `egfx` 宿主能力**：自动享有窗口滚动裁剪、圆角、浮动子 frame 实时挖洞、低延迟鼠标/滚轮/捏合控制与 `egfx-snapshot` 离屏抓取（`vtable->grab_rgba`）。
- **WGSL 实时热重载**：用 `egfx-wgpu-set-shader` 或 `M-x egfx-wgpu-live-shader`（`C-c C-c`）在运行中直接重编自定义 WGSL 片段着色器，带安全校验错误捕获。

## 安装

### 方式一：egfx 归档源一键安装（推荐）

自动拉取 `egfx` 与 `egfx-wgpu`；配合预编译模块无需本机 Rust 工具链：

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-wgpu RET
;; M-x egfx-install-native RET
```

### 方式二：源码编译

需安装 **Rust（`cargo`）**、C11 编译器与 `egfx`：

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make -C packages/egfx native-build
make -C packages/egfx-wgpu native
make -C packages/egfx-wgpu check
```

```elisp
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx")
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx-wgpu")
(require 'egfx-wgpu)
```

## 快速开始与自检

在 GUI Emacs 中运行 `M-x egfx-wgpu-doctor` 检查动态模块、GPU 适配器与 ABI 注册状态。

```elisp
(require 'egfx-wgpu)

;; 启动交互式 3D 光线步进 WGSL 演示：
M-x egfx-wgpu-demo

;; 在任意 buffer 或应用中嵌入实时 wgpu 画布：
(let ((cv (egfx-wgpu-canvas :in (selected-window) :preset 'crystal)))
  (egfx-wgpu-set-shader cv my-wgsl-source))
```

## 参与贡献

本仓库为只读投影，欢迎直接在本仓提交 Issue；Pull Request 请统一提交到主仓库 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**，规范见 [CONTRIBUTING.md](https://github.com/emacs-gfx/emacs-gfx/blob/main/CONTRIBUTING.md)。

## 许可

GPL-3.0-or-later，见 [LICENSE](LICENSE)。
