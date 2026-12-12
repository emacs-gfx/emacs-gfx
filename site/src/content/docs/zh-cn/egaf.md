---
title: EGAF 声明式 GPU 应用框架与 Emacs 生态融合
description: 基于 egfx 的纯 Elisp 120 FPS 声明式 GUI 框架、空间文本画布同构（egaf-dom）、零适配 Emacs 生态融合，含 egaf-monitor 与 egaf-ncm 实战应用。
---

**EGAF（`egaf`）** 全称 **Emacs Graphical Application Framework**，是直接构建在 `egfx` 保留式 GPU 场景之上的五层声明式桌面 GUI 框架，面向原版 **GNU Emacs 29.1+**。

传统把图形界面塞进 Emacs 的做法，常把窗口变成脱离 Emacs 编辑生态的孤岛。EGAF 通过**空间文本画布同构（`egaf-dom`）**与**无头可编程桥（`egaf-emacs`）**打破这道墙：120 FPS 原生 GPU 应用默认自动贴合当前 Emacs 主题，并免适配直接融入 `isearch`、`swiper`、`consult-line`、`avy`、`ace-window`、`M-w`/`C-y`、`C-x C-q` 原位编辑、`transient`、原生书签与 Org-mode。

![EGAF 与 egaf-monitor 在 GNU Emacs 内以 Metal GPU 实时运行](/showcase/egaf-monitor.webp)

## 五层架构

| 层级 | 职责 | 核心原语 |
| --- | --- | --- |
| **L0 绘制与矢量** | 硬件 2D 表面、线性/径向渐变、多阴影、GPU 变换与矢量图形 | `egaf-box`、四角独立圆角、`:shadow`、`egaf-vector`、`:draw` |
| **L1 2D 布局** | Flexbox、CSS Track Grid、弹性虚拟滚动与富文本换行 | `:cols`（`:fr` / `:minmax` / `:col-span`）、`:virtual-items`、`egaf-rich-text`、`sticky` / `egaf-portal` |
| **L2 样式与动效** | ECSS 选择器层叠、OKLCH 宿主主题合成与按需 60 FPS 物理过渡 | `egaf-stylesheet`、`egaf-defstyle`、`egaf-host-theme-palette`（`'emacs`）、`:hover`/`:focus`、`egaf-spring` |
| **L3 响应式运行时** | 细粒度信号、路径 Store、非阻塞异步任务与画布内编辑器 | `egaf-ref`、`egaf-computed`、`egaf-store-create`、`egaf-process-run`、`egaf-defcomponent`、`egaf-defapp`、`egaf-editable` |
| **L4 组件与生态融合** | 无样式行为原语、自适应桌面组件、空间文本同构与生态桥 | `egaf-toolbar`、`egaf-data-table`、`egaf-chart`、`egaf-dom`、`egaf-emacs`、`egaf-define-transient` |

## 空间文本画布同构（`egaf-dom`）

`egaf-dom` 在 Emacs 内核的 4 个文本原语（`Buffer Text`、`point`、`region`、标准 `overlay`）与 GPU 字形几何之间建立双向亚像素映射，带来三项核心能力：

- **零适配通吃 Emacs 插件**：应用内全部可见文字与虚拟滚动列表里未滚进屏幕的完整条目，按 2D 视觉阅读顺序映射进底层 buffer，并以 `O(log N)` 区间表对齐亚像素坐标。无需为单个插件写适配代码，`C-s`（`isearch`）、`swiper`、`consult-line`、`avy`、`ace-window`、`symbol-overlay` 与 `iedit` 的高亮胶囊、选区和跳转角标直接合成到 GPU 画面上；光标落到屏外虚拟行时在 `< 1 ms` 内自动滚入视野。
- **一致的光标移动与结构化剪贴板**：方向键、`C-b/f/p/n/a/e`、`C-v/M-v`、`C-l`、`C-SPC` 与鼠标拖选与普通文本窗口保持一致。`M-w` 同时复制纯文本与 `'egaf-object` 结构化对象（进程、歌曲、歌单），`C-y` 可直接粘贴进播放队列、歌单或可编辑集合。
- **不隐藏画布的原位实时编辑（`C-x C-q`）**：按 `C-x C-q` 进入 `egaf-edit-mode`，60/120 FPS GPU 界面保持可见，所有原生编辑命令（`flush-lines`、`sort-lines`、`reverse-region`、`kill-line`、`C-/` 撤销）按键即同步刷新到 GPU 画面；按 `C-c C-c` 提交变更到真实后端（发送 `SIGTERM`、关闭 buffer 或同步网易云播放队列），按 `C-c C-k` 无损回滚。

## 无头可编程与主题原生融合（`egaf-emacs`）

- **无头后台运行**：任何 EGAF 应用都支持不开界面先以无头方式运行（`egaf-app-ensure`）。可在脚本、定时器、Org-mode 或 `mode-line` 里用 `egaf-app-query` 读纯数据、用 `egaf-app-call` 调动作；随后打开 GPU 窗口无缝接管同一会话。
- **用户级扩展注册**：在 `init.el` 中调用 `egaf-register-action` 或 `egaf-register-query` 注册自定义命令，会自动挂进 `C-c C-a`（`egaf-app-execute-action`）命令面板与 `?` 唤出的 Magit 风格 `transient` 面板。
- **默认跟随 Emacs 主题**：全部 EGAF 应用默认采用 `:theme 'emacs`，基于当前 Emacs face 在 OKLCH 色彩空间自动合成满足 WCAG AA 对比度的背景、边栏、轨道与强调色，执行 `load-theme` 切主题时实时联动。

