# egfx-browser

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egfx-browser/">中文手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓库</a>
</p>

> **只读投影仓库。** 本仓库镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `apps/egfx-browser/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

面向 GNU Emacs 29.1+ 的跨平台原生 GUI 浏览器。

`egfx-browser` 复用 `egfx` 的纯原生容器托管模式（`native-container` / `EGFX_GPU_NONE`），直接将操作系统内置的多进程浏览器引擎挂载进 Emacs 窗口，不打包 CEF、不修改 Emacs 二进制，也不做离屏像素拷贝：

- **macOS**：`WKWebView`（系统 `WebKit.framework`）
- **Linux**：`WebKitGTK`（运行时 `dlopen` 加载 `libwebkit2gtk-4.1.so.0`，无需 `-dev` 头文件，原生适配 PGTK Wayland / X11 与 X11-GTK3）
- **Windows**：Edge `WebView2`（纯 C COM + 运行时加载器或注册表自动发现，无需 SDK 头文件）

## 核心特性

- **EGAF 120 FPS 三态自适应流体外壳、实时悬停缩略图预览与双网页并排分屏（`egfx-browser-chrome-engine`）**：GUI 下默认启用基于 `egaf` 的 120 FPS 硬件加速浏览器外壳（自动继承当前 Emacs frame 中英文字体栈与扁平克制配色、渲染真实 `16x16` 网站图标并保留全部状态角标，隐藏字符 `header-line`，终端 TTY 下自动回退 `'text`）：**① 40 px 流体单行顶栏（`topbar`）**（丝滑横向滚动、拖拽重排、中键关页、右键原生上下文菜单、内联彩色自动分组块，悬停非当前标签即弹出真实 WebView 缩略图预览卡）；**② 0 顶栏 · 260 px 全高侧栏（`sidebar`）**（宽窗 `>= 900 px` 下按 `v` / `s-b` 展开，后退/前进/刷新与可点击地址栏直接内嵌至侧栏顶部，把 100% 垂直高度还给网页）；**③ 窄分屏浮动抽屉（`drawer`）**（Emacs 左右写代码+看文档分屏 `< 900 px` 时按 `s-b` 以悬浮 `child-frame` 抽屉滑出，0 像素挤压网页宽度，选完即收）；并内置**双网页并排分屏（Split View）**（`|` / `s-\`、`egfx-browser-split-toggle` / `egfx-browser-split-view` / `egfx-browser-split-swap`），在单个 Emacs 浏览器窗口内左右同时挂载两个原生 WebView 对照阅读。
- **零心智自动管家、三合一空间（Spaces）与双栏瞬移总控（Omni-Switcher `s-k`）**：**4 宫格常驻磁贴（Pinned Dock）**（按 `x` 钉住首页锚点 `pinned-home-url`，防 `q` 误关：跑偏先一键回首页、已在首页则切走不关，`C-u q` 才强关；后台发声标签角标一键静音免切页）；**紧邻父页生长与零打字自动成组（Auto-Stacking）**（`egfx-browser-auto-stack`，子链接紧挨父标签右侧打开、关掉自动回父标签；同源连开 `>= 2` 子页或同域名 `>= 3` 页自动聚合成彩色折叠组）；**可选两段式时间衰减**（默认关闭，不擅自销毁后台网页造成重新加载；可按需配置 `egfx-browser-auto-suspend-minutes` 静默释放闲置后台 WebView 内存，自动豁免当前可见/分屏、常驻磁贴、放歌、`need=human` 与 24/7 保活页；或配置 `egfx-browser-auto-archive-hours` 把久未触碰的普通标签收入侧栏底部「早些时候」抽屉，也可随时按 `z` 手动休眠）；**三合一空间（Spaces = 标签集 + Cookie 账号库 + 代理/远端路由）**（`M S` / `M N` / `M E` 一键连同身份与网络出口原子切换，可选 `egfx-browser-auto-project-space` 跟随 `project.el` 自动切空间）；**层级书签文件夹树（Group ⇄ Folder 双向流转）**（`/` 多级目录树，`M G` 或侧栏「归档」一键把标签组存入层级书签夹并释放，书签页按 `G` 整夹还原为彩色标签组）；配合 **`s-k` 双栏瞬移总控（`egfx-browser-omni-switcher`）**，直接在居中悬浮卡片顶部输入框内打字检索已开标签、早些时候、层级书签夹与 `FTS5` 读过的网页正文（零底部 minibuffer 视线分裂，完整支持系统中文输入法、右侧实时缩略图预览与 `C-j` 直接并排对照打开）。
- **全量直按 + EGAF GPU 命令面板（`?` / `s` / `M` / `A` / `G` / `≡`）**：所有功能均可在浏览器 buffer 直接按键触发（高频单键 + 语义前缀 `y` 复制剪藏、`s` 标签分组、`M` 空间与远端、`A` 隐私/Profile/网络、`G` 导出/调试/脚本），绝不占用用户保留的 `C-c <字母>`；按 `?`（或在输入/透传态按 `C-c ;`、点击顶栏 `≡`）在半透明暗化遮罩与柔和阴影之上弹出居中 EGAF GPU **命令面板**，内置 6 枚页面实时开关、3 栏键帽网格、原位子工作区切换、多键前缀实时提示条与 `SPC` / `C-s` 全量 65+ 命令模糊搜索（TTY 或 `egfx-browser-chrome-engine 'text` 下自动回退 `transient`）；按 `C-z` 开启单键透传给 GitHub / Figma，`ESC` 秒退。
- **一页一 buffer、崩溃零丢页 WAL 会话与 Rust 分布式网页运行时内核（`egfx-browserd`）**：兼容 Emacs 原生 `C-x b`、分屏与切窗；支持 `T`、中键或 `Cmd` / `Ctrl+Click` 后台懒加载、关闭撤销栈（`u`）、复制（`c`）、固定（`x`）、休眠省内存（`z`）、150 ms 连续 SQLite WAL 检查点（`kill -9` 强杀后零丢标签并恢复精确滚动位置、跨重启前进后退历史与非敏感表单草稿，同时把测试配置用的副 Emacs 自动隔离到 `scratch-<pid>` 防止覆盖主会话）、会话秒切与零重载分叉（`M S` / `M f`）、远程浏览器服务（`M-x egfx-browser-remote-connect` / `M c` 本机 120 FPS 原生 WebView 完整渲染 + 加密 P2P UDP / 自愈 SSH 智能分流 + `< 30 ms` 本地优先秒级恢复 + `document-start` `HttpOnly` Cookie / `localStorage` / `sessionStorage` 零闪烁同步 + 离线缓存容错）、网页 24/7 云端保活开关（`M g` 单键切换后台常驻与本地 120 FPS 画面，`M P` 查看后台保活页）、`FTS5` 全正文时间旅行记忆库（`M /` 毫秒级中英文全文检索与离线快照，同时自动融合进 `o` 地址栏与 `H` 历史、`M =` 与上次访问做语义块级 Diff）、双周期自学习抗噪 24/7 网页盯盘（`M w` / `M W`）、一键网页快捷动作录制编译（`M a` 录制、`M A` 或 `egfx-browser-ctl syscall run` `< 50 ms` 极速执行），同时与 `egfx-mesh` 共用统一内核并提供受 `egfx-browser-remote-control` 门禁保护的双通道命令行 `bin/egfx-browser-ctl` 与 `need=human` 人机接力（`--wait-resolved` / `C-c C-c`）。
- **智能 Omnibar 与内置 SQLite 持久化**：`o` / `t` 唤起统一 `completing-read` 地址栏，聚合已开标签、书签、按 frecency 排序的历史与多引擎搜索前缀（`g`、`ddg`、`gh`、`w`、`mdn`、`b`）；直接复用 Emacs 29.1+ 内置 SQLite（WAL 模式 + 热路径 O(1) 内存缓存，重绘 0 查询），提供 `*Browser Bookmarks*`（`B`）、Netscape HTML 书签导入导出、`*Browser History*`（`H`）、单页历史直跳（`L`）与按域名记忆缩放和权限。
- **隐私隔离、多 Profile、桌面登录态复用与原生内容拦截**：纯内存无痕标签（`E`）、命名多 Profile 隔离（`A N` / `A O` / `A P`，独立 Cookie 与独立 `browser.sqlite`）、零依赖复用 Chrome / Arc / Edge / Brave / Chromium / Vivaldi / Firefox 已登录 Cookie 与书签（`A I` 一键同步当前站、`A B` 按范围导入、`A S` 白名单同步、`A F` 导入 `cookies.txt` / JSON / Playwright `storageState.json`、`A M` 导入书签）、三端原生广告与追踪拦截（单站放行 `A a`、导入 EasyList `A i`）、按范围与时间清理浏览数据（`A X`）、站点 Cookie 查看（`A c`）、User-Agent 切换（`A u`）与代理配置（`A p`）。
- **全键盘 Link Hints、Caret 光标选区、UserScripts、原生优先 Dark Reader、内置中英文字体插件与阅读模式**：`f` / `F` / `y f` / `y c`（去行号复制代码块）触发前缀自由 Link Hints，`C`（Vimium 下 `c`）进入键盘 Caret / Visual 选区模式（`v` / `C-SPC` 标记，`y s` / `y o` / `y m` 复制或剪藏），`i` / `M-i` 直达主输入框，`[[` / `]]` 智能翻页；原生 `document-start` / `document-end` 注入 UserScripts / UserStyles（`G u` / `G U`）；原生暗色优先 + 内置 MIT Dark Reader 动态暗色引擎（`d` / `G D`）；图标安全的一键中英文网页字体插件（`a` 单站开关、`G f` 预设或自定义字体，支持 `emacs-frame` 自动同步 Emacs 当前字体）；阅读模式（`R` 页内净读，`C-u R` 导出至 Emacs buffer）。
- **导出、DevTools 与 Emacs 深度生态融合**：打印（`G p`）、PDF 导出（`G P`）、可视与整页 PNG 截图（`G s`）、DevTools（`<f12>` / `G d`）、`*Browser Console*` REPL（`G c`）与源码查看（`G v`）；`browse-url` 按域名分流路由（`G b`）、`bookmark.el` 互通（`C-x r m` / `C-x r b`）、Org / Markdown 剪藏（`y o` / `y m` / `y l`）与 **Edit with Emacs**（`e`）。
- **完整下载、上传、认证与容错**：内置下载管线（防重名落盘、历史持久化、取消、`*Browser Downloads*` 管理 `D`，支持 `M D` / `R` 携带 `HttpOnly` Cookie 大文件直下远端服务器）、远端感知 `<input type="file">` 文件上传（`'auto` 模式支持直选远端服务器文件免 `scp`）、远端 `$BROWSER`（`bin/egfx-browser-open`）与静态文件直看（`M F`）、主题自适应错误与崩溃恢复页、HTTP Basic / Digest 认证（接入 `auth-source`）与非阻塞异步 JS 弹窗。

