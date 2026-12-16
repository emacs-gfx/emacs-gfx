# egfx

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/">中文手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓库</a>
</p>

> **只读投影仓库。** 本仓库镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `packages/egfx/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

面向原版 **GNU Emacs 29.1+** 的纯 Elisp 硬件加速画布、保留式 SDF 场景引擎、系统原生子视图容器宿主与 C/Rust Provider ABI（`egfx_abi.h` v3）。

`egfx` 把底层 C、三端现代原生 GPU 管线与系统合成托管（macOS Cocoa/Metal `CAMetalLayer`、Windows Direct3D 11 + DXGI Flip Model + DirectComposition、Linux Vulkan 1.0+ WSI 兼支持 X11/Wayland 与 GTK4/GTK3）、平台原生中英文字体光栅化与图片解码（macOS CoreText/ImageIO、Windows DirectWrite/Direct2D/WIC、Linux Pango/Cairo/GdkPixbuf）、浮动子 frame 实时挖洞遮挡、相对鼠标锁定、原生手柄与 `< 1 ms` 管道事件封装在包内。全程零 OpenGL，零外部 UI 框架依赖。

## 核心能力

- **统一画布接口（`egfx-canvas`）**：支持内嵌光标处、铺满 window、附着 overlay/frame，或通过自定义布局函数挂载。
- **保留式交互图元**：`egfx-add` 支持 `:box`、`:circle`、`:line`、`:polyline`、`:curve`、`:triangle`、`:polygon`、`:arc`、`:pie`、`:text`、`:image`，内置 `:draggable`、`:hover-style`、`:focus-style`、渐变色与单参事件回调。
- **自动避让连线（`egfx-connect`）**：在两个命名图元间绘制平滑贝塞尔曲线或直线箭头，拖动、更新或动画移动节点时自动重算端点。
- **Emacs 优先交互**：内置 `:pan` 拖动画布与 `:zoom` 光标中心缩放；按需启用鼠标捕获；键盘默认留在 Emacs（配合 `egfx-focus-next` 走标准按键绑定），仅游戏等场景传 `:key-mode 'raw`。
- **静息零开销到 60 FPS 动画**：`egfx-animate` 平滑补间位置、尺寸、透明度与十六进制颜色；`egfx-on-frame` 驱动 60 FPS 实时动画与频谱，停止后自动回收定时器回归 0% CPU。
- **零交叉链接 C/Rust ABI（`egfx_abi.h` v3）**：统一承载像素直传、共享 GPU（`egfx-wgpu`、`egfx-bevy`）与纯原生容器（`egfx-browser`）三类原生 Provider。
- **全环境优雅降级**：硬件 GPU 不可用时自动退回 Emacs 32 `:type canvas`、内存图像、Kitty 终端协议、半块字符或 ASCII。

## 安装

### 方式一：egfx 归档源一键安装（推荐）

通过 Emacs 内置 `package.el` 安装，配合预编译模块无需本机 C 编译器：

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx RET
;; M-x egfx-install-native RET
```

`M-x egfx-install-native` 会下载经 SHA-256 校验的对应平台预编译动态库（macOS `arm64`/`x86_64`、Linux `x86_64`/`arm64`、Windows `x86_64`）并缓存至 `~/.cache/emacs-gfx/native/`。

### 方式二：源码编译

```sh
git clone https://github.com/emacs-gfx/egfx.git
make -C egfx/native
```

编译依赖：
- **macOS**：Xcode Command Line Tools（系统自带 `Metal.framework` 与 `CoreText`）。
- **Linux**：C11 编译器（`gcc` 或 `clang`）与 Emacs 29.1+ 头文件。Vulkan、Pango、Cairo 与 GdkPixbuf 在运行时 `dlopen` 加载，无需安装图形 `-dev` 开发包。
- **Windows**：MinGW-w64 `gcc`（Direct3D 11、DXGI、DirectWrite、Direct2D 与 WIC 由系统提供）。

```elisp
(add-to-list 'load-path "/path/to/egfx")
(require 'egfx)
```

## 快速体验与自检

在 GUI Emacs 中运行 `M-x egfx-doctor` 检查 GPU 后端、缩放倍率与 `< 1 ms` 管道唤醒状态。

可直接加载 [`examples/egfx-hero-showcase.el`](examples/egfx-hero-showcase.el) 运行 `M-x egfx-hero-showcase` 体验可拖拽节点图与 60 FPS GPU 频谱，或运行最小示例：

```elisp
(require 'egfx)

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

## 文档

- [双语在线手册](https://emacs-gfx.github.io/zh-cn/)
- [本地使用手册](docs/manual.md)
- [架构说明](docs/architecture.md)
- [English README](README.md)

## 参与贡献

本仓库为只读投影，欢迎直接在本仓提交 Issue；Pull Request 请统一提交到主仓库 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**，规范见 [CONTRIBUTING.md](https://github.com/emacs-gfx/emacs-gfx/blob/main/CONTRIBUTING.md)。

## 许可

GPL-3.0-or-later，见 [LICENSE](LICENSE)。