## 基于 EGAF 的代表应用

### `egaf-monitor`：跨主机活动监视器

提供全窗（`M-x egaf-monitor`）与停靠侧栏（`M-x egaf-monitor-sidebar`）两种形态，同时支持监控本机与 `egfx-mesh` 已连接的远程 Linux 主机：

- **弹性虚拟化进程表与进程树（`h`）**：流畅承载 700+ 进程，支持可折叠父子进程树、可开关的 Inspector 详情抽屉（`i`）、悬停回看 60 秒负载波形图，直接发送 `SIGTERM` / `SIGKILL`。
- **Emacs 生态联动**：磁盘页按 `RET` 直接在 `Dired`（远程主机走 `/mesh:`）打开挂载点；Emacs 定时任务页按 `RET` 经 `find-function-other-window` 跳到 Elisp 源码；按 `C-x C-q` 像 `proced` / `ibuffer` 一样删行即可杀进程或关 buffer。
- **无头数据查询**：任意 Elisp 代码可调用 `(egaf-app-query 'egaf-monitor :top-processes 5 :cpu)` 获取实时数据。

### `egaf-ncm`：网易云音乐 3.x 原生 GPU 客户端

提供全窗客户端（`M-x egaf-ncm`）、迷你侧边栏（`M-x egaf-ncm-sidebar`）、全局 `transient` 面板（`M-x egaf-ncm-dispatch`）与 `mode-line` 实时歌词（`M-x egaf-ncm-mode-line-mode`）：

- **桌面端完整体验与无损播放**：自适应导航栏、联想搜索、推荐/精选/榜单/播客/私人漫游、个人歌单与本地无损 FLAC 下载、黑胶唱片与逐字/双语同步歌词、评论与播放队列抽屉、均衡器/倍速/定时关闭，音频通过非阻塞 `mpv.sock` IPC 驱动。
- **深度 Emacs 联动**：按 `L` 打开原生 `*NetEase Lyrics*` 歌词 buffer（任意行按 `RET` 跳转到对应秒数播放），支持 `[[netease:song:<id>@<sec>]]` Org 时间戳链接（`egaf-ncm-org-insert-link`）、`C-x r m` 原生书签与纯 Elisp 队列批处理（`egaf-dom-apply-edit`）。

### `egaf-mesh` 与 `egfx-arcade`

多机持久工作区工作台（[`egaf-mesh`](/zh-cn/egfx-mesh/)）与 26 款作品 GPU 游戏大厅（[`EGFX ARCADE`](/zh-cn/game-ecosystem/)）均基于 EGAF 声明式编写。

## 安装方式

通过 [`egfx 归档源`](/zh-cn/introduction/#方式一egfx-归档源一键安装推荐) 一键安装：

```elisp
;; 将 ("egfx" . "https://emacs-gfx.github.io/packages/") 加入 package-archives 后：
M-x package-install RET egaf-monitor RET   ;; 自动安装 egfx + egaf + egaf-monitor
M-x package-install RET egaf-ncm RET       ;; 自动安装 egfx + egaf + egaf-ncm
M-x egfx-install-all-native RET            ;; 一键下载预编译 egfx GPU 引擎
```

## 最小 `egaf-defapp` 示例

```elisp
(require 'egaf)

(egaf-defapp my-tasks
  :doc "Open a responsive GPU task inspector."
  :buffer "*my-tasks*"
  :palette :theme
  :state '(:theme emacs :tab all :query "" :selected 1
           :rows ((:id 1 :name "GPU ECSS Cascade"      :kind "core" :ms 0.4)
                  (:id 2 :name "Elastic Virtual Table" :kind "ui"   :ms 0.8)))
  :shortcuts
  (list (cons "1" (lambda (a) (egaf-set a :tab 'all)))
        (cons "2" (lambda (a) (egaf-set a :tab 'core)))
        (cons "3" (lambda (a) (egaf-set a :tab 'ui)))
        (cons "/" (lambda (a) (egaf-focus a 'tasks-search)))
        (cons "t" #'egaf-cycle-palette))
  :render
  (lambda (app st vw _vh)
    (let ((tab (egaf-get app :tab 'all)))
      (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
        (egaf-toolbar
         :breakpoint 760.0
         :center (egaf-segmented '((all "All") (core "Core") (ui "UI"))
                                 :bind :tab :item-width 68.0)
         :right (egaf-search-bar :bind :query :input-id 'tasks-search
                                 :width (if (< vw 560.0) 132.0 176.0)))
        (egaf-data-table
         :key 'tbl :flex 1.0
         :row-id :id :bind :selected :filter :query :sort-by :ms
         :where (unless (eq tab 'all)
                  (lambda (r) (equal (plist-get r :kind) (symbol-name tab))))
         :rows (egaf-get app :rows)
         :columns '((:key :name :title "Task"  :width (:minmax 120.0 (:fr 1)))
                    (:key :kind :title "Layer" :width 84.0 :hide-below 540 :mono t)
                    (:key :ms   :title "Time"  :width 96.0 :align right :format "%.1f ms")))))))
```

完整组件契约、窄屏断点规范与真实 GUI 验收清单见仓库 [`docs/building-egaf-apps.md`](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/building-egaf-apps.md)。