## 安装

### 方式一：egfx 归档源一键安装（推荐）

通过 Emacs 内置 `package.el` 自动安装 `egfx`、`egaf` 与 `egfx-browser`，配合预编译模块无需本机 C 编译器：

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-browser RET
;; M-x egfx-install-native RET
```

### 方式二：源码编译

```sh
git clone https://github.com/emacs-gfx/egfx.git
git clone https://github.com/emacs-gfx/egaf.git
git clone https://github.com/emacs-gfx/egfx-browser.git
make -C egfx/native
make -C egaf/native
make -C egfx-browser/native
```

或检出完整 monorepo（`git clone https://github.com/emacs-gfx/emacs-gfx.git`）后执行 `make native`。

```elisp
(add-to-list 'load-path "/path/to/egfx")
(add-to-list 'load-path "/path/to/egaf")
(add-to-list 'load-path "/path/to/egfx-browser")
(require 'egfx-browser)
```

## 快速开始与本地数据目录

```elisp
(require 'egfx-browser)
;; 直接打开或切回浏览器（内置离线起始页，无需先输链接；C-u 新开起始页标签）：
;; M-x egfx-browser RET
(egfx-browser)
;; 或直接打开指定链接：
(egfx-browser-open "https://emacs-gfx.github.io/zh-cn/")
;; 打开本地 PDF、HTML（如 Org 导出文件）、图片等：
;; M-x egfx-browser-open-file RET（或在浏览器内按 `G o`，也可直接给 `egfx-browser-open` 传本地路径）
```

