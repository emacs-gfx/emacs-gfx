---
title: egfx-browser 原生浏览器
description: 基于 egfx 纯原生容器的跨平台 Emacs 内嵌浏览器（WKWebView / WebKitGTK / Edge WebView2）。
---

**`egfx-browser`** 复用 `egfx` 的 GPU-less 纯原生子视图容器模式（`native-container` / `EGFX_GPU_NONE`），直接把操作系统内置多进程浏览器引擎挂进 Emacs 窗口：

- **macOS**：`WKWebView`（系统 `WebKit.framework`）
- **Linux**：`WebKitGTK`（运行时 `dlopen` 加载 `libwebkit2gtk-4.1.so.0`，零 `-dev` 头文件，原生适配 PGTK Wayland / X11 与 X11-GTK3）
- **Windows**：Microsoft Edge `WebView2`（纯 C COM + 运行时加载器或注册表自动发现）

不打包 CEF、不修改 Emacs 二进制、不分配 GPU 交换链，也不做离屏像素拷贝。

![GNU Emacs 内实机运行原生 WKWebView 浏览器与默认单行紧凑标签栏](/showcase/egfx-browser.webp)

## 核心能力

- **EGAF 120 FPS 三态流体外壳、标签分组、空间与双网页并排**：沿用 `C-x b`、分屏与 `q` 关闭，并在 GUI 下启用 EGAF 120 FPS 硬件加速外壳（`egfx-browser-chrome-layout` 正交切换 `'topbar` `40 px` 贴边微圆角顶栏 + 彩色分组头与悬停缩略图、`'classic` 双行标签 + 常驻页内地址栏、`'sidebar` `260 px` 全高零顶栏侧栏与 `0 px` 零抖动导航锁位，或 `'minimal` 极简），支持 `< 900 px` 窄分屏浮动抽屉、内置双网页并排分屏（`|` / `s-\`）、4 宫格常驻磁贴（`x`）、彩色标签分组（`s`）、热切换三合一空间（`M S`）与暗化背景遮罩下的双栏 Omni-Switcher（`V` / `s-k`）。
- **统一 Omnibar 与内置 SQLite**：`o` / `t` 唤起 `completing-read` 地址栏，聚合已打开标签、书签、按 frecency 排序的历史与多引擎前缀（`g`、`ddg`、`gh`、`w`、`mdn`、`b`），直接复用 Emacs 29.1+ 内置 SQLite（`browser.sqlite`，WAL 模式）。
- **桌面浏览器 Cookie 与书签一键导入**：无需重复登录常用网站。纯 Elisp GnuTLS 实现 Chromium 加密库解密（支持 Chrome、Arc、Edge、Brave、Vivaldi、Opera，`A i` / `A s`），同时支持 Firefox `cookies.sqlite`、Netscape `cookies.txt`、Playwright `storageState.json`（`A I`）与桌面浏览器书签导入（`A B` / `A F`）。
- **原生优先暗色（内置 MIT Dark Reader）与按需自定义网页字体**：自适应暗色引擎（`d`、`G D`、`G R`）先以九宫格亮度采样识别网站自带暗色主题并原样保留，仅对纯亮色站点启用内置 MIT Dark Reader 动态 CSS，切换零闪白，支持亮度/对比度/护眼暖色微调（`G B` / `G C` / `G S`）。网页字体变量（`egfx-browser-font-latin`、`egfx-browser-font-cjk`、`egfx-browser-font-mono-latin`、`egfx-browser-font-mono-cjk`）默认保持中性（`nil`），原样尊重站点与系统排版；按需用 `a`、`C-u a`、`G f`、`G r` 开启自定义中英文字体或 `emacs-frame` 预设，同时精确保护图标字体、Emoji、数学公式（KaTeX/MathJax）与等宽代码高亮块。
- **无感自动焦点与 EGAF GPU 命令面板（`?`）**：键盘焦点默认留在 Emacs，点进输入框自动切原生输入法，按 `C-z` 全键透传、`ESC` 秒退；按 `?`（或点击 `≡`）在半透明暗化遮罩之上弹出 EGAF GPU 命令面板，内置 6 枚页面实时开关、3 栏键帽网格、原位子工作区（`s`/`M`/`A`/`G`）与 `SPC` 全量命令模糊搜索（TTY 下自动回退 `transient`）。
- **隐私隔离、多 Profile 与原生广告拦截**：纯内存无痕标签（`? E`）、命名多 Profile 隔离（`? A`）、三端原生内容拦截（`WKContentRuleListStore` / `WebKitUserContentFilterStore` / `WebResourceRequested`，支持 EasyList/hosts 导入）、按域名记忆缩放与权限、自定义 User-Agent 与代理路由。
- **全键盘 Link Hints、UserScripts 与阅读模式**：无阻塞前缀自由 Link Hints（`f` / `F` / `y f`）、原生 `document-start`/`document-end` 脚本样式注入与一键阅读模式（`R` / `C-u R`）。
- **深度 Emacs 生态联动**：按正则分流 `browse-url`、原生 `bookmark.el`（`C-x r m` / `C-x r b`）、`org-mode` 链接捕获与一键 Org/Markdown 剪藏（`y o` / `y m`）、免插件 **Edit with Emacs**（`e` 拉入任意网页文本框编辑并 `C-c C-c` 回填）、PDF 导出、整页截图、原生 DevTools（`<f12>`）与 `*Browser Console*` JS REPL。

## 快速开始

推荐通过 [egfx 归档源](https://emacs-gfx.github.io/packages/)一键安装（配合预编译原生模块，无需本机 C 编译器）：

```elisp
(add-to-list 'package-archives '("egfx" . "https://emacs-gfx.github.io/packages/") t)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-browser RET
;; M-x egfx-install-all-native RET ;; 或按包运行 M-x egfx-install-native
(require 'egfx-browser)
(egfx-browser-open "https://emacs-gfx.github.io/zh-cn/")
```

或从源码目录构建：

```sh
make -C /path/to/emacs-gfx/packages/egfx native-build
make -C /path/to/emacs-gfx/apps/egfx-browser native
```

执行 `M-x egfx-browser-doctor` 检查当前平台原生引擎、SQLite 存储、活跃 Profile 与全部能力。

## 常用配置

日常布局收敛为 4 个核心正交变量（完整清单见包内 [manual.zh-CN.md](https://github.com/emacs-gfx/egfx-browser/blob/main/docs/manual.zh-CN.md)）：

```elisp
(setopt egaf-ui-scale 'auto                         ; 全局 EGAF 缩放：'auto（随 DPI/字号）| 倍率（如 1.25）| '(:fixed . N)
        egfx-browser-ui-scale 'inherit              ; 浏览器单独覆写：默认 'inherit 继承 egaf-ui-scale
        egfx-browser-chrome-layout 'topbar          ; 'topbar | 'classic | 'sidebar | 'minimal
        egfx-browser-topbar-height 'auto            ; 'auto | 行数整数（2）| em（2.2）| '(dp . 40) | '(px . 40)
        egfx-browser-sidebar-width 'auto            ; 'auto | 列数整数（30）| 比例（0.2）| '(dp . 260) | '(px . 260)
        egfx-browser-tab-max-width 'auto            ; 'auto（Chrome 式四档等比压缩）| nil/'fill 均分 | 列数整数（22）| '(dp . 188)
        egfx-browser-show-chrome t                  ; nil 隐藏壳层进入全屏沉浸浏览
        egfx-browser-narrow-drawer-threshold 'auto) ; 'auto | 列数整数（100）| 比例 | '(dp . 900) | '(px . 900)
```
