---
title: EGAF 声明式 GPU 应用框架与 Emacs 生态融合
description: 面向原版 GNU Emacs 29.1+ 的五层声明式 120 FPS 原生 GPU 图形框架、空间文本画布同构（egaf-dom）、无头可编程架构（egaf-emacs）与生产级应用矩阵。
---

**EGAF（`egaf`，Emacs Graphical Application Framework）** 是构建在 `egfx` 保留式硬件渲染管线之上的五层声明式原生 GPU 图形应用框架，面向原版 **GNU Emacs 29.1+**（macOS Metal、Windows Direct3D 11、Linux Vulkan，零外部 UI 工具包依赖）。

EGAF 的核心设计目标，是在提供现代桌面级 120 FPS 二维排版与矢量渲染能力的同时，完整继承 Emacs 以文本缓冲区为核心的交互与可编程体系。通过**空间文本画布同构（`egaf-dom`）**与**视图解耦的无头可编程架构（`egaf-emacs`）**，每一款 EGAF 图形应用默认融入当前 Emacs 主题，并原生具备与纯文本 buffer 一致的检索、光标导航、结构化剪贴板、原位文本编辑与 Elisp 脚本编排能力。

![EGAF 与 egaf-monitor：700+ 折叠父子进程树、右侧详情抽屉与 60 秒负载波形](/showcase/egaf-01-monitor-tree-inspector.webp)

## 一、自底向上的五层架构总览

EGAF 由五个职责正交的层级递进组成：下四层负责硬件绘制、响应式二维排版、宿主主题合成与并发状态驱动；顶层将整棵 GPU 视图树双向锚定回 Emacs 内核原语。

| 层级 | 核心职责 | 代表原语 |
| --- | --- | --- |
| **L0 硬件绘制与矢量层** | 2D 几何表面、线性与径向渐变、独立圆角与边框、多层阴影、GPU 矩阵变换与矢量图形 | `egaf-box`、`:shadow`、`egaf-vector`、`:draw` |
| **L1 二维排版与虚拟化层** | Flexbox、二维 CSS Track Grid、布局期弹性虚拟滚动、多段富文本换行与子树布局记忆化 | `:cols`（`:fr` / `:minmax` / `:col-span`）、`:virtual-items`、`egaf-rich-text`、`egaf-portal` |
| **L2 样式层叠与宿主主题层** | ECSS 选择器层叠、OKLCH 宿主主题自动合成、容器宽度断点查询与按需物理过渡动效 | `egaf-stylesheet`、`egaf-defstyle`、`egaf-host-theme-palette`（`'emacs`）、`egaf-spring` |
| **L3 响应式状态与并发层** | 细粒度信号、路径 Store、非阻塞子进程 I/O、组件作用域状态与原生输入法画布编辑器 | `egaf-ref`、`egaf-computed`、`egaf-store-create`、`egaf-process-run`、`egaf-defcomponent`、`egaf-defapp`、`egaf-editable` |
| **L4 桌面组件与生态同构层** | 自适应桌面控件库、空间文本画布同构引擎与无头 Emacs 生态桥接协议 | `egaf-ui-toolbar`、`egaf-ui-data-table`、`egaf-ui-chart`、`egaf-dom`、`egaf-emacs`、`egaf-ui-define-transient` |

## 二、空间文本画布同构（`egaf-dom`）

`egaf-dom` 在 GPU 画布上的二维视觉字形空间（含虚拟滚动列表中尚未滚入视口的完整数据集）与 Emacs C 内核的四大文本原语（`Buffer Text`、`point`、`region`、`overlays`）之间维护 `O(log N)` 双向亚像素区间映射。

依托这一同构层，所有面向 Emacs 文本缓冲区的内置机制与第三方插件无需编写专用适配层，即可在 GPU 界面上自动获得四类通用能力：

