# egaf

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egaf/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `packages/egaf/` 目录。提交 Issue 或 PR 请前往 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

**EGAF（Emacs Graphical Application Framework）** 是构建在 [`egfx`](https://github.com/emacs-gfx/egfx) 保留式 GPU 场景之上的五层声明式桌面 GUI 框架，面向原版 **GNU Emacs 29.1+**（macOS Metal / Windows Direct3D 11 / Linux Vulkan，零 OpenGL、零外部 UI 依赖）。

EGAF 通过**空间文本画布同构（`egaf-dom`）**与**无头可编程桥（`egaf-emacs`）**彻底打通 120 FPS 原生 GPU 界面与 Emacs 文本生态：应用默认自动融合当前 Emacs 主题，免写适配代码直接兼容 `isearch`、`swiper`、`consult-line`、`avy`、`ace-window`、`M-w`/`C-y`、`C-x C-q` 原位编辑、`transient`、`bookmark.el` 与 Org-mode。

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-monitor.webp" alt="基于 EGAF 在 GNU Emacs 内运行的跨主机 GPU 活动监视器 egaf-monitor" width="100%">
</p>

## 五层架构与核心亮点

- **L0 绘制与矢量底座**：纯色/线性渐变/径向渐变填充、四角独立圆角与四边独立边框、多层阴影、GPU 变换、`egaf-vector` 矢量图标与 `:draw` 自定义过程绘制。
- **L1 2D Flexbox / CSS Track Grid 与弹性虚拟滚动**：代数尺寸单位（`px` / `:pct` / `:vw` / `:vh` / `fill` / `auto` / `:calc`）、完整二维网格（`:fr` / `:minmax` / `:col-span`）、布局期虚拟列表滚动（`:virtual-items`）、多段富文本换行与子树布局记忆化。
- **L2 ECSS 选择器层叠与 OKLCH 宿主主题融合**：支持 `egaf-stylesheet` 样式表、设计变量、伪状态（`:hover` / `:active` / `:focus` / `:selected`）、容器宽度查询、按需 60/120 FPS 物理过渡（`egaf-spring`），默认 `:theme 'emacs` 从当前 Emacs 主题自动合成符合 WCAG AA 对比度的配色令牌。
- **L3 细粒度响应式核心与非阻塞异步**：`egaf-ref` / `egaf-computed` / `egaf-watch` / `egaf-store-create`、非阻塞 `egaf-process-run`、`egaf-defcomponent`、双向 `:bind`、`egaf-defapp`、与皮肤解耦的浮层槽位与原生输入法画布编辑器（`egaf-editable`，支持 `C-c '` 切进 Emacs buffer 实时编辑）。
- **L4 空间文本画布同构（`egaf-dom`）与无头可编程（`egaf-emacs`）**：
  - **零适配通吃 Emacs 插件**：把界面全部真实文字（含虚拟列表屏外行）按 2D 视觉阅读顺序映射进底层 buffer，并以 `O(log N)` 区间表对齐 GPU 亚像素坐标。`C-s`、`swiper`、`consult-line`、`avy`、`ace-window` 的高亮胶囊、选区与跳转角标直接画在 GPU 画面上（屏外命中 `< 1 ms` 自动滚入视野）；`M-w` 同时携带纯文本与 `'egaf-object` 结构化对象；`C-x C-q` **不隐藏 GPU 画布**直接用 `flush-lines`、`sort-lines`、`C-/` 撤销原位编辑，`C-c C-c` 同步到真实后端。
  - **无头后台运行与扩展**：支持无窗口后台运行（`egaf-app-ensure` / `egaf-app-query` / `egaf-app-call`），用户在 `init.el` 调用 `egaf-register-action` 注册的命令自动接入 `C-c C-a` 命令面板与 `?` `transient` 面板。

## 基于 EGAF 的代表应用

- **[`egaf-monitor`](https://github.com/emacs-gfx/egaf-monitor)**：跨主机原生 GPU 活动监视器与停靠侧栏。
- **[`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh)**：多机持久工作区侧边栏与工作台（120 FPS 持久终端、`/mesh:` 原生 Dired 与远端 Web 服务）。
- **[`egaf-ncm`](https://github.com/emacs-gfx/egaf-ncm)**：网易云音乐 3.x 原生 GPU 桌面端、迷你侧栏、无头 Elisp API 与同步歌词。
- **[`egfx-arcade`](https://github.com/emacs-gfx/egfx-games)**：26 款双语精选作品 GPU 封面墙游戏大厅。

## 安装方式

### 方式一：egfx 归档源一键安装（推荐）

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf RET
;; M-x egfx-install-all-native RET
```

### 方式二：从源码安装

```sh
git clone https://github.com/emacs-gfx/egfx.git
git clone https://github.com/emacs-gfx/egaf.git
make -C egfx/native
```

```elisp
(add-to-list 'load-path "/path/to/egfx")
(add-to-list 'load-path "/path/to/egaf")
(require 'egaf)
```

## 参考文档

- 中文手册：[https://emacs-gfx.github.io/zh-cn/egaf/](https://emacs-gfx.github.io/zh-cn/egaf/)
- 开发指南（英文）：[`docs/building-egaf-apps.md`](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/building-egaf-apps.md)