运行 `M-x egfx-browser-doctor` 检查当前平台的原生引擎、SQLite 存储、能力清单与模块加载状态。

- Profile 与 SQLite 书签/历史：`~/.emacs.d/egfx-browser/profile/`（`egfx-browser-profile-directory`）
- 下载目录：`~/Downloads/`（`egfx-browser-download-directory`，默认通过 `egfx-browser-download-open-action` 调用系统应用打开或 Finder 定位）
- UserScripts 与 UserStyles 目录：`~/.emacs.d/egfx-browser/userscripts/`（`egfx-browser-userscripts-directory`）
- 预编译原生模块缓存：`~/.cache/emacs-gfx/native/`
- 自定义桌面浏览器目录（适配 Scoop / 便携版浏览器导入 Cookie 与书签）：
  ```elisp
  (setq egfx-browser-import-browser-directories
        '((firefox . "F:/App/Scoop/persist/firefox/profile")))
  ```
- 全局缩放、顶栏布局、Vimium 键位、自定义快捷键覆盖与重启会话恢复：
  ```elisp
  ;; 全局 EGAF 缩放（统一作用于 egfx-browser 壳层、Omni-Switcher、GPU 命令面板、egaf-ncm 等全部 EGAF 应用）：
  (setopt egaf-scale 'auto                          ; 'auto（随系统 DPI 与字体高度）、倍率（如 1.25）或 '(:fixed . 1.2)
          egfx-browser-ui-scale 'inherit               ; 'inherit（默认继承 egaf-scale）、'auto、倍率或 '(:fixed . N)
          egfx-browser-chrome-layout 'topbar           ; 'topbar、'classic、'sidebar 或 'minimal
          egfx-browser-show-mode-line t                ; 默认 t 保留 Emacs 底部 mode-line（<f11>/HTML5 全屏时自动隐藏；设 nil 可在 EGAF 窗口隐藏）
          egfx-browser-topbar-height 'auto             ; 'auto、行数整数（2）、em（2.2）、'(dp . 40) 或 '(px . 40)
          egfx-browser-sidebar-width 'auto             ; 'auto、列数整数（30）、比例（0.2）、'(dp . 260) 或 '(px . 260)
          egfx-browser-tab-max-width 'auto             ; 'auto（Chrome 式四档压缩）、nil/'fill 均分、列数整数（22）或 '(dp . 188)
          egfx-browser-chrome-theme 'auto              ; 'auto（跟随 Emacs 主题）、'chrome、'light 或 'dark
          egfx-browser-keymap-style 'vimium            ; 'default 或 'vimium（按 `?` 同步展示）
          egfx-browser-keybindings                     ; 在任一预设上叠加自定义按键（`?` 面板同步反映）
          '(("h"   . egfx-browser-back)
            ("l"   . egfx-browser-forward)
            ("DEL" . egfx-browser-back)
            ("<"   . egfx-browser-scroll-top)
            (">"   . egfx-browser-scroll-bottom)
            ("w"   . egfx-browser-copy-url))
          egfx-browser-restore-session-on-startup 'ask) ; 'ask（右上角气泡）、'auto 或 nil
  ```