1. **空间光标导航与视口自动对齐**：基于 `point` 的原生方向移动（`C-b/f/p/n/a/e`、方向键）、翻页（`C-v/M-v`、`C-l`）、选区激活（`C-SPC`）与鼠标拖选直接在二维 GPU 文字流上生效；当光标落入视口外的虚拟行时，引擎在 `< 1 ms` 内自动将其滚入可见区域。
2. **全文检索、过滤与视觉覆盖层实时合成**：所有读取 buffer 文本或创建标准 `overlay` 的检索与跳转工具（如 `isearch`、`swiper`、`consult-line`、`avy`、`ace-window`、`symbol-overlay`、`iedit`），其匹配高亮胶囊、激活选区与跳窗角标均按亚像素几何直接合成至 120 FPS GPU 画面。
3. **双模态结构化剪贴板**：复制操作（`M-w`）在写入人类可读纯文本的同时，附带完整的 `'egaf-object` 领域对象属性（如进程快照、曲目元数据或歌单实体）；粘贴操作（`C-y`）可在不同集合视图、播放队列与普通文本 buffer 之间无损传递业务对象。
4. **不隐藏画布的原位缓冲区重整（`C-x C-q`）**：切入 `egaf-edit-mode` 后，GPU 图形界面保持实时可见，标准文本行编辑、正则批处理、排序与撤销命令（如 `flush-lines`、`sort-lines`、`reverse-region`、`C-/`）即时反映到画布预览；按 `C-c C-c` 将文本差异统一对账归约为业务状态变更，按 `C-c C-k` 无损回滚。

![在歌单中直接用 C-s / swiper 搜索高亮目标歌曲并按 RET 播放](/showcase/egaf-04-search-and-ret-play.webp)

![在 60 FPS 旋转黑胶全屏 GPU 歌词画面上直接按 C-SPC 框选双语歌词并复制到右侧 Org 笔记](/showcase/egaf-05-vinyl-set-mark-copy-lyrics.webp)

![不隐藏 GPU 画布的 C-x C-q 原位队列编辑与纯文本手敲歌名自动搜歌入队](/showcase/egaf-07-live-cx-cq-queue-and-text-add.webp)

## 三、视图解耦的无头可编程与视觉统一（`egaf-emacs`）

在 EGAF 的运行时模型中，GPU 窗口只是响应式应用状态机的可选视图投影，应用本体对外暴露标准化的**纯数据查询（Queries）**、**状态动作（Actions）**与**生命周期钩子（Hooks）**：

- **无头后台服务与视图无缝接管**：任何 EGAF 应用均可不开启窗口先在后台运行（`egaf-app-ensure`），供 Elisp 脚本、定时器、Org 文档或 `mode-line` 通过 `egaf-app-query` 读取结构化状态、通过 `egaf-app-call` 触发控制动作；后续随时打开 GPU 窗口即可零状态丢失接管同一运行实例。
- **标准化交互面与用户级扩展**：应用内置动作与用户在 `init.el` 中通过 `egaf-register-action`、`egaf-register-query` 注册的个人命令，自动汇入 `C-c C-a`（`egaf-app-execute-action`）命令面板与 `?` 唤出的 Magit 风格 `transient` 面板，并原生接入 `bookmark.el` 书签体系（`C-x r m` / `C-x r b`）。
- **OKLCH 宿主主题自适应合成**：全部应用默认启用 `:theme 'emacs`，从当前 Emacs 主题核心 face 提取基准色度，在 OKLCH 感知均匀色彩空间自动派生符合 WCAG AA 对比度的多级背景、轨道、边框与强调色，执行 `load-theme` 时全窗口实时同步。

![Org 文档正文行间内嵌活的 120 FPS GPU 交互卡片（egaf-mount-inline）、时间戳链接与自动读取个人快捷键的工作区侧栏](/showcase/egaf-08-org-inline-gpu-and-timestamp-links.webp)

![执行 load-theme 时，Elisp 代码窗口与两个 GPU 应用实时同步切换至浅色主题](/showcase/egaf-03-light-dark-host-theme.webp)

## 四、生产级应用生态矩阵

围绕 EGAF 的通用架构，官方仓库提供覆盖系统观测、金融看盘与期权投研、即时通讯、分布式工作区、桌面音乐与开放协议播客媒体、游戏交互大厅的七款正式应用：

### 1. `egaf-monitor`：跨主机原生 GPU 活动监视器
提供全窗工作台（`M-x egaf-monitor`）与紧凑停靠侧栏（`M-x egaf-monitor-sidebar`），统一观测本机与 [`egfx-mesh`](/zh-cn/egfx-mesh/) 已连接远程 Linux 主机的五大运行时维度：
- **五大实时观测视图**：支持 700+ 进程的弹性虚拟化进程表与可折叠父子进程树（`h`）、Inspector 详情抽屉（`i`）、60 秒悬停回看负载波形图，覆盖 **CPU**、**Memory**、**Disk**（`RET` 直达本机或 `/mesh:` 远程 `Dired`）、**Network** 与 **Emacs** 内部状态（`Buffers`、`Timers` 源码跳转、`Subprocesses` 与 Lisp 堆 GC）。
- **文本同构与无头编排**：支持 `C-x C-q` 删行终止进程或关闭 buffer、`E` 导出 `*Monitor Report*` Org 快照，任意脚本可调用 `(egaf-app-query 'egaf-monitor :top-processes 5 :cpu)` 获取实时遥测数据。

