# egaf-monitor

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egaf/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `apps/egaf-monitor/` 目录。提交 Issue 或 PR 请前往 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

基于 [`egaf`](https://github.com/emacs-gfx/egaf) 纯 Emacs Lisp 声明式构建的跨主机原生 GPU 活动监视器（`M-x egaf-monitor`）与停靠侧栏（`M-x egaf-monitor-sidebar`），同时覆盖本机与 [`egfx-mesh`](https://github.com/emacs-gfx/egfx-mesh) 已连接远程 Linux 主机的进程、内存、磁盘、网络与 Emacs 内部状态。

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-monitor.webp" alt="GNU Emacs 内运行的 egaf-monitor 跨主机原生 GPU 活动监视器" width="100%">
</p>

## 视图与核心能力

默认同步当前 Emacs 主题（`'emacs`），在窄分屏（`~480px`）、宽窗与 36 列停靠侧栏间无缝自适应：

- **跨主机切换**：开箱监控本机 macOS / Linux，并自动发现已连接的 `egfx-mesh` 远程 Linux 主机。点左上角主机标签即可切过去看远端进程树、发 `SIGTERM`/`SIGKILL` 或一键打开远程 `/mesh:` `Dired`。
- **CPU**：弹性虚拟化进程表（流畅承载 700+ 进程，支持 `All` / `My Processes` 与 `h` 切换折叠父子进程树）、可开关的 Inspector 详情抽屉（`i`）与可悬停回看的 60 秒负载波形图。
- **Memory**：进程内存排行、物理/已用/缓存/可用细项与 60 秒内存压力图。
- **Disk**：已挂载卷表与内嵌容量条，按 `RET` 或双击直接在 `Dired` 打开挂载目录。
- **Network**：各网卡实时收发吞吐与双线波形图。
- **Emacs**：实时监控 `Buffers`（`RET` 切入）、`Timers`（`RET` 跳到 Elisp 源码）、`Subprocesses`、`Collect GC` 按钮与 Lisp 堆分布。

## 安装方式

### 方式一：egfx 归档源一键安装（推荐）

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-monitor RET     ;; 自动安装 egfx / egaf / egaf-monitor
;; M-x egfx-install-all-native RET              ;; 一键下载预编译 egfx GPU 引擎
```

### 方式二：从源码运行

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
```

```elisp
(load "~/.cache/emacs-gfx/dev-autoloads.el")
;; M-x egaf-monitor
```

## 常用命令与 Emacs 生态联动

- `M-x egaf-monitor` / `M-x egaf-monitor-sidebar`：全窗监视器 / 迷你侧栏
- `?`（`M-x egaf-monitor-dispatch`） / `C-c C-a`：Magit 风格 `transient` 面板 / 动作检索面板
- `E`（`M-x egaf-monitor-export-report`）：把实时系统与 Emacs 快照导出到 `*Monitor Report*` Org buffer
- `C-s` / `M-w`：直接在 GPU 画面上搜索 700+ 虚拟行（屏外自动滚入视野），复制纯文本与 `'egaf-object`
- `C-x C-q`（`C-c C-c` 提交 / `C-c C-k` 回滚）：不隐藏画布像 `proced` / `ibuffer` 一样删行杀进程或关 buffer
- `C-x r m` / `C-x r b`：用原生 Emacs 书签保存当前标签页、树视图与过滤词
- 无头查询：任意 Elisp 代码可调用 `(egaf-app-query 'egaf-monitor :top-processes 5 :cpu)` 取实时数据
