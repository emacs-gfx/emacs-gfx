# egaf-mesh

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egfx-mesh/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `apps/egaf-mesh/` 目录。提交 Issue 或 PR 请前往 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

基于 [`egaf`](https://github.com/emacs-gfx/egaf) 与 [`egfx-mesh`](https://github.com/emacs-gfx/egfx-mesh) 打造的 120 FPS 多机持久工作区侧边栏（`M-x egaf-mesh-sidebar`）与全窗工作台（`M-x egaf-mesh`），面向原版 **GNU Emacs 29.1+**。

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-mesh.webp" alt="GNU Emacs 内运行的 egaf-mesh 侧边栏、120 FPS GPU 终端、原生 Dired 与 ace-window 跳窗透出" width="100%">
</p>

## 核心功能

- **默认贴合 Emacs 主题，左右可随时翻转停靠**：默认使用 `'emacs` 主题自动同步当前 Emacs 配色；支持左/右边缘停靠（按 `L`、点 `⇄` 或执行 `M-x egaf-mesh-sidebar-flip` 实时切换），窄至 `240px` 零横向滚动，接入几十台主机同样干净平铺。
- **图形化一键接入主机（`+`）**：点 `+` 输入任意 `user@host` 或 `~/.ssh/config` 别名，后台自动识别远端平台架构、自举 `egfx-meshd` 并建立加密局域网 P2P 或 SSH 隧道。
- **三个直达按钮（`Term` / `Dired` / `Web`）**：针对当前选中主机打开 120 FPS 原生 GPU 持久终端（原生中文输入法 + 重开 Emacs 不丢现场）、进入零卡顿 `/mesh:<host>:<path>` 原生 `Dired`、或打开右侧内置 [`egfx-browser`](https://github.com/emacs-gfx/egfx-browser)。
- **三组严格按主机隔离的实时列表（`Terminals` / `Pages` / `Services`）**：实时同步当前主机的活跃持久终端（自动识别前景 CLI Agent）、打开中的网页标签，自动发现远端 HTTP 开发端口并一键转发到本地 `127.0.0.1` 打开。

## 安装方式

### 方式一：egfx 归档源一键安装（推荐，无需装 Rust 工具链）

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-mesh RET        ;; 自动装齐 egfx / egaf / egfx-mesh / egaf-mesh
;; M-x egfx-install-all-native RET              ;; 一键下载预编译 egfx 与 egfx-meshd
```

### 方式二：从 Monorepo 源码运行

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
```

```elisp
(load "~/.cache/emacs-gfx/dev-autoloads.el")
;; M-x egaf-mesh-sidebar
```

## 常用命令与快捷键

- `M-x egaf-mesh-sidebar`：开关常驻侧边栏
- `M-x egaf-mesh`：打开全窗多机工作台
- `M-x egaf-mesh-sidebar-flip`（`L` 或点击 `⇄`）：左右边缘实时翻转
- `+`：打开内嵌添加主机抽屉
- `t`：切换配色主题（`emacs` / `dark` / `light`）
- `g`：立即刷新主机状态

## 参考文档

- 中文手册：[https://emacs-gfx.github.io/zh-cn/egfx-mesh/](https://emacs-gfx.github.io/zh-cn/egfx-mesh/)