![代码窗口旁停靠紧凑资源侧边栏 egaf-monitor-sidebar](/showcase/egaf-02-responsive-and-sidebars.webp)

![在 egaf-monitor 定时器页按 RET 经 find-function-other-window 直接跳入对应 Elisp 函数定义源码](/showcase/egaf-06-avy-and-ret-jump-source.webp)

### 2. `egaf-ncm`：网易云音乐 3.x 原生 GPU 桌面客户端
提供完整桌面端（`M-x egaf-ncm`）、迷你侧栏（`M-x egaf-ncm-sidebar`）、全局 `transient` 控制面板（`M-x egaf-ncm-dispatch`）与 `mode-line` 实时歌词（`M-x egaf-ncm-mode-line-mode`）：
- **完整曲库与无损音频管线**：自适应折叠导航栏、联想搜索、推荐/歌单/榜单/歌手/播客/私人漫游、本地无损 FLAC 下载、60 FPS 黑胶唱片动效与 YRC 逐字双语歌词，底层通过非阻塞 `mpv.sock` IPC 驱动播放、均衡器与倍速控制。
- **深度 Emacs 工作流协同**：支持无窗口后台播放、`C-x C-q` 与 `egaf-dom-apply-edit` 批量重排播放队列、`L` 打开交互式 `*NetEase Lyrics*` 歌词 buffer（按 `RET` 跳至对应秒数）与 `[[netease:song:<id>@<sec>]]` Org 时间戳链接（`egaf-ncm-org-insert-link`）。

### 3. `egaf-market`：全市场行情与期权投研台
提供七大工作区全窗投研终端（`M-x egaf-market`）、紧凑自选火花线侧栏（`M-x egaf-market-sidebar`）与无头可编程行情引擎：
- **F5 看盘画线、F9 多股 PK 与全市场期权台**：覆盖沪深港美 10 档周期 K 线、CYQ 筹码分布峰、趋势射线与斐波那契黄金分割画线、居中 GPU 盘面随手记、10 预设多因子与可转债双低选股、2 至 4 股同屏收益率与 13 项财务 PK、24+ 标的全市场期权 T 链（全 Greeks、IV 微笑、Max Pain 持仓墙、8 预设多腿损益图）与中美国债利差/全球汇率宏观复盘。
- **独立实盘记账与 Emacs 文本同构**：`real_holdings.json` 真实券商组合多币种汇率折算记账与独立百万模拟盘严格隔离，支持 `C-x C-q` 原位批量文本编辑自选与实盘持仓、`0 ms` 本地快照瞬时冷启动与 `M-x egaf-market-check-env` 多源延迟诊断。

### 4. `egaf-podcast`：免登录开放协议原生 GPU 播客客户端
提供开放协议桌面播客客户端（`M-x egaf-podcast`）、迷你播放侧栏（`M-x egaf-podcast-sidebar`）、全局居中 GPU 控制面板（`M-x egaf-podcast-dispatch`）与 `mode-line` 播放进度（`M-x egaf-podcast-mode-line-mode`）：
- **开放协议媒体库、双端 SQLite WAL 存储与 `mpv` 声学增强**：内置 `中文 / Global` 双语公开播客目录，原生解析标准 RSS / Atom 源、Podcasting 2.0 字幕与 Podlove 章节，支持 OPML 2.0 导入导出及 Apple Podcasts、小宇宙公开分享链接免登录直解；通过 `podcast.sqlite` 双端共享 WAL 库毫秒级直读订阅、单集、收听统计、跨集书签与离线下载，配备无框对称矢量声波进度条与 `mpv` 静音跳过、人声增强滤镜。
- **深度 Emacs 笔记协同**：支持居中 GPU Omnibox 全局检索跳播（`J`）、正文 `[MM:SS]` 时间戳点击直达与逐字稿自动跟随、`[[podcast:episode:<eid>@<sec>]]` Org 链接（`O`）、一键 ±20 秒文稿摘录（`C`）、整集章节与文稿导出 Org（`X`）及 `C-x C-q` 原位编辑待播队列与订阅列表。