- 通过 `egfx-browser-mode-hook` 按缓冲区自定义浏览器界面（例如隐藏浏览器 buffer 的 `mode-line`）：
  ```elisp
  (add-hook 'egfx-browser-mode-hook
            (lambda () (setq-local mode-line-format nil)))
  ```
- 导出 Cookie（含 `HttpOnly`）与 `localStorage` 给 AI 浏览器（Playwright `storageState.json`、Cookie JSON、Netscape `cookies.txt`，落盘权限 `0600`）：按 `A E`（`M-x egfx-browser-export-cookies`），或在 Elisp 中调用 `egfx-browser-export-cookies-async`。

## UserScripts 与 UserStyles（用户脚本与样式）

`egfx-browser` 内置原生 UserScript / UserStyle 注入引擎，定位与油猴（Tampermonkey）/ Stylus 类似，由底层 WebView 直接在 `document-start` 或 `document-end` 注入，无需浏览器扩展商店。

将 `*.user.js` 或 `*.user.css` 放到 `egfx-browser-userscripts-directory`（默认 `~/.emacs.d/egfx-browser/userscripts/`），执行 `M-x egfx-browser-userscripts-reload`（`G U`）即可热重载。支持的元信息头包括 `@name`、`@match`、`@include`、`@exclude` 与 `@run-at`（`document-start` / `document-end`）。纯 DOM 操作与 CSS 美化类油猴脚本可直接运行；依赖浏览器扩展特权 API（如 `GM_xmlhttpRequest`、`GM_getValue`）的脚本当前不模拟。

示例（保存为 `~/.emacs.d/egfx-browser/userscripts/clean-docs.user.js`）：

```javascript
// ==UserScript==
// @name         Hide Cookie Banner
// @match        https://*.example.com/*
// @run-at       document-end
// ==/UserScript==
document.querySelectorAll('.cookie-banner').forEach(el => el.remove());
```

也可在 Emacs 配置里直接调用 `egfx-browser-userscript-add` / `egfx-browser-userstyle-add` 注册内联脚本或样式，按 `G u`（`M-x egfx-browser-userscripts`）查看当前生效列表。

## 完整文档（人类与 Agent 通用）

- 面向普通用户的零门槛产品指南（它能做什么、三阶上手与日常新玩法）：[docs/user-guide.zh-CN.md](docs/user-guide.zh-CN.md)
- 自底向上五层系统架构与组合式可能性白皮书（技术向）：[docs/system-architecture.zh-CN.md](docs/system-architecture.zh-CN.md)
- 中文全功能按键与配置参考手册：[docs/manual.zh-CN.md](docs/manual.zh-CN.md)
- 英文完整使用手册：[docs/manual.md](docs/manual.md)
- 底层架构与平台细节：[docs/architecture.md](docs/architecture.md)

## 参与贡献

本仓库为只读投影，欢迎直接在本仓提交 Issue；Pull Request 请统一提交到主仓库 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**，规范见 [CONTRIBUTING.md](https://github.com/emacs-gfx/emacs-gfx/blob/main/CONTRIBUTING.md)。

## 许可

GPL-3.0-or-later，见 [LICENSE](LICENSE)。
