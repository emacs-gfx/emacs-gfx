# egaf-monitor

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egaf/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `apps/egaf-monitor/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

**`egaf-monitor`** 是基于 [`egaf`](https://github.com/emacs-gfx/egaf) 纯 Emacs Lisp 声明式构建的跨主机 120 FPS 原生 GPU 活动监视器（`M-x egaf-monitor`）与紧凑停靠侧栏（`M-x egaf-monitor-sidebar`），统一覆盖本机工作站与 [`egfx-mesh`](https://github.com/emacs-gfx/egfx-mesh) 已连接远程 Linux 主机的操作系统与 Emacs 运行时遥测。

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-monitor.webp" alt="GNU Emacs 内运行的 egaf-monitor 跨主机原生 GPU 活动监视器" width="100%">
</p>

## 一、核心架构与观测维度

界面默认采用 `'emacs` 主题自动融合当前 Emacs 配色，并在窄分屏（`~480px`）、双栏、全宽桌面与 36 列停靠侧栏之间无断点自适应：

1. **本机与远程主机统一遥测总线**：开箱采集本机 macOS / Linux 指标，并自动感知已接入 `egfx-mesh` 的全部远程 Linux 节点；点击左上角主机徽章即可无缝切至远端节点查看实时负载、操作远程进程树或跳入 `/mesh:` 远程目录。
2. **五大实时运行时观测域**：
   - **CPU**：流畅承载 700+ 进程的弹性虚拟化数据表，支持 `All` / `My Processes` 过滤、可折叠父子进程树（`h`）、Inspector 详情抽屉（`i`）、进程信号管理（`SIGTERM` / `SIGKILL`）与支持悬停回看的 60 秒负载波形图。
   - **Memory**：进程内存占用排行、物理/已用/缓存/可用内存分布与 60 秒内存压力波形。
   - **Disk**：已挂载文件系统容量表，按 `RET` 或双击直接在原生 `Dired`（远程节点走 `/mesh:`）打开对应挂载点。
   - **Network**：各网络接口实时收发吞吐速率与双线趋势波形。
   - **Emacs**：实时内省宿主 Emacs 的 `Buffers`（`RET` 直切）、`Timers`（`RET` 跳至 Elisp 函数定义源码）、`Subprocesses`、Lisp 堆分布与手动触发 GC。
3. **空间文本同构与无头数据编程**：完整继承 `egaf-dom` 与 `egaf-emacs` 能力，支持在 700+ 虚拟行上直接执行 `C-s` / `swiper` / `avy` 搜索跳转、`M-w` 复制 `'egaf-object` 进程对象、`C-x C-q` 删行终止进程或关闭 buffer、`E` 导出 Org 诊断报告，并在无窗口后台供任意 Elisp 代码查询实时指标。

## 二、安装方式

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

## 三、常用入口与生态联动速查

- `M-x egaf-monitor` / `M-x egaf-monitor-sidebar`：全窗活动监视器 / 紧凑停靠侧栏
- `?`（`M-x egaf-monitor-dispatch`）/ `C-c C-a`：Magit 风格 `transient` 面板 / 注解式动作命令面板
- `E`（`M-x egaf-monitor-export-report`）：将当前系统与 Emacs 快照导出为 `*Monitor Report*` Org buffer
- `C-x C-q`（`C-c C-c` 提交 / `C-c C-k` 回滚）：不隐藏 GPU 画布原位删行终止进程或关闭 buffer
- `C-x r m` / `C-x r b`：使用原生 Emacs 书签保存视图标签、进程树状态与过滤条件
- 无头查询：`(egaf-app-query 'egaf-monitor :top-processes 5 :cpu)`
