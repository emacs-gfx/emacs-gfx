# egaf

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egaf/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `packages/egaf/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

**EGAF（Emacs Graphical Application Framework）** 是构建在 [`egfx`](https://github.com/emacs-gfx/egfx) 保留式硬件渲染管线之上的五层声明式 120 FPS 原生 GPU 图形应用框架，面向原版 **GNU Emacs 29.1+**（macOS Metal、Windows Direct3D 11、Linux Vulkan，零外部 UI 工具包依赖）。

EGAF 致力于在现代桌面级二维图形排版与 Emacs 纯文本缓冲区生态之间建立数学同构：通过**空间文本画布同构（`egaf-dom`）**与**视图解耦的无头可编程架构（`egaf-emacs`）**，所有 EGAF 应用默认融入当前 Emacs 主题，并原生继承与普通文本 buffer 一致的全套检索、光标导航、结构化剪贴板、原位编辑与 Elisp 脚本编排能力。

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-monitor.webp" alt="基于 EGAF 在 GNU Emacs 内运行的跨主机 GPU 活动监视器 egaf-monitor" width="100%">
</p>
<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-05-vinyl-set-mark-copy-lyrics.webp" alt="在 60 FPS 黑胶 GPU 歌词画面上直接 C-SPC 框选复制歌词" width="49%">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-08-org-inline-gpu-and-timestamp-links.webp" alt="Org 文档内嵌活的 120 FPS GPU 卡片（egaf-mount-inline）与自动快捷键侧栏" width="49%">
</p>

## 一、自底向上的五层架构体系

- **L0 硬件绘制与矢量底座**：纯色、线性渐变与径向渐变填充，四角独立圆角与四边独立边框，多层阴影、GPU 矩阵变换、`egaf-vector` 矢量图标与 `:draw` 过程绘制。
- **L1 二维网格排版与弹性虚拟化**：代数尺寸单位（`px` / `:pct` / `:vw` / `:vh` / `fill` / `auto` / `:calc`）、Flexbox 与二维 CSS Track Grid（`:fr` / `:minmax` / `:col-span`）、布局期弹性虚拟列表滚动（`:virtual-items`）、多段富文本换行与子树布局记忆化。
- **L2 ECSS 样式层叠与 OKLCH 原生主题合成**：支持 `egaf-stylesheet` 选择器优先级层叠、设计变量、伪状态（`:hover` / `:active` / `:focus` / `:selected`）、容器宽度查询与按需物理过渡（`egaf-spring`）；默认启用 `:theme 'emacs`（原生主题），从当前激活主题自动派生符合 WCAG AA 对比度的配色令牌。
- **L3 细粒度响应式状态与并发运行时**：`egaf-ref` / `egaf-computed` / `egaf-watch` / `egaf-store-create`、非阻塞异步子进程 `egaf-process-run`、组件作用域 `egaf-defcomponent`、双向 `:bind`、`egaf-defapp` 与带系统原生输入法的画布编辑器（`egaf-editable`）。
- **L4 自适应桌面组件与 Emacs 双向同构层**：包含自适应工具栏、树形虚拟数据表、波形图表等标准桌面组件，并通过 `egaf-dom` 与 `egaf-emacs` 将整棵 GPU 视图树锚定回 Emacs 内核。

## 二、两大核心融合机制

