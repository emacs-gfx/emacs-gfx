# egfx-browser 完整使用手册（人类与 Agent 通用指南）

`egfx-browser` 是面向 GNU Emacs 29.1+ 的跨平台原生 GUI 浏览器，基于 `egfx` 纯原生容器（`EGFX_GPU_NONE`）直接挂载系统内置多进程引擎（macOS `WKWebView`、Linux `WebKitGTK`、Windows Edge `WebView2`），零外部 Elisp 依赖。

本文档同时面向**日常用户**与 **AI Agent**：开篇提供结构化功能与命令总索引，随后按场景给出完整按键表、操作步骤与配置示例。英文版见 [manual.md](manual.md)，底层架构见 [architecture.md](architecture.md)。

---

## 1. 功能与入口总索引（人类 / Agent 速查）

| 功能域 | 能做什么 | 快捷键入口 | 核心公开命令 | 关键配置变量 |
| --- | --- | --- | --- | --- |
| 打开与导航 | 免输链接一键启动 + 内置离线起始页、智能 Omnibar、编辑 URL、前进后退、强刷、停止、翻页 | `M-x egfx-browser`, `o` / `O` / `l` / `r` / `L` / `g` / `S` / `[[` / `]]` | `egfx-browser`, `egfx-browser-open`, `egfx-browser-goto`, `egfx-browser-reload` | `egfx-browser-home-url`, `egfx-browser-search-engines` |
| 三态流体外壳与双页并排 | EGAF 120 FPS 硬件加速外壳（随系统 DPI 与字号自动缩放的贴边微圆角顶栏 + 实时悬停缩略图、全高侧栏、窄分屏浮动抽屉）、卡片内直输双栏瞬移总控、内置双网页并排分屏 | `V`, `s-k`, `v`, `s-b`, `\|`, `s-\`, `s`, `M y`, `s-1..9`, `C-<tab>`, `] t`, `[ t` | `egfx-browser-omni-switcher`, `egfx-browser-sidebar-toggle`, `egfx-browser-split-toggle`, `egfx-browser-chrome-layout-set` | `egaf-scale`, `egfx-browser-ui-scale`, `egfx-browser-chrome-engine`, `egfx-browser-chrome-layout`, `egfx-browser-topbar-height`, `egfx-browser-sidebar-width`, `egfx-browser-tab-max-width`, `egfx-browser-show-chrome`, `egfx-browser-hover-preview` |
| 自动管家、空间与层级书签 | 4 宫格常驻磁贴（首页锚点 + 防 `q` 误关 + 角标一键静音）、紧邻父页生长、零打字自动成组、可选闲置休眠与早些时候收纳（默认关闭）、三合一空间（标签+Cookie+路由）、标签组 ⇄ 层级书签夹 | `T`, `c`, `x`, `z`, `u`, `q`, `Q`, `M`（`S/N/E/G/r/v/l/X/f/c/x/F/D/e/g`） | `egfx-browser-space-switch`, `egfx-browser-space-create`, `egfx-browser-space-configure`, `egfx-browser-group-create`, `egfx-browser-group-archive-to-bookmarks`, `egfx-browser-bookmark-open-folder-as-group`, `egfx-browser-earlier-restore` | `egfx-browser-auto-stack`, `egfx-browser-auto-suspend-minutes`, `egfx-browser-auto-archive-hours`, `egfx-browser-auto-project-space`, `egfx-browser-auto-save-session` |
| 分布式运行时内核与 CLI | Rust L0-L4 网页运行时内核（`ps`/`bg`/`fg` 进程托管、`FTS5` 全文记忆库、双周期抗噪语义守望者、`WebSyscall` 接口编译器）、显式 Remote Control 门禁与 `need=human` 人机接力 | `C-c C-c`, `M`（`R/B/P/g/j//=/w/W/a/A`） | `egfx-browser-process-list`, `egfx-browser-process-bg`, `egfx-browser-process-fg`, `egfx-browser-memory-search`, `egfx-browser-memory-diff`, `egfx-browser-watch-add`, `egfx-browser-watch-list`, `egfx-browser-syscall-record`, `egfx-browser-syscall-run`, `egfx-browser-remote-control-toggle`, `egfx-browser-server-status` | `egfx-browser-server-policy`, `egfx-browser-remote-control`, `egfx-browser-memory-auto-index`, `egfx-browser-client-label`, `egfx-browser-status-hook` |
| 焦点与透传 | 无感自动切入输入框 + 原生 IME；给网页让出单键快捷键 | 自动切换；`i`/`M-i` 进输入框；`C-z` 透传；`ESC`/`C-g` 返回 | `egfx-browser-focus-input`, `egfx-browser-toggle-passthrough`, `egfx-browser-focus-emacs` | `egfx-browser-auto-focus` |
| 键盘浏览与查找 | 无鼠标 Link Hints、Caret 光标选区、滚动、缩放、计数页内查找 | `f`, `F`, `y f`, `y c`, `C`, `j/k/SPC`, `+/-`/`0`, `/`, `N`/`P` | `egfx-browser-hint-follow`, `egfx-browser-hint-copy-code`, `egfx-browser-caret-mode`, `egfx-browser-find`, `egfx-browser-zoom-in` | `egfx-browser-hint-chars`, `egfx-browser-hints-on-scroll`, `egfx-browser-zoom-step` |
| 书签、历史与下载 | 内置 SQLite 持久化、Netscape HTML 互通、下载管线 | `b`, `B`, `H`, `D` | `egfx-browser-bookmark-toggle`, `egfx-browser-bookmarks`, `egfx-browser-history`, `egfx-browser-downloads` | `egfx-browser-profile-directory`, `egfx-browser-download-directory` |
| 密码本与跨设备加密同步 | AEAD 加密密码库 + `auth-source` / `pass` 直通回填、TOTP 动态码、两步登录捕获、强密码生成、CSV 迁移导入、无中心服务器 256-bit `Sync Key` 多端同步（`folder` / `git` / `webdav` / `s3` / `mesh`）与跨设备标签投递 | `C-c C-p`, `A`（`f/g/w/V/Y/y/J`）, `M T` | `egfx-browser-password-fill`, `egfx-browser-password-save`, `egfx-browser-password-generate`, `egfx-browser-passwords`, `egfx-browser-import-passwords-csv`, `egfx-browser-sync-setup`, `egfx-browser-sync-join`, `egfx-browser-sync-now`, `egfx-browser-sync-status`, `egfx-browser-send-tab-to-device` | `egfx-browser-password-sources`, `egfx-browser-password-offer-save`, `egfx-browser-password-clipboard-clear-seconds`, `egfx-browser-sync-auto-interval`, `egfx-browser-sync-cookie-domains` |
| 隐私、无痕与多 Profile | 无痕标签、多账号隔离 Profile、单站清数据 / 遗忘站点、HttpOnly Cookie 检视与导出、桌面登录态导入、广告拦截、UA/代理 | `E`, `A`（`c/x/D/a/r/R/X/P/O/N/L/K/E/I/B/S/F/M/t/i/s/u/p`） | `egfx-browser-open-private`, `egfx-browser-clear-site-data`, `egfx-browser-forget-site`, `egfx-browser-clear-data`, `egfx-browser-site-cookies`, `egfx-browser-export-cookies`, `egfx-browser-open-in-profile`, `egfx-browser-profile-switch` | `egfx-browser-profiles-root`, `egfx-browser-active-profile`, `egfx-browser-adblock-enabled`, `egfx-browser-proxy`, `egfx-browser-user-agent` |
| 页面增强 | 自适应配色、阅读模式、自定义 UserScripts / UserStyles | `d`, `R`, `m`, `G u`, `G U` | `egfx-browser-color-scheme-toggle`, `egfx-browser-reader-mode`, `egfx-browser-userscripts-reload` | `egfx-browser-color-scheme`, `egfx-browser-dark-reader`, `egfx-browser-userscripts-directory`, `egfx-browser-userscripts`, `egfx-browser-userstyles` |
| 导出与调试 | 打印、分页/单页长卷 PDF、可视/整页截图、DevTools、Console REPL、源码 | `G`（`p/P/s/h/v/c/d/i`）, `I`, `<f12>` | `egfx-browser-export-pdf`, `egfx-browser-screenshot`, `egfx-browser-console`, `egfx-browser-view-source`, `egfx-browser-page-info` | `egfx-browser-pdf-paginated`, `egfx-browser-console-max-entries` |
| Emacs 生态融合 | `browse-url` 分流、`bookmark.el`、Org/MD 剪藏、Emacs 编文本框 | `e`, `y o`, `y m`, `y l`, `G b`, `C-x r m`/`b` | `egfx-browser-edit-field`, `egfx-browser-clip-org`, `egfx-browser-clip-markdown`, `egfx-browser-browse-url-install` | `egfx-browser-browse-url-rules`, `egfx-browser-clip-org-file`, `egfx-browser-edit-default-mode` |
| GPU 命令面板 | 居中 EGAF GPU 命令面板（页面实时开关条、3 栏键帽、原位子面板、`SPC` 全量模糊搜索、暗化遮罩背景；TTY 下自动回退 `transient`） | `?`, `C-c ;`, `s`, `M`, `A`, `G`, 点击 `≡` | `egfx-browser-menu`, `egfx-browser-group-menu`, `egfx-browser-session-menu`, `egfx-browser-privacy-menu`, `egfx-browser-tools-menu` | `egfx-browser-chrome-engine` |
| 环境自检 | 检查引擎、能力、SQLite 与原生模块状态 | `M-x egfx-browser-doctor` | `egfx-browser-doctor`, `egfx-browser-available-p`, `egfx-browser-state` | 无 |

---

## 2. 核心设计：三件事立刻上手

### 2.1 全量直按 + `?` 1:1 镜像速查面板

- **所有功能直接按键即可触发**，不需要先弹菜单。
- 高频操作是单键（如 `o`、`l`、`r`、`t`、`b`、`d`、`R`、`m`、`f`、`e`、`v`、`x`、`z`、`q`），低频归类操作统一用 **4 组语义前缀**：
  - `y`：复制与剪藏（`y y` / `y f` / `y c` / `y s` / `y o` / `y m` / `y l`）
  - `M`：Tab 界面模式与命名会话（`M y` 实时切换 Tab 风格、`M b` 垂直侧边栏、`M p` 悬浮标签卡、`M s`/`r`/`l`/`d` 存取会话）
  - `A`：隐私、广告拦截、Profile、代理与权限（按 `A` 即刻弹出分组面板，或直按 `A a` / `A P` / `A O` / `A X`）
  - `G`：导出、截图、DevTools、Console、UserScripts 与 `browse-url`（按 `G` 弹出，或直按 `G s` / `G P` / `G c`）
- 按 **`?`**（在输入框或透传态下按 `C-c ;` 或点击顶栏右侧 `≡`）弹出浮动速查面板：**面板里展示的每一个键都与直接按键 100% 一致**。忘记键位时按 `?` 看一眼，直接顺手按下去即可执行。
- 面板默认以居中浮动 `child-frame` 展示，不会挤压网页或播放中的视频；如需改回 Emacs 默认底部侧窗，设置：

```elisp
(setq egfx-browser-menu-display 'side-window)
```

### 2.2 EGAF 120 FPS 三态流体外壳、自动管家与双网页并排分屏

GUI 窗口下，`egfx-browser` 默认通过常驻 `egaf` 120 FPS GPU 画布渲染标签栏与导航栏（`egfx-browser-chrome-engine` 默认为 `'egaf`，彻底移除字符 `header-line-format`，终端 TTY 下自动回退 `'text`）：

- **三种视口自适应形态**：
  1. **40 px 流体单行顶栏（`topbar`，默认）**：自动同步当前 Emacs frame 中英文字体栈与扁平配色，渲染真实 `16x16` 网站图标与完整工具栏状态角标（`INPUT`/`PASS`/`KEEP-ALIVE`/`125%`/查找计数/下载进度/底部 `2px` 加载进度条），支持丝滑横向滚动、拖拽重排、中键关页、右键上下文菜单、常驻磁贴一键静音角标、内联彩色自动分组块（`● GitHub · 3`），鼠标悬停非激活标签自动弹出**真实网页缩略图预览卡**（`egfx-browser-hover-preview`）。
  2. **0 顶栏 · 260 px 全高侧栏（`sidebar`，宽窗 `>= 900 px` 下按 `s-b`）**：将后退/前进/刷新、双页分屏、星标收藏、菜单与可点击地址/瞬移搜索栏直接内嵌到侧栏顶部，彻底消灭顶部高度损耗（`y = 0`），把 100% 垂直高度还给网页内容。
  3. **窄分屏浮动抽屉（`drawer`，Emacs 分屏 `< 900 px` 下按 `s-b`）**：左边写代码、右边开窄浏览器窗时，侧栏自动转为悬浮 `child-frame` 抽屉叠在左缘（底层 `egfx` 精准打洞，0 像素挤压网页排版），选完标签即自动收起。
- **零心智自动管家**：
  - **4 宫格常驻磁贴（Pinned Dock，`x`）**：固定时锚定 `pinned-home-url`；对跑偏的常驻页按 `q` 先一键跳回锚定首页（`egfx-browser-pinned-reset`），已在首页按 `q` 则切走焦点绝不误杀（`C-u q` 才强关）；后台发声磁贴角标支持免切页一键静音。
  - **紧邻父页生长与零打字自动成组（`egfx-browser-auto-stack`）**：页面点开的子链接紧贴父页右侧生长，关掉子页自动回父页；同一父页连开 `>= 2` 子页或同域名 `>= 3` 页自动聚合成彩色折叠组；设为 `nil` 时实时解散自动生成的分组并保留手动分组。
  - **可选两段式时间衰减**（默认均为 `nil` 关闭，不擅自销毁后台网页导致重载）：按需配置 `egfx-browser-auto-suspend-minutes` 静默释放闲置后台 WebView 内存归 `0 MB`（自动豁免可见/分屏、常驻磁贴、放歌、`need=human` 与 24/7 保活页）；按需配置 `egfx-browser-auto-archive-hours` 将久未触碰的普通标签折入侧栏底部的「早些时候」抽屉。
- **三合一空间（Spaces）、层级书签树、双栏瞬移总控与双页并排**：
  - **三合一空间（`M S` 切换、`M N` 新建、`M E` 配置）**：一个 Space 原子绑定**标签集合 + Cookie 账号 Profile + 代理/远端路由**，可选 `egfx-browser-auto-project-space` 随 `project.el` 自动切换。
  - **标签组 ⇄ 层级书签夹双向流转（`M G`，书签页 `M` 移动目录 / `G` 整夹打开）**：支持 `/` 分隔多级书签树（如 `"Research/2026/Rust"`）；点分组旁「归档」（`M G`）一键存入层级书签夹并释放内存，随时整夹重新展开为彩色标签组。
  - **双栏瞬移总控（Omni-Switcher，`s-k` / `v`）**：焦点直接落在居中悬浮卡片顶部输入框内（零底部 minibuffer 提示），一框统搜已开标签、早些时候、层级书签夹与 `FTS5` 读过的网页正文，完整支持系统中文输入法、右侧实时网页缩略图预览与 `C-j` 直接并排对照打开。
  - **内置双网页并排分屏（Split View，`|` / `s-\`）**：不打乱外部 Emacs 窗口布局，在单个浏览器窗口内左右并排挂载两个原生 WebView（`egfx-browser-split-toggle` / `egfx-browser-split-view` / `egfx-browser-split-swap` / `egfx-browser-split-close`）。

### 2.3 无感自动焦点与透传（`C-z`）

- **默认浏览态**：所有浏览器快捷键、Emacs 移动键（`C-n/p/v`/`M-v`/`M-</>`）、macOS 浏览器组合键（`s-l`/`s-r`/`s-t`/`s-w`/`s-1..9`）、触摸板双指左右滑前进后退、选中文字后 `M-w` / `s-c` 复制均直接生效，且绝不占用用户保留的 `C-c <字母>`。
- **自动输入态（`INPUT`）**：鼠标点进网页输入框（`<input>` / `<textarea>` / 富文本）或按 `i` / `M-i` / `f` 选中输入框时，自动交出 OS 焦点与原生中文输入法；点空白处、跳页或按 `ESC` / `C-g` 秒回浏览态。网页加载时自带的 `<input autofocus>` 不会偷偷抢走焦点。
- **单键透传态（`PASS`）**：在 GitHub（`?`/`.`/`t`）、Figma、Notion、网页游戏等自带单键快捷键的站点，按 `C-z` 开启透传，把所有单键原样发给网页；按 `ESC`、`C-g` 或点击顶栏 `PASS` 退出。

---

## 3. 完整快捷键总表（`egfx-browser-mode`）

### 3.0 键位预设与自定义覆盖

`egfx-browser` 内置两套键位预设（`egfx-browser-keymap-style` 设为 `'default` Emacs 优先或 `'vimium` 官方 Vimium 预设），并把 `egfx-browser-mode-map` 动态叠在当前预设之上，支持两种方式自由改键，且切换预设时不丢失：

- **声明式覆盖（`egfx-browser-keybindings`）**：配置 `(按键 . 命令)` 列表，值为 `nil` 可解除预设中对应按键（裸 `ESC` 固定用于交还焦点，不可覆盖）：
  ```elisp
  (setq egfx-browser-keymap-style 'vimium
        egfx-browser-keybindings
        '(("h"   . egfx-browser-back)
          ("l"   . egfx-browser-forward)
          ("DEL" . egfx-browser-back)
          ("<"   . egfx-browser-scroll-top)
          (">"   . egfx-browser-scroll-bottom)
          ("w"   . egfx-browser-copy-url)))
  ```
- **标准 Emacs 改键方式**：直接对 `egfx-browser-mode-map` 使用 `keymap-set`、`define-key` 或 `use-package :bind`，优先级高于两套预设（`egfx-browser-default-mode-map` / `egfx-browser-vimium-mode-map`），实时切换 `egfx-browser-keymap-style` 时保持生效。
- **动态 `?` 速查面板**：按 `?` 打开的 `transient` 菜单实时同步用户改键，自动避让前缀键冲突。

### 3.1 导航与翻页

| 按键 | 命令 | 说明 |
| --- | --- | --- |
| `o` | `egfx-browser-goto` | 当前标签打开 Omnibar（支持网址、搜索、书签、历史、切标签） |
| `O`, `s-l` | `egfx-browser-edit-url` | 在 minibuffer 编辑当前 URL 并跳转 |
| `l`, `M-<left>`, `s-[` | `egfx-browser-back` | 后退（与顶栏 `←`、macOS 触摸板双指右滑共用历史栈） |
| `r`, `M-<right>`, `s-]` | `egfx-browser-forward` | 前进（与顶栏 `→`、macOS 触摸板双指左滑共用历史栈） |
| `L` | `egfx-browser-tab-history` | 单页历史直跳（在当前标签访问过的页面间任选跳转） |
| `g`, `s-r` | `egfx-browser-reload` | 刷新页面、唤醒休眠标签或重试错误页 |
| `C-u g`, `s-R` | `egfx-browser-reload` | 强制硬刷新（绕过 HTTP 缓存，兼容 Shift+点击 `↻`） |
| `S` | `egfx-browser-stop` | 停止加载 |
| `[[` / `]]` | `egfx-browser-prev-page` / `next-page` | 智能点击上一页 / 下一页链接 |

### 3.2 标签页与生命周期

| 按键 | 命令 | 说明 |
| --- | --- | --- |
| `t`, `s-t` | `egfx-browser-open` | 新建标签页（Omnibar，选中已开标签则直接切换） |
| `T` | `egfx-browser-open-background` | 新建后台懒加载标签（首次切到时才挂载 WebView） |
| `E` | `egfx-browser-open-private` | 新建无痕（隐私）标签页 |
| `] t`, `C-<tab>`, `s-}` | `egfx-browser-tab-next` | 切到下一个浏览器标签 |
| `[ t`, `C-S-<tab>`, `s-{` | `egfx-browser-tab-previous` | 切到上一个浏览器标签 |
| `s-1` .. `s-9` | `egfx-browser-tab-select` | 直达第 1..9 个标签（`s-9` 超过 9 个时跳末尾标签） |
| `s-k` | `egfx-browser-omni-switcher` | 打开双栏 EGAF 瞬移总控（`C-j` 直接双页并排对照打开） |
| `v` | `egfx-browser-tabs` | 打开 EGAF 瞬移总控（侧栏风格下展开/收起侧栏） |
| `s-b` | `egfx-browser-sidebar-toggle` | 切换 260px 全高侧栏（宽窗）或窄分屏浮动抽屉（`<900px`） |
| `\|`, `s-\` | `egfx-browser-split-toggle` | 开关内置双网页左右并排分屏（Split View） |
| `M y` | `egfx-browser-chrome-layout-set` | 实时切换浏览器壳层布局（`topbar` / `classic` / `sidebar` / `minimal`） |
| `M p` | `egfx-browser-tabs-popover` | 直接打开悬浮 `child-frame` 标签卡片 |
| `V` | `egfx-browser-switch-tab` | 通过 `completing-read` 模糊切换已打开标签 |
| `u`, `s-T` | `egfx-browser-undo-close` | 恢复最近关闭的标签（含滚动位置与缩放） |
| `c` | `egfx-browser-duplicate` | 复制当前标签页 |
| `x` | `egfx-browser-toggle-pin` | 固定 / 取消固定当前标签（靠左常驻，免受一键全关与自动休眠） |
| `z` | `egfx-browser-suspend` | 手动休眠当前标签（销毁原生 WebView 进程释放内存，切回自动恢复） |
| `q`, `s-w` | `egfx-browser-close` | 关闭当前标签（自动切到相邻浏览器标签） |
| `Q` | `egfx-browser-close-all` | 关闭全部未固定标签（`C-u Q` 连同固定标签一并关闭） |

### 3.3 滚动、缩放、查找与页面视图

| 按键 | 命令 | 说明 |
| --- | --- | --- |
| `j`/`k`, `n`/`p`, `C-n`/`C-p`, `<down>`/`<up>` | `egfx-browser-scroll-down` / `up` | 纵向滚动（自动识别 SPA 内部可滚容器） |
| `C-b`/`C-f`, `<left>`/`<right>` | `egfx-browser-scroll-left` / `right` | 横向滚动（Vimium `z H` / `z L` 直达最左 / 最右边缘） |
| `SPC`/`C-v`/`<next>`, `DEL`/`S-SPC`/`M-v`/`<prior>` | `egfx-browser-scroll-page-down` / `up` | 整屏翻页 |
| `<`/`M-<`, `>`/`M->` | `egfx-browser-scroll-top` / `bottom` | 跳到页首 / 页尾 |
| `f` / `F` | `egfx-browser-hint-follow` / `follow-background` | 键盘 Link Hints（前台点击或聚焦输入 / 后台打开链接） |
| `i`, `M-i` | `egfx-browser-focus-input` | 直接聚焦主文本输入框并进入输入态 |
| `C-z` | `egfx-browser-toggle-passthrough` | 开关单键透传模式（`ESC`/`C-g` 临时退回 Emacs，`C-u C-z` 按站点持久化自动透传） |
| `d` | `egfx-browser-color-scheme-toggle` | 切换当前站点亮/暗配色（`C-u d` 循环全局策略 `auto`/`dark`/`light`） |
| `R` | `egfx-browser-reader-mode` | 开关页内阅读模式覆盖层（`C-u R` 抽取正文到 Emacs buffer 阅读） |
| `m` | `egfx-browser-toggle-mute` | 静音 / 取消静音当前标签音频 |
| `+`/`=`/`s-=`, `-`/`s--`, `0`/`s-0` | `zoom-in` / `out` / `reset` | 放大 / 缩小 / 重置 100%（按域名自动持久化记忆） |
| `/`, `C-s`, `s-f` / `C-r` | `egfx-browser-find` / `find-backward` | 页内向前 / 向后查找（零 DOM 污染高亮 + 实时计数） |
| `N` / `P` | `egfx-browser-find-next` / `previous` | 下一处 / 上一处匹配 |
| `C-g` | `egfx-browser-quit-or-clear-find` | 优先清除查找高亮或退出 Web 焦点，否则标准 `keyboard-quit` |

### 3.4 书签、历史、下载与 Emacs 协同

| 按键 | 命令 | 说明 |
| --- | --- | --- |
| `b` | `egfx-browser-bookmark-toggle` | 收藏 / 取消收藏当前页（`C-u b` 编辑元数据；Mesh 远程文件自动存 `mesh://<host>/<path>` 稳定地址） |
| `B` | `egfx-browser-bookmarks` | 打开 `*Browser Bookmarks*` 书签管理器 |
| `H` | `egfx-browser-history` | 打开 `*Browser History*` 历史记录管理器 |
| `D` | `egfx-browser-downloads` | 打开 `*Browser Downloads*` 下载管理器 |
| `e`, `C-c '`, `C-c C-e` | `egfx-browser-edit-field` | **Edit with Emacs**：拉取当前/主输入框到 Emacs 编辑，`C-c C-c` 回填 |
| `w`, `y y` | `egfx-browser-copy-url` | 复制当前页面 URL 到 kill ring |
| `M-w`, `s-c`, `y s` | `egfx-browser-copy-selection` | 复制网页选中文本到 kill ring |
| `y f` | `egfx-browser-hint-yank` | 通过 Link Hints 复制任意链接地址 |
| `y c` / `y T` / `y p` | `hint-copy-code` / `table` / `element` | 通过 Link Hints 复制代码块、HTML 表格（转 Markdown/Org）或段落引用块 |
| `y M` / `y O` | `copy-markdown-link` / `copy-org-link` | 直接复制当前页 `[标题](URL)` 或 `[[URL][标题]]` 到 kill ring |
| `y a` | `egfx-browser-selection-act` | 对当前网页选区执行可扩展 Emacs 动作（`egfx-browser-selection-actions`） |
| `C`（Vimium `c`） | `egfx-browser-caret-mode` | 键盘 Caret 光标浏览与 Visual 选区（`v`/`C-SPC` 标记，`y s`/`y a`/`y o`/`y m` 复制动作剪藏，`ESC`/`C-g` 退出） |
| `y o`, `C-c C-o` | `egfx-browser-clip-org` | 剪藏网页选中内容（无选区或 `C-u` 时剪藏整篇正文）为 Org |
| `y m` | `egfx-browser-clip-markdown` | 剪藏选中内容或整篇正文为 Markdown |
| `y l`, `C-c C-l` | `egfx-browser-org-store-link` | 存入标准 Org 链接 `[[URL][标题]]`（也支持原生 `M-x org-store-link`） |
| `&` | `egfx-browser-open-external` | 在系统默认外部浏览器打开当前页 |

### 3.5 三组语义子菜单（直接按前缀即可弹出或连按执行）

| 前缀与连按 | 命令 | 说明 |
| --- | --- | --- |
| `M +` / `M /` / `M =` | `memory-index-page` / `memory-search` / `memory-diff` | 立即索引当前页入 Page Memory、全文检索或对比上次访问差异 |
| `M S` / `M r` / `M v` / `M l` / `M X` | `session-switch` / `restore` / `save` / `list` / `delete` | 隔离切换工作区（选 `remote:*` 自动走远程连接），或恢复/保存/列出/删除本地标签会话（不混开、不串表） |
| `A c` / `A x` / `A D` | `site-cookies` / `clear-site-data` / `forget-site` | 检视当前站 Cookie（含 `HttpOnly`）与存储 / 清除单站数据 / 遗忘单站（数据+历史+覆写） |
| `A X` | `clear-data` | 按类型与时间清理当前 Profile 全部浏览数据 |
| `A a` / `A t` / `A i` / `A s` | `adblock-toggle-site` / `toggle` / `import-file` / `status` | 单站暂停广告拦截 / 全局开关 / 导入规则文件 / 查看状态 |
| `A P` / `A O` / `A N` / `A L` / `A K` | `profile-switch` / `open-in-profile` / `create` / `list` / `delete` | 切换默认 Profile / 在指定 Profile 开页 / 新建 / 列出 / 删除 |
| `A E` | `egfx-browser-export-cookies` | 导出原生 Cookie（含 `HttpOnly`）与 `localStorage` 为 Playwright `storageState.json`、Cookie JSON 或 Netscape `cookies.txt`（`0600` 权限） |
| `A I` / `A B` / `A S` / `A F` / `A M` | `import-site-cookies` / `import-browser-cookies` / `sync-domain-cookies` / `import-cookies-file` / `import-browser-bookmarks` | 复用桌面浏览器登录态（当前站 / 指定范围 / 常用域名 / 文件）与导入书签 |
| `A u` / `A U` / `A p` / `A r` / `A R` | `set-user-agent` / `set-site-user-agent` / `set-proxy` / `permissions` / `reset-permissions` | 切换单标签/全局（`C-u`）或站点级 User-Agent（`egfx-browser-site-rules`）/ 设置代理 / 站点权限 |
| `G p` / `G P` / `G s` / `G h` / `G v` | `print` / `export-pdf` / `screenshot` / `save-page` / `view-source` | 打印 / 导出分页 PDF（`C-u` 连续单页）/ 截图（`C-u` 整页）/ 保存 HTML / 查看源码 |
| `G c` / `G d` / `G i` | `console` / `devtools` / `page-info` | `*Browser Console*` REPL / 原生 DevTools（`<f12>` 开关，`C-u` 独立窗口/内嵌切换）/ 页面安全信息（`I`） |
| `G u` / `G U` / `G b` | `userscripts` / `userscripts-reload` / `browse-url-install` | 查看与重载 UserScripts / 安装或卸载 `browse-url` 路由（`C-u` 卸载） |
| `,`（`G S`）/ `G x` | `settings` / `reset-site` | 查看三层全局偏好与全部站点覆写 / 一键重置当前站点全部覆写 |
| `?`, `C-c ;` / `h` | `egfx-browser-menu` / `describe-mode` | 弹出 1:1 镜像速查面板 / 标准 Emacs 模式帮助 |

---

## 4. 重点功能实战教程

### 4.1 多 Profile 隔离与无痕浏览（最容易被忽略的强功能）

**Profile 是什么？**
每个 Profile 拥有**完全独立**的一套数据隔离边界：
- 独立的系统 WebView Cookie、LocalStorage、IndexedDB 与 HTTP 缓存（同时登录个人号与公司号互不干扰）；
- 独立的 `browser.sqlite` 数据库（书签、浏览历史、缩放与暗色/字体覆写、站点权限、下载记录与广告放行名单完全隔离）。

默认名为 `"default"`（存放在 `egfx-browser-profile-directory`），其余命名 Profile 存放在 `egfx-browser-profiles-root/<名称>/`。标签会话（Tab Sessions，记录各标签 URL 与所属 Profile）统一保存在全局默认库里，切换 Profile 不会让已保存的标签会话消失。

**日常怎么用？**
1. **新建一个工作 Profile**：按 `A N`（或 `M-x egfx-browser-profile-create`），输入名称如 `work`。
2. **临时在 `work` 里打开某个站点**（不影响当前默认 Profile）：按 `A O`（`egfx-browser-open-in-profile`），选 `work` 并输入网址。新标签的 Tab 栏和地址栏都会标出 `[work]`，里面登录的公司账号与个人标签完全隔离。
3. **把后续所有新标签都切到 `work`**：按 `A P`（`egfx-browser-profile-switch`）选 `work`。以后按 `t` 打开的新标签默认都归属 `work`；随时再按 `A P` 切回 `default`。
4. **查看 / 删除 Profile**：按 `A L` 列出全部 Profile；先关掉该 Profile 的打开标签后，按 `A K` 同时删除 Profile 目录与底层 OS WebView 数据容器（`default` 受保护不可删除，重建同名 Profile 不会复活旧登录态）。
5. **配合 `browse-url` 自动分流**：在 Emacs 配置里按域名自动进对应 Profile（见 4.6 节）。
6. **一次性无痕访问**：按 `E`（`egfx-browser-open-private`）开 `PRIV` 标签，使用纯内存临时存储，不写入历史、Cookie、缩放、下载记录与会话，关闭即清空。

- **自定义快捷键（`egfx-browser-keymap-style`、`egfx-browser-keybindings`、`egfx-browser-mode-map`）**：先通过 `egfx-browser-keymap-style` 选 `'default` 或 `'vimium`，再用 `egfx-browser-keybindings`（`(KEY . COMMAND)` 列表，`nil` 表示解绑）或直接 `keymap-set` / `use-package :bind (:map egfx-browser-mode-map ...)` 按需微调。`egfx-browser-mode-map` 在任意风格下始终生效且切风格不丢，侧边栏自动继承，裸 `ESC` 保持留空给原生焦点退出，按 `?` 弹出的速查菜单实时同步自定义键位。

### 4.1.1 复用桌面浏览器登录态、导出 Cookie 与书签（`A E`、`A I`、`A B`、`A S`、`A F`、`A M`）

每个 `egfx-browser` Profile 独立持有系统原生 WebView 存储，不锁桌面浏览器数据库，并支持按需把已登录会话导入当前 Profile（零外部依赖，完整支持 `HttpOnly`、`Secure` 与 `SameSite`）：

1. **当前站点一键同步（最常用，`A I` / `M-x egfx-browser-import-site-cookies`）**：浏览某个需要登录的网站（如 B 站、GitHub、Emacs China）时直接按 `A I`，自动从桌面浏览器（`egfx-browser-cookie-import-browser`，默认 `'auto` 优先 Chrome；`egfx-browser-cookie-import-profile` 默认 `"Default"`）解密并写入该站点的 Cookie，等原生存储落盘后自动刷新当前页。加 `C-u` 可手动选来源浏览器、Profile 与域名。
2. **自定义范围导入（`A B` / `M-x egfx-browser-import-browser-cookies`）**：交互选择来源浏览器（Chrome / Arc / Edge / Brave / Chromium / Vivaldi / Chrome Canary / Firefox）、源 Profile 与导入范围（当前站 / 手动输入域名列表 / 配置白名单 / 整套 Profile 迁移）。
3. **常用域名一键批量同步（`A S` / `M-x egfx-browser-sync-domain-cookies`）**：在配置里写好白名单即可一次同步：
   ```elisp
   (setq egfx-browser-cookie-sync-domains '("github.com" "bilibili.com" "emacs-china.org"))
   ```
4. **通用文件导入（`A F` / `M-x egfx-browser-import-cookies-file`）**：自动识别 Netscape `cookies.txt`（支持 `#HttpOnly_`）、Cookie JSON 数组与 Playwright `storageState.json`（同时恢复 Cookie 与各 origin 的 `localStorage`，不触发 macOS 钥匙串弹窗）。
5. **导出 Cookie 与 `storageState.json` 供 AI 浏览器复用（`A E`、`A c` → `e`、`M-x egfx-browser-export-cookies`、`egfx-browser-export-cookies-async`）**：导出当前站点根域、指定域名列表或整个 Profile（需二次确认）的原生 Cookie（完整保留 `HttpOnly`、`Secure` 与 `SameSite`），默认以 `0600` 权限写入 Playwright `storageState.json`（附带当前页 `localStorage`），也支持 Cookie JSON 数组（CDP / Puppeteer）与 Netscape `cookies.txt`（`#HttpOnly_`）。拒绝无痕标签且不打印明文值；外部 AI 工具开启 `M R` 后也可直接运行 `egfx-browser-ctl cookies --export --format storage-state [--domain example.com|all] --out state.json`。
5. **一键导入 Chrome / Arc / Edge / Brave 书签（`A M` / `M-x egfx-browser-import-browser-bookmarks`）**：直接读取明文 JSON 书签文件并保留目录标签，不弹钥匙串授权。
6. **边界说明**：macOS 上首次解密 Chromium Cookie 会弹一次系统钥匙串授权（`Chrome Safe Storage` 等），密钥只驻留内存且不打印明文；导入为单向快照并在 Profile 内持久化，无痕标签（`PRIV`）拒绝导入持久化桌面 Cookie；极少数绑定浏览器设备指纹的站点仍需在 `egfx-browser` 内登录一次。

### 4.1.2 导出 Cookie 与登录态给 AI 浏览器（`A E`）

在 `egfx-browser` 中登录网站后，按 **`A E`**（`M-x egfx-browser-export-cookies`，或在 `A c` 站点 Cookie 卡片里按 `e`），即可把完整原生 Cookie（包含 `HttpOnly`）导出给 Playwright、Puppeteer/CDP、AI 浏览器或 `curl` / `yt-dlp`：

1. **三种导出格式**：
   - **`storage-state`（默认，Playwright `storageState.json`）**：导出含 `HttpOnly`/`Secure`/`SameSite` 的 Cookie 与当前页 `localStorage`（`origins`），可直接传给 Playwright `newContext({ storageState })` 或 Playwright MCP `--storage-state`。
   - **`json`**：标准 Cookie JSON 数组，适配 CDP `Network.setCookies` 与 Puppeteer `page.setCookie`。
   - **`netscape`**：标准 Netscape `cookies.txt`（含 `#HttpOnly_` 前缀），可直接给 `curl -b` 或 `yt-dlp --cookies` 使用。
2. **默认安全边界**：默认只导出当前站根域名（`current-site`），也可选手动输入多个域名（`domains`）或导出整个 Profile（`all`，交互执行需二次确认）；无痕标签（`PRIV`）拒绝导出；导出文件自动设为仅当前用户可读写的 `0600` 权限，全程不把 Cookie 明文写入日志。
3. **Elisp 编程接口**：支持 `(egfx-browser-export-cookies FILE FORMAT SCOPE DOMAINS CALLBACK)` 直接落盘，或 `(egfx-browser-export-cookies-async CALLBACK DOMAINS INCLUDE-STORAGE BUFFER)` 在 Elisp 中异步获取结构化 Cookie 与 `localStorage` 数据。
4. **原生模块要求**：导出能力依赖原生 `export-cookies` 调用（macOS `WKHTTPCookieStore`、Linux `WebKitCookieManager`、Windows `ICoreWebView2CookieManager`）。如 `M-x egfx-browser-doctor` 未列出 `export-cookies`，请运行 `C-u M-x egfx-install-native` 更新预编译原生模块。

### 4.2 标签会话（`M`）与内存休眠（`z`）

标签会话（Tab Sessions）记录的是一组打开的标签页 URL、固定状态与各自所属 Profile（全局可见，与网页登录态 Cookie / Auth Session 相互独立）。

- **自动保存**：`egfx-browser-auto-save-session` 默认开启，退出 Emacs 时自动把所有非无痕标签保存到 `"default"` 会话；下次启动按 `M r`（仅一个保存会话时免确认直达）或在起始页点击「Restore」即可恢复，且**只立即加载当前活动页，其余标签全部懒挂载，打开几十个标签也不卡不占内存**。
- **按项目存多组标签**：例如查资料开了 8 个网页，按 `M v` 存为 `"research"`；切走做别的后，无论当前激活哪个 Profile，随时按 `M r` 选 `"research"` 都能一键找回。
- **手动/自动休眠**：对占内存的后台网页按 `z` 立即释放原生 WebView 进程（保留 URL、标题、缩放和滚动位置，切回或按 `g` 秒醒）；或配置 `(setq egfx-browser-auto-suspend-minutes 30)` 自动休眠超过 30 分钟未看的非固定静音标签。

### 4.3 原生广告与追踪拦截（`A`）

- 默认开启（`egfx-browser-adblock-enabled`），macOS 编译为 `WKContentRuleListStore` 原生字节码，Linux 使用 `WebKitUserContentFilterStore`，Windows 使用精准域名 `WebResourceRequested` 过滤，对页面加载零卡顿。
- 若某个网站（例如公司内网或支付页）被误拦：直接按 **`A a`**（或点击地址栏 `AD-OFF`）为当前域名单独放行，设置自动持久化。
- 导入外部 EasyList 或 hosts 规则文件：按 **`A i`** 选择 `.txt` 规则文件。
- 在配置里追加自定义规则（支持域名、`||domain^`、`@@||allow.com^`）：

```elisp
(setq egfx-browser-adblock-custom-rules '("||tracker.example.com^" "@@||good.example.com^"))
```

### 4.4 单站数据清理、遗忘站点、整 Profile 清理与网络设置（`A`、`I`）

隐私菜单（`A`）与页面信息卡（`I`）明确区分**单站点操作**与**整个 Profile 操作**：

- **检视当前站 Cookie 与存储（`A c` 或 `I` → `c`）**：直接读取系统原生 Cookie 存储（完整列出 `HttpOnly`、`Secure`、`Session` 标记）与 `localStorage` / `sessionStorage` 键数，底部提供单键操作 `c`（清除当前站数据）、`F`（遗忘当前站）与 `X`（清理整个 Profile 数据）。
- **清除当前站数据（`A x` / `M-x egfx-browser-clear-site-data`）**：只清除目标站点的 Cookie（含 `HttpOnly`）、HTTP 缓存与 Web Storage（`localStorage`、IndexedDB、Service Worker），保留浏览历史与暗色/字体/缩放等浏览器覆写，不影响其他站点。
- **彻底遗忘当前站（`A D`、`I` → `X` 或在 `*Browser History*` 中按 `F` / `M-x egfx-browser-forget-site`）**：对应 Firefox 的「遗忘此站点」，一次性清除当前 Profile 下该域名及其子域名的网站数据、严格域名边界匹配的历史记录，以及全部站点覆写（缩放、暗色、自定义字体、权限与广告放行名单）。
- **清理整个 Profile 浏览数据（`A X` / `M-x egfx-browser-clear-data`）**：按范围（`cookies+cache+storage` / `cache` / `cookies` / `history` / `storage` / `downloads` / `permissions` / `zoom` / `site-prefs` / `all`，选 `all` 时一并清空广告放行名单）与时间窗（1 小时 / 24 小时 / 7 天 / 全部）同步清理当前 Profile 的 SQLite 与原生 WebView 存储。
- **切换 User-Agent**：按 `A u`（`C-u A u` 全局生效），内置 `default`、`chrome-desktop`、`safari-macos`、`firefox-desktop`、`iphone-safari`、`android-chrome` 预设，也支持自定义字符串。切换 UA 时自动清理过期 HTTP 缓存并保留 Cookie 登录态。
- **配置代理**：按 `A p` 或设置 `egfx-browser-proxy`（支持 `nil` 系统默认、`"direct"` 直连、`http://127.0.0.1:7890`、`socks5://127.0.0.1:1080`），对新开标签生效。

### 4.5 三层设置体系、UserScripts、暗色模式与阅读模式

- **三层设置与持久化模型（`,`、`I`、`G x`）**：
  - **第一层（全局偏好）**：交互修改的全局设置（`C-u d`、`G D`、`C-u a`、`G f`、`M y`、`A t`、`A P`、`C-u A u`、`A p`）在 `egfx-browser-persist-settings` 为 `t`（默认）时自动持久化到默认 Profile 存储。重启恢复采用三方基线比对，你在 `init.el` 中修改过的新值始终优先。按 `,`（`egfx-browser-settings`）可一眼查看全部全局项来源（`[saved]` / `[init.el]` / `[default]`）与所有站点覆写清单，按 `R` 或运行 `M-x egfx-browser-settings-reset` 一键还原为 `init.el` 基线。
  - **第二层（站点覆写）**：单站暗色（`d`）、单站字体（`a`）、缩放（`+`/`-`/`0`）、单站广告放行（`A a`）与站点权限按域名 origin 持久化在当前 Profile 的 `browser.sqlite`，修改时立即同步同域名下所有已打开标签。菜单标签（`[dark/dr, site]` 与 `[dark/dr, auto]`）和 `I`（Page Info）明确标出状态来源；按 `G x`（`egfx-browser-reset-site`）一键清除当前站全部覆写。
  - **第三层（标签瞬时态）**：静音（`m`）、阅读模式（`R`）、透传（`C-z`）、单标签隐藏顶栏（`M h`）、单标签 UA（`A u`）与无痕标签（`E`）内的一切覆写均只驻留当前 buffer 内存，不落盘。
- **UserScripts / UserStyles 磁盘自动发现**：把脚本放入 `egfx-browser-userscripts-directory`（默认 `~/.emacs.d/egfx-browser/userscripts/`），命名以 `.user.js` 或 `.user.css` 结尾，支持标准头注释：

```javascript
// ==UserScript==
// @name My Custom Helper
// @match *://*.github.com/*
// @run-at document-end
// ==/UserScript==
console.log("egfx-browser userscript active");
```

改完文件后按 `G U`（`egfx-browser-userscripts-reload`）即刻热重载，按 `G u` 查看全部生效脚本与样式。
- **原生优先暗色与内置 Dark Reader（`d`、`G D`）**：默认 `egfx-browser-color-scheme` 为 `'auto`（跟随 Emacs 主题明暗），`egfx-browser-dark-reader` 默认 `'auto`（原生暗色站如 GitHub、crates.io、MDN 直接走系统 `prefers-color-scheme: dark` 原版暗色，0 篡改；纯浅色站自动启用内置 MIT 开源 Dark Reader 动态引擎，可通过 `egfx-browser-dark-reader-options` 微调 `:brightness`、`:contrast`、`:sepia`）。按 `d` 为单站切反色，再按一次切回与全局一致时自动清除覆盖恢复 `auto`；`C-u d` 切全局策略（`'auto` / `'dark` / `'light`），`G D` 随时切换 Dark Reader（`'auto` / `'force` / `nil`）；在 `*Browser Settings*`（`,`）站点行上可按 `d` 清配色、`f` 清字体、`x` 整行重置。
- **内置中英文网页字体插件（`a`、`G f`、`G r`）**：按 `a` 一键把当前站点的正文与代码块切换为你配置的中英文字体并按域名持久化记住（`C-u a` 切换全局默认开启 `'always` / 按需 `'manual`），地址栏亮出 `Aa` 徽标；内置图标字体 / PUA 图标字符 / SVG / KaTeX / MathJax 双重保护，换字体绝不把图标变成方框 `□`。默认字族变量为 `nil`（沿用系统中性回退栈）；按 `G f` 可随时切换预设（`pragmata-wenkai`、`emacs-frame` 自动同步 Emacs 当前字体、`inter-pingfang`、`georgia-songti`、`jetbrains-wenkai`）或从系统已装字体交互式自选，即时生效无需刷页。
- **阅读模式（`R`）**：基于 Live-DOM 预清洗与按需懒注入的内置 MIT Defuddle 引擎，按 `R` 在页内展开采用你所配字体栈的净读视图，再按 `R` 无刷新退出；按 `C-u R` 把抽取后的文章（含对齐表格、提示块、定义列表、嵌套任务列表与可点击链接）导入原生 Emacs buffer 阅读。

### 4.6 Emacs 深度生态融合

1. **`browse-url` 按域名自动分流**：

```elisp
(setq egfx-browser-browse-url-rules
      '(("corp\\.example\\.com" . (:profile "work")) ; 公司内网自动进 work profile
        ("bank\\.example\\.com" . external)          ; 网银交回系统默认浏览器
        ("secret\\.example\\.com" . private)         ; 敏感站点自动进无痕标签
        ("docs\\.example\\.com" . background)))      ; 文档链接后台懒加载
(egfx-browser-browse-url-install) ; 或随时按 G b 安装，C-u G b 恢复
```

2. **`bookmark.el` 跨文件与网页统一书签**：在浏览器里按标准 `C-x r m` 设书签，在任意代码 buffer 按 `C-x r b`（或 `C-x 4 r b`）直接跳回网页并复用已打开标签。
3. **Org 与 Markdown 剪藏**：选中网页内容（含表格、代码块或富文本段落）后按 `y o`（Org）或 `y m`（Markdown）按真实 DOM 结构一键剪藏；未选中或加 `C-u` 时抽取整篇正文，完整保留表格（含对齐、`|` 转义与 Org 跨行跨列展开）、各类高亮代码块、行内格式、绝对链接与图片、嵌套与任务列表、定义列表、提示块、折叠块、脚注与 LaTeX 数学公式。若配置 `(setq egfx-browser-clip-org-file "~/org/inbox.org")`，`y o` 直接追加到该文件。
4. **Edit with Emacs（`e` / `C-c '` / `C-c C-e`）**：在网页任意评论框、GitHub Issue、富文本区或 CodeMirror 5/6 代码编辑器（通过编辑器 API 读写整篇文档，不截断虚拟滚动区域）按 `e`、`C-c '` 或 `C-c C-e`，拉进原生 Emacs buffer 用全部编辑能力写完后：
   - `C-c C-c`：写回网页（兼容 React/Vue 受控组件；若写回失败自动保留文本到 `kill-ring`）并关闭编辑 buffer；
   - `C-c C-s`：实时同步到网页但保留编辑 buffer；
   - `C-c C-k`：放弃修改并关闭。
5. **HTTP Basic / Digest 认证确认**：已保存的 `auth-source` 凭据仅在 `https://` 或本机回环 `http://` 页面的同站质询下提供，并按 HTTP/HTTPS 端口过滤（避免混入 SSH / 数据库凭据），发送前始终要求用户显式确认；拒绝时自动回落到手动输入。

---

## 5. 列表管理器快捷操作（`B` / `H` / `v` / `D` / `G c`）

所有内置管理器统一遵守 `j` / `k` 上下移动、`RET` / `o` 打开或切换，绝不把 `j`/`k` 绑定到删除：

- **`*Browser Bookmarks*`（`B`）**：`RET`/`o` 打开、`T` 后台打开、`e` 编辑、`d` 删除、`w` 复制 URL、`/` 过滤、`I` 导入 Chrome/Firefox/Safari HTML 书签、`E` 导出 HTML。
- **`*Browser History*`（`H`）**：`RET`/`o` 打开、`T` 后台打开、`d` 删除单条、`F` 遗忘该站点、`w` 复制 URL、`/` 过滤、`C` 按天或按域名清理历史。
- **`*Browser Tabs*` 侧边栏（`v` / `s-b`）**：`j`/`k` 移动、`RET`/`SPC` 切换、`d` 关闭、`x` 固定、`m` 静音、`z` 休眠、`q`/`v`/`ESC` 收起；同时完整继承主浏览器快捷键（光标在侧边栏时按 `?`/`o`/`t`/`u`/`l`/`r`/`g`/`M`/`A`/`G`/`s-1..9` 自动作用于主浏览器窗）。
- **悬浮 Tab 卡片（文本壳层下按 `v` 或 `M p`）**：支持多词、子序列与中文输入法实时模糊搜索，`↑`/`↓`/`C-n`/`C-p` 无闪烁移动、`RET` 打开、`M-1..9` 直跳、`C-k` 关闭、`M-p` 固定、`C-t` 新建、`ESC` 关闭。
- **`*Browser Downloads*`（`D`）**：`RET` 按 `egfx-browser-download-open-action` 打开文件（默认 `'system` 走系统默认应用，`C-u RET` 或 `e` 显式在 Emacs 打开）、`o` 在系统文件管理器（Finder / Explorer / 文件夹）定位高亮该文件、`d` 打开所在 Dired 目录、`R` 转交远端下载、`x` 取消下载、`c` 清除已完成记录。
- **`*Browser Console*`（`G c`）**：`e`/`RET` 在目标网页执行 JS REPL、`/` 按级别或关键词过滤、`c` 清空日志。

---

## 6. 常用配置参考（`defcustom`）

- **外观、全局缩放、标签栏与自定义字体**：`egaf-scale`（EGAF 全局缩放，统一作用于浏览器壳层、Omni-Switcher、GPU 命令面板、`egaf-ncm` 等全部 EGAF 应用：默认 `'auto` 自动跟随系统 DPI 与 Emacs 字体高度，可设为倍率如 `1.25` 或 `'(:fixed . N)`；在任意 EGAF buffer 中也可用 `C-x C-+` / `C-x C--` / `C-x C-0` 实时调节）、`egfx-browser-ui-scale`（浏览器单独覆写，默认 `'inherit` 继承 `egaf-scale`）、`egfx-browser-chrome-engine`（`'egaf`/`'text`）、`egfx-browser-chrome-layout`（`'topbar`/`'classic`/`'sidebar`/`'minimal`）、`egfx-browser-chrome-theme`（`'auto`/`'chrome`/`'light`/`'dark`）、`egfx-browser-show-chrome`（`t`）、`egfx-browser-show-mode-line`（默认 `t` 保留 Emacs 底部 `mode-line`，仅在 `<f11>` / HTML5 全屏时自动隐藏；设为 `nil` 可在 EGAF 壳层窗口自动隐藏并在切换普通 buffer 时立即恢复）、`egfx-browser-topbar-height`（默认 `'auto`，支持行数整数如 `2`、字体倍率 `em` 如 `2.2`、窗口比例、`'(dp . 40)` 或 `'(px . 40)`）、`egfx-browser-sidebar-width`（默认 `'auto`，支持字符列数如 `30`、窗口比例如 `0.2`、`em`、`'(dp . 260)`、`'(px . 260)`）、`egfx-browser-sidebar-side`（`'left`/`'right`）、`egfx-browser-tab-max-width`（默认 `'auto`，超量时按 Chrome 策略四档渐进压缩、不横向滚动；设 `nil` 或 `'fill` 铺满可视标签区均分；亦支持列数整数、比例、`em`、`'(dp . N)`、`'(px . N)`）、`egfx-browser-pinned-tab-style`（`'icon-only`/`'icon-title`）、`egfx-browser-show-favicons`（`t`）、`egfx-browser-show-load-progress`（`'icon`/`'percent`/`nil`）、`egfx-browser-narrow-drawer-threshold`（默认 `'auto`，支持字符列数如 `100`、比例、`em`、`'(dp . 900)`、`'(px . 900)`）、`egfx-browser-hover-preview`（`t`）、`egfx-browser-hover-url-display`（`'overlay`/`'echo`/`nil`）、`egfx-browser-omnibar-style`（`'popup` 默认浮动卡片 / `'minibuffer` 原生 minibuffer 输入）、`egfx-browser-panel-style`（`'popup`/`'buffer`）、`egfx-browser-workspace-dock`（`'auto`/`'bottom`/`'right`）、`egfx-browser-color-scheme`（`'auto`/`'dark`/`'light`）、`egfx-browser-dark-reader`（`'auto`/`'force`/`nil`）、`egfx-browser-dark-reader-options`（`'(:brightness 100 :contrast 100 :sepia 0)`）、`egfx-browser-font-override`（`'manual`/`'always`/`'never`）、`egfx-browser-font-latin`、`egfx-browser-font-cjk`、`egfx-browser-font-mono-latin`、`egfx-browser-font-mono-cjk`、`egfx-browser-font-scale`、`egfx-browser-font-line-height`、`egfx-browser-font-presets`。
- **导航、画中画与搜索**：`egfx-browser-home-url`、`egfx-browser-search-url-format`、`egfx-browser-search-engines`、`egfx-browser-new-window-in-background`、`egfx-browser-external-browser-function`、`egfx-browser-pip-fallback-to-frame`（`t`）、`egfx-browser-pip-frame-position`（`'bottom-right`）、`egfx-browser-pip-frame-size`（默认 `'auto` 按 16:9 随缩放派生，或 `'(WIDTH . HEIGHT)` 支持列/行数、比例、`'(dp . N)`、`'(px . N)`）。
- **交互、快捷键与自动成组**：`egfx-browser-keymap-style`（`'default`/`'vimium`）、`egfx-browser-keybindings`、`egfx-browser-auto-focus`（`t`）、`egfx-browser-auto-stack`（`t`）、`egfx-browser-auto-stack-children-threshold`（`2`）、`egfx-browser-auto-stack-domain-threshold`（`3`）、`egfx-browser-scroll-step`（`80`）、`egfx-browser-zoom-step`（`0.1`）、`egfx-browser-hint-chars`、`egfx-browser-hints-on-scroll`（`'reposition`/`'cancel`）、`egfx-browser-find-case-sensitive`、`egfx-browser-next-page-patterns`、`egfx-browser-prev-page-patterns`。
- **存储、会话、协同代理与休眠**：`egfx-browser-profile-directory`、`egfx-browser-profiles-root`、`egfx-browser-active-profile`、`egfx-browser-persist-settings`（`t`）、`egfx-browser-cookie-import-browser`（`'auto`）、`egfx-browser-cookie-import-profile`（`"Default"`）、`egfx-browser-import-browser-directories`、`egfx-browser-cookie-sync-domains`、`egfx-browser-download-directory`、`egfx-browser-download-open-action`（`'system`/`'smart`/`'reveal`/`'emacs`）、`egfx-browser-remote-download-target`（`'local`）、`egfx-browser-remote-notify-new-ports`（`t`）、`egfx-browser-closed-tabs-max`（`50`）、`egfx-browser-auto-save-session`（`t`）、`egfx-browser-restore-session-on-startup`（`'ask`）、`egfx-browser-session-scope`（`'global`/`'project`/`'instance`）、`egfx-browser-client-label`、`egfx-browser-restore-form-drafts`（`nil`）、`egfx-browser-server-policy`（`'on-demand`/`'always`/`'disabled`）、`egfx-browser-remote-control`（`nil`）、`egfx-browser-status-hook`、`egfx-browser-auto-suspend-minutes`（`nil`）、`egfx-browser-auto-archive-hours`（`nil`）、`egfx-browser-auto-project-space`（`nil`）、`egfx-browser-memory-auto-index`（`t`）。
- **隐私、网络与脚本**：`egfx-browser-adblock-enabled`（`t`）、`egfx-browser-adblock-custom-rules`、`egfx-browser-adblock-allowlist`、`egfx-browser-user-agent`、`egfx-browser-user-agent-presets`、`egfx-browser-proxy`、`egfx-browser-permission-policy`（`'ask`/`'deny`/`'allow`）、`egfx-browser-file-chooser-style`（`'native`/`'emacs`）、`egfx-browser-dialog-handler`、`egfx-browser-userscripts`、`egfx-browser-userstyles`、`egfx-browser-userscripts-directory`。
- **生态集成与调试**：`egfx-browser-browse-url-rules`、`egfx-browser-browse-url-default-action`、`egfx-browser-browse-url-fallback`、`egfx-browser-clip-org-file`、`egfx-browser-edit-default-mode`、`egfx-browser-edit-focus-web-on-commit`、`egfx-browser-pdf-paginated`（`t`）、`egfx-browser-console-max-entries`（`500`）、`egfx-browser-message-hook`。

---

## 7. Elisp / Agent 自动化接口与故障排查

外部脚本或 AI Agent 可直接通过 `(require 'egfx-browser)` 调用公共 API（完整导出清单见 [egfx-browser.el](../egfx-browser.el) 头部 Commentary）：

- 打开与查询：`(egfx-browser-open URL)`、`(egfx-browser-open-in-profile "work" URL)`、`(egfx-browser-open-html HTML :title "Preview")`、`(egfx-browser-state &optional BUFFER)`。
- 异步执行页面 JS：`(egfx-browser-eval-js "document.title" (lambda (ok val) ...))`。
- 诊断环境：运行 `M-x egfx-browser-doctor`（或 `(egfx-browser-doctor)`）检查当前 GUI frame、`egfx` 原生容器、`egfx-browser-webview.{dylib,so,dll}`、活跃引擎能力、SQLite 存储路径、运行时内核（`egfx-meshd` 与 Python 回退）及无头宿主状态。
- 本地浏览器与 24/7 远程浏览器服务（`M-x egfx-browser-remote-connect` 与 `bin/egfx-browser-ctl`）：
  - 远程浏览器服务（本机 120 FPS 原生渲染 + `< 30 ms` 本地优先秒级恢复 + 离线缓存容错 + 远端开发工作流闭环）：在本机 GUI Emacs 执行 `M-x egfx-browser-remote-connect`（`M c`，断开用 `M x`）或 `egfx-browser-ctl remote <host> [<URL>]`，先在 `< 30 ms` 内秒级恢复本地 Shadow WAL 缓存标签与身份库（仅挂载当前激活页，后台标签零内存懒加载），随后后台异步并发竞速 Tailnet、局域网与 RFC 5389 STUN 加密 UDP 打洞（支持切 Wi-Fi 与合盖唤醒漫游重连，UDP 不通自动回退自愈 SSH 隧道）并无感增量对账（URL 未变的已开页面零重载），隔离绑定至独立 Profile `remote-<host>`。默认启用智能分流（`split`，按 `M e` 可实时切至 `full` 全局远端出口）。远端监听中的 Web 开发端口每 3 秒自动热感知（`egfx-browser-remote-notify-new-ports`）并直接置顶出现在 `o` 地址栏候选列表（`[REMOTE <host>:<port> · <proc>]`，也可按 `M O` 打开）；在远端配置 `export BROWSER=egfx-browser-open` 后，远端命令行 OAuth 登录链接或远端本地静态文件（`egfx-browser-open ./report.html`，或在本地按 `M F` / `M-x egfx-browser-remote-open-file` 浏览远端目录）免手起 `http.server` 秒弹到本机 Emacs 120 FPS 渲染；远端标签点网页 `<input type="file">` 上传时（`egfx-browser-file-chooser-style` 默认 `'auto`）可直接浏览并拉取远端服务器文件，按 `M D`（`egfx-browser-remote-download`）、在 `*Browser Downloads*` 按 `R`（`egfx-browser-download-to-remote`）或设 `egfx-browser-remote-download-target` 为 `'remote` 可携带当前页 `HttpOnly` Cookie 把大文件直接下载落盘到远端服务器并实时回显进度。所有页面均在本机原生 WebView 内 100% 原生运行，与远端双向同步权威标签列表、`HttpOnly` Cookie、`localStorage`/`sessionStorage`、跨重启前进后退历史（`l` / `r` / `L`）、滚动位置、音视频进度与表单草稿；按 `q` 关标签永久删除不复活，远端离线时自动进入 `[<host>:OFFLINE]` 本地缓存模式，网络恢复后自动重连同步。
  - 崩溃安全 WAL 与多会话切换：`(egfx-browser-session-switch "work")` 秒切工作区会话，`(egfx-browser-session-fork "experiment")` 在不刷页面的前提下原地分叉会话。
  - 双通道运行时内核与 CLI（`bin/egfx-browser-ctl`，与 `egfx-mesh` 共用统一静态 Rust 内核 `egfx-meshd`）：
    - **自动安装与发现**：通过 `M-x egfx-install` / `M-x egfx-install-update` 安装更新 `egfx-browser`（或执行 `M-x egfx-install-native RET egfx-mesh` / `egfx-browser-host`，或开启 `egfx-install-auto-native` 首次使用自动拉取）会自动下载并 SHA-256 校验预编译 `egfx-meshd`（至 `${XDG_CACHE_HOME:-~/.cache}/emacs-gfx/native/egfx-mesh/1/`）与无头 WebView 宿主 `egfx-browser-host`（至 `${XDG_CACHE_HOME:-~/.cache}/emacs-gfx/native/egfx-browser-host/2/`）；Emacs 与 `bin/egfx-browser-ctl` 均自动发现这些缓存二进制并透传 `EGFX_BROWSER_APP_ROOT`。
    - **Rust 内核完整能力（`engine="rust-kernel"`）**：支持后台保活页面表 `M P` 与单键 24/7 保活切换 `M g`（`ps`/`bg`/`fg`/`suspend`）、`FTS5` 中英文全文记忆库检索 `M /`（自动接入 `o` 地址栏与 `H` 历史）与块级差分 `M =`（`memory`）、双周期自学习抗噪 24/7 语义守望者 `M w` / `M W`（`watch`）、网页交互快捷动作录制编译与 `< 50 ms` 执行 `M a` / `M A`（`syscall`，保存时自动把当前标签的 `HttpOnly` 登录 Cookie 同步入 `OriginVault`），及 `eye`/`show`/`pty`/`fs`/`rg`/`route`/`inbox`/`nodes`；连接远端时自动透明委派至远端服务器执行，本地 `--headless` 与 `SERVER_LIVE` 常驻标签由预编译无头宿主 `egfx-browser-host` 执行。
    - **零二进制 Python 回退模式（`engine="python-fallback"`，无 Rust 内核或设置 `EGFX_BROWSER_FORCE_PYTHON_CTL=1` 时启用）**：支持 `check`、`sessions`、`session`、`tabs`、`open`、`close`、`remote`、`extract`、`eval`、`nav`、`cookies`、`shot`、`pdf`、`status`、`events`、`stop`。调用仅 Rust 内核支持的 CLI 命令或 RPC 会立即返回退出码 `1`、`error="unsupported"`、`need="rust-kernel"` 并给出安装指引；Emacs 会在开始录制快捷动作等操作前校验能力，避免录完才在保存阶段报错。
    - **远控安全门禁**：外部 CLI 访问本地活页 DOM 默认受 `egfx-browser-remote-control` 保护（未开启时返回退出码 `1`、`error="blocked"`、`need="human"`）。
  - 人机接力（`need=human`）：外部脚本遇到扫码或二次验证时调用 `egfx-browser-ctl status set --state blocked --kind auth --need-human --msg "请扫码"` 并通过 `egfx-browser-ctl events --wait-resolved <tab_id>` 零轮询挂起；Emacs 顶栏胶囊即时点亮琥珀色提示并触发 `egfx-browser-status-hook`，人工完成后按 `C-c C-c`（`egfx-browser-tab-resolve-activity`）即刻唤醒等待中的 CLI。
