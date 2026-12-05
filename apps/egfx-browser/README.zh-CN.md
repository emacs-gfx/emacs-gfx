# egfx-browser

面向 GNU Emacs 29.1+ 的跨平台原生 GUI 浏览器。

`egfx-browser` 复用 `egfx` 的纯原生容器托管模式（`native-container` / `EGFX_GPU_NONE`），直接将操作系统内置的多进程浏览器引擎挂载进 Emacs 窗口，不打包 CEF、不修改 Emacs 二进制，也不做离屏像素拷贝：

- **macOS**：`WKWebView`（系统 `WebKit.framework`）
- **Linux**：`WebKitGTK`（运行时 `dlopen` 加载 `libwebkit2gtk-4.1.so.0`，无需 `-dev` 头文件，原生适配 PGTK Wayland / X11 与 X11-GTK3）
- **Windows**：Edge `WebView2`（纯 C COM + 运行时加载器或注册表自动发现，无需 SDK 头文件）

## 核心特性

- **一页一 buffer 与完整标签页生命周期**：沿用 Emacs 原生 `C-x b`、分屏、切窗与 `q` 关闭；支持 `T`、中键或 `Cmd` / `Ctrl+Click` 后台懒加载新标签、关闭标签撤销栈（`u`）、复制（`c`）、固定（`x`）、挂起释放 WebView 内存（`z` 或可选空闲自动挂起）、`*Browser Tabs*` 总览（`v`）与按需懒挂载的命名会话保存 / 恢复。
- **智能 Omnibar 与多引擎搜索**：`o` / `t` 唤起统一的 `completing-read` 地址栏（兼容默认补全、Vertico、Orderless、Ivy 与 Helm），聚合已打开标签（`[OPEN]`）、书签（`[★]`）、按 frecency 排序的历史记录（`[HIST]`）与多引擎前缀（`g`、`ddg`、`gh`、`w`、`mdn`、`b`）。
- **内置 SQLite 持久化数据层**：直接复用 Emacs 29.1+ 内置 SQLite（`browser.sqlite`，WAL 模式，无 SQLite 时自动降级内存存储），零额外依赖提供 `*Browser Bookmarks*`（`B`）、标准 Netscape HTML 书签导入导出（`I` / `E`，互通 Chrome / Firefox / Safari）、`*Browser History*`（`H`）、单页历史直跳（`L`）与按域名记忆的缩放和站点权限。
- **无感自动焦点、极简核心键与 `?` 浮动总控面板**：顶层只保留高频直觉键（`o`、`t`、`l`/`r`、`j`/`k`、`f`/`F`、`/`、`b`、`d`、`R`、`e`、`y *`、`C-u g`/`s-R` 强刷与 macOS `Cmd+*`），绝不占用用户保留的 `C-c <字母>`；按 `?`（或在透传 / 输入态按 `C-c ;`、点击顶栏 `≡`）随时弹出基于 Emacs 内置 `transient` 的分组面板（默认以居中浮动 `child-frame` 展示，不挤压网页与播放中的视频，可通过 `egfx-browser-menu-display` 切回底部 `side-window`），实时展示当前页面状态并一键执行全部 35+ 命令；需要把单键原样交给 GitHub / Figma 等网页时按 `C-z` 透传，`ESC` 秒退。
- **可点击极简顶栏与实时反馈**：单行紧凑 `header-line` 完整保留 `mode-line`，平时不显示冗余模式徽章（仅在输入或透传时显示 `INPUT` / `PASS`），点击即可呼出总控菜单（`≡`）、前进后退、刷新 / 停止、取消固定、收藏星标（`★` / `☆`）、查看页信息、静音、编辑 URL、重置缩放、跳下一查找结果（`3/17`）或打开下载管理，并实时显示悬浮链接预览。
- **隐私隔离、多 Profile 与原生内容拦截**：支持纯内存无痕标签（`? E`，不落盘历史、Cookie、缩放与会话）、命名多 Profile 隔离（`? A` 独立 Cookie 存储与独立 `browser.sqlite`）、三端原生广告与追踪拦截（macOS `WKContentRuleListStore`、Linux `WebKitUserContentFilterStore`、Windows `WebResourceRequested`，支持 EasyList / hosts 规则导入与单站开关 `? a`）、按类型与时间窗清理浏览数据（`? X`）、站点 Cookie 查看、User-Agent 预设切换（`? U`）与 HTTP / SOCKS5 代理配置。
- **全键盘 Link Hints、UserScripts、自适应暗色与阅读模式**：按 `f` / `F` / `y f` 触发无阻塞前缀自由 Link Hints（覆盖开放 Shadow DOM，滚动实时跟随元素重算坐标，误按非标签键自动安全取消），`M-i` 直达主输入框，支持智能翻页（`[[` / `]]`）；三端原生 `document-start` / `document-end` 注入 UserScripts / UserStyles（支持 Elisp 配置与 `*.user.js` / `*.user.css` 自动扫描）；自适应暗色模式（`d`）不破坏 `position: fixed` 顶栏与浮标，跟随 Emacs 主题明暗并记忆单站偏好；一键阅读模式（`R` 页内净读覆盖层，`C-u R` 导出至 Emacs buffer 阅读）。
- **打印、PDF 导出、截图与开发者工具**：原生打印（`? p`）、PDF 导出（`? P`）、可视区与整页 PNG 截图（`? s`）、原生 DevTools / Safari Web Inspector 入口（`<f12>`）、跨平台实时 `*Browser Console*` 日志流与 JS REPL（`? C`）与 `html-mode` 源码查看（`? G`）。
- **Emacs 深度生态融合**：支持 `browse-url` 按正则分流路由（`egfx-browser-browse-url` / `egfx-browser-browse-url-install`，可按站点切入前景、后台、无痕、指定 Profile 或外部浏览器）、`bookmark.el` 互通（`C-x r m` / `C-x r b` 跨源码文件与网页直跳）、`org-mode` 链接捕获（`C-c C-l` / `y l` 及原生 `org-store-link`）与一键 Org（`C-c C-o` / `y o`）/ Markdown（`y m`）正文剪藏，还有免插件 **Edit with Emacs**（`e` / `C-c C-e` 拉入任意网页 `<textarea>` / 输入框 / 富文本区在 Emacs 里编辑，`C-c C-c` 回填并触发 React/Vue 兼容事件）。
- **完整下载、上传、认证与容错**：内置下载管线（防重名落盘、历史持久化、取消与 `*Browser Downloads*` 管理 `D`）、原生或 minibuffer 文件上传、主题自适应错误与崩溃恢复页、HTTP Basic / Digest 认证（接入 `auth-source`）与非阻塞异步 JS 弹窗。

## 安装

### 从源码检出安装

```sh
git clone https://github.com/emacs-gfx/egfx.git
git clone https://github.com/emacs-gfx/egfx-browser.git
```

或直接检出完整 monorepo：

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
```

```elisp
(add-to-list 'load-path "/path/to/egfx")
(add-to-list 'load-path "/path/to/egfx-browser")
(require 'egfx-browser)
```

## 构建与使用

```sh
make -C /path/to/egfx/native
make -C /path/to/egfx-browser/native
```

```elisp
(require 'egfx-browser)
(egfx-browser-open "https://example.com")
```

运行 `M-x egfx-browser-doctor` 可查看当前平台的原生引擎、能力清单与模块加载状态。详细快捷键与配置见 [docs/manual.md](docs/manual.md)，架构说明见 [docs/architecture.md](docs/architecture.md)。