### 1. 空间文本画布同构（`egaf-dom`）
在二维 GPU 字形几何（含虚拟列表未进入视口的完整条目）与 Emacs 内核四大文本原语（`Buffer Text`、`point`、`region`、`overlays`）之间维护 `O(log N)` 双向亚像素映射，自动赋予任意 GPU 界面四类零适配能力：
- **四态无冲突光标与分栏边界锁**：默认以无光标 `navigation` 态启动，单键应用快捷键与表格导航零干扰；点击非控件纯文本、拖选文字、检索或按 `C-c v`（`egaf-dom-toggle-caret`）即切入锁定所属分栏的 `text` 只读光标态，原生移动、数字前缀、`C-x h` 与跨屏拖选严格约束在本栏边界内（`ESC` / `C-g` 或点击空白/控件即收回），光标落入屏外虚拟行时 `< 1 ms` 自动滚入视口；
- **全文检索与覆盖层实时合成**：`isearch`、`swiper`、`consult-line`、`avy`、`ace-window`、`symbol-overlay` 等工具的高亮胶囊与跳窗角标直接合成在 120 FPS GPU 画面之上；
- **双模态结构化剪贴板**：`M-w` 同时写入纯文本与携带领域语义的 `'egaf-object` 结构化对象，`C-y` 可跨列表与队列无损粘贴业务实体；
- **不隐藏画布的原位状态重整（`C-x C-q`）与显式 DOM 视图（`M-x egaf-dom-toggle-view`）**：GPU 界面保持实时可见，标准行编辑、排序与撤销命令即时刷新画布预览，`C-c C-c` 统一归约回业务状态，`C-c C-k` 无损回滚；底层 DOM 文本缓冲区默认全程隐身，仅在显式调用 `M-x egaf-dom-toggle-view` 时展开。

### 2. 视图解耦的无头可编程架构（`egaf-emacs`）
- **无头后台运行与视图热接管**：任何应用均可不开启窗口先在后台运行（`egaf-app-ensure`），供脚本、定时器或 `mode-line` 通过 `egaf-app-query` 读取数据、通过 `egaf-app-call` 触发动作，随时打开窗口即可无缝接管；
- **统一交互面衍生**：内置动作与用户在 `init.el` 中通过 `egaf-register-action` 注册的扩展命令，自动汇入 `C-c C-a` 命令面板、`?` Magit 风格 `transient` 面板与原生 `bookmark.el` 书签体系。
- **通用远程宿主扩展协议（`egaf-remote-*`）**：在 `egaf` 核心内置无传输层耦合的极薄远程视口与多会话隔离协议，无需在 `egaf` 中引入任何 Web 代码或全局函数 advice，即可由独立包 `egaf-web` 将任意 `egaf-defapp` 应用投射为完整的 Web 应用与无头自部署服务。

## 三、生产级应用矩阵

- **[`egaf-monitor`](https://github.com/emacs-gfx/egaf-monitor)**：统一观测本机与 `egfx-mesh` 远程 Linux 主机的原生 GPU 活动监视器与停靠侧栏。
- **[`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh)**：多机持久工作区可翻转停靠侧边栏与全窗工作台。
- **[`egaf-ncm`](https://github.com/emacs-gfx/egaf-ncm)**：网易云音乐 3.x 原生 GPU 桌面客户端、迷你侧栏与无头可编程音乐引擎。
- **[`egfx-arcade`](https://github.com/emacs-gfx/egfx-games)**：26 款双语精选作品的 GPU 封面墙游戏大厅。

## 四、安装方式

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

## 参考文档与实战应用

- 规范参考应用：[`apps/egaf-monitor`](https://github.com/emacs-gfx/emacs-gfx/tree/main/apps/egaf-monitor)
- 仓库内实战 EGAF 应用：[`apps/egaf-ncm`](https://github.com/emacs-gfx/emacs-gfx/tree/main/apps/egaf-ncm)、[`apps/egaf-mesh`](https://github.com/emacs-gfx/emacs-gfx/tree/main/apps/egaf-mesh)、[`apps/egfx-browser`](https://github.com/emacs-gfx/emacs-gfx/tree/main/apps/egfx-browser)
- 中文手册：[https://emacs-gfx.github.io/zh-cn/egaf/](https://emacs-gfx.github.io/zh-cn/egaf/)
- 开发指南（英文）：[`docs/building-egaf-apps.md`](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/building-egaf-apps.md)

## 问题反馈与 PR

`emacs-gfx/egaf` 为主仓 `packages/egaf` 的只读投影仓库。`egaf` 相关的 bug 反馈与功能需求可直接提交到 [emacs-gfx/egaf/issues](https://github.com/emacs-gfx/egaf/issues)（也可在主仓 [emacs-gfx/emacs-gfx/issues](https://github.com/emacs-gfx/emacs-gfx/issues) 选择 `egaf`），Pull Request 请统一提交到 [emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx/pulls)。