### 5. `egaf-telegram`：基于官方 TDLib 的原生 GPU Telegram 桌面客户端
提供 60/120 FPS Telegram 桌面工作台（`M-x egaf-telegram`）、停靠侧边栏（`M-x egaf-telegram-sidebar`）、居中 GPU 命令面板（`M-x egaf-telegram-dispatch`）与 `mode-line` 未读徽标（`M-x egaf-telegram-mode-line-mode`）：
- **细粒度信号隔离 TDLib 引擎与 24 FPS 窗内影院级画廊**：支持首帧 `ui-cache.eld` 瞬时水合、组件隔离输入框与 O(1) 精确高度虚拟化消息流、100% 视口媒体画廊与 24 FPS 窗内 GPU 视频解码播放（`scripts/video-frame-stream.py` + `mpv`）；会话隔离存储于 `~/.emacs.d/egaf-telegram/`（支持二维码/手机号/两步验证登录与 SOCKS5 / HTTP / MTProto 代理测速），覆盖 48 kHz Opus 语音录制、多文件拖拽相册、会话文件夹与超级群话题、行内翻译（`T`）及语音转文字（`X`）。
- **深度 Emacs 工作流协同**：提供居中 GPU 会话跳转 Omnibox（`C-c j`）、`egaf-telegram-send-region` / `-buffer` / `-file` 跨 Buffer 投递、代码块一键打开对应 major-mode Buffer、`*Telegram Chat*` 原生文本视图（`E`）、`[[tg:chat:<cid>/msg:<mid>]]` Org 深度链接（`O`）、Org / Markdown 会话导出（`C-c e`）与 `C-x C-q` 原位删消息。

### 6. `egaf-mesh` 与 `egfx-arcade`
- **[`egaf-mesh`](/zh-cn/egfx-mesh/)**：多机持久工作区可翻转停靠侧边栏与全窗工作台，统一调度本机与远程 120 FPS 持久终端、`/mesh:` 原生 `Dired` 与远端 Web 服务。
- **[`EGFX ARCADE`](/zh-cn/game-ecosystem/)**：26 款双语精选作品的 GPU 封面墙游戏大厅。

## 五、快速安装与最小声明式示例

通过 [`egfx 归档源`](/zh-cn/introduction/#方式一egfx-归档源一键安装推荐) 一键安装：

```elisp
;; 将 ("egfx" . "https://emacs-gfx.github.io/packages/") 加入 package-archives 后：
M-x package-install RET egaf-monitor RET   ;; 自动安装 egfx + egaf + egaf-monitor
M-x package-install RET egaf-market RET    ;; 自动安装 egfx + egaf + egaf-market
M-x package-install RET egaf-ncm RET       ;; 自动安装 egfx + egaf + egaf-ncm
M-x package-install RET egaf-podcast RET   ;; 自动安装 egfx + egaf + egaf-podcast
M-x package-install RET egaf-telegram RET  ;; 自动安装 egfx + egaf + egaf-telegram
M-x egfx-install-all-native RET            ;; 一键下载预编译 egfx GPU 引擎
```

下面这段纯 Elisp 代码利用 `egaf-defapp` 声明了一个带窄屏自适应工具栏、双向 `:bind` 搜索过滤与弹性虚拟化数据表的完整 120 FPS GPU 应用，并自动获得上述全部 `egaf-dom` 与 `egaf-emacs` 生态能力：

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
        (egaf-ui-toolbar
         :breakpoint 760.0
         :center (egaf-ui-segmented '((all "All") (core "Core") (ui "UI"))
                                 :bind :tab :item-width 68.0)
         :right (egaf-ui-search-bar :bind :query :input-id 'tasks-search
                                 :width (if (< vw 560.0) 132.0 176.0)))
        (egaf-ui-data-table
         :key 'tbl :flex 1.0
         :row-id :id :bind :selected :filter :query :sort-by :ms
         :where (unless (eq tab 'all)
                  (lambda (r) (equal (plist-get r :kind) (symbol-name tab))))
         :rows (egaf-get app :rows)
         :columns '((:key :name :title "Task"  :width (:minmax 120.0 (:fr 1)))
                    (:key :kind :title "Layer" :width 84.0 :hide-below 540 :mono t)
                    (:key :ms   :title "Time"  :width 96.0 :align right :format "%.1f ms")))))))
```

完整组件 API 契约、响应式断点规范与真实 GUI 验收标准见 [`docs/building-egaf-apps.md`](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/building-egaf-apps.md)。
