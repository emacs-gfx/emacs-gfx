---
title: egfx-browser 原生浏览器
description: 基于 egfx 纯原生容器的跨平台 Emacs 内嵌浏览器（WKWebView / WebKitGTK / Edge WebView2）。
---

**`egfx-browser`** 复用 `egfx` 的 GPU-less 纯原生子视图容器模式（`native-container` / `EGFX_GPU_NONE`），直接把操作系统内置多进程浏览器引擎挂进 Emacs 窗口：

- **macOS**：`WKWebView`（系统 `WebKit.framework`）
- **Linux**：`WebKitGTK`（运行时 `dlopen` 加载 `libwebkit2gtk-4.1.so.0`，零 `-dev` 头文件，原生适配 PGTK Wayland / X11 与 X11-GTK3）
- **Windows**：Microsoft Edge `WebView2`（纯 C COM + 运行时加载器或注册表自动发现）

不打包 CEF、不修改 Emacs 二进制、不分配 GPU 交换链，也不做离屏像素拷贝。

## 核心能力

- **一页一 buffer 与完整标签生命周期**：沿用 `C-x b`、分屏与 `q` 关闭；支持后台懒加载标签（`T`、中键、`Cmd`/`Ctrl+Click`）、关闭撤销栈（`u`）、复制（`c`）、固定（`x`）、休眠释内存（`z` 或空闲自动休眠）、`*Browser Tabs*` 总览（`v`）与按需懒挂载命名会话。
- **统一 Omnibar 与内置 SQLite**：`o` / `t` 唤起 `completing-read` 地址栏，聚合已打开标签、书签、按 frecency 排序的历史与多引擎前缀（`g`、`ddg`、`gh`、`w`、`mdn`、`b`），直接复用 Emacs 29.1+ 内置 SQLite（`browser.sqlite`，WAL 模式），支持 Netscape HTML 书签导入导出。
- **无感自动焦点与 `?` 浮动菜单**：键盘焦点默认留在 Emacs，点进输入框自动切原生输入法，按 `C-z` 全键透传、`ESC` 秒退；按 `?`（或点击顶栏 `≡`）弹出居中的浮动子 frame `transient` 菜单，网页与播放中的视频绝不收缩跳动。
- **隐私隔离、多 Profile 与原生广告拦截**：纯内存无痕标签（`? E`）、命名多 Profile 隔离（`? A`）、三端原生内容拦截（`WKContentRuleListStore` / `WebKitUserContentFilterStore` / `WebResourceRequested`，支持 EasyList/hosts 导入）、按域名记忆缩放与权限、自定义 User-Agent 与代理路由。
- **全键盘 Link Hints、UserScripts、自适应暗色与阅读模式**：无阻塞前缀自由 Link Hints（`f` / `F` / `y f`）、原生 `document-start`/`document-end` 脚本样式注入、不破坏固定顶栏的自适应暗色（`d`）与一键阅读模式（`R` / `C-u R`）。
- **深度 Emacs 生态联动**：按正则分流 `browse-url`、原生 `bookmark.el`（`C-x r m` / `C-x r b`）、`org-mode` 链接捕获与一键 Org/Markdown 剪藏（`y o` / `y m`）、免插件 **Edit with Emacs**（`e` 拉入任意网页文本框编辑并 `C-c C-c` 回填）、PDF 导出、整页截图、原生 DevTools（`<f12>`）与 `*Browser Console*` JS REPL。

## 快速开始

```sh
make -C /path/to/emacs-gfx/packages/egfx native-build
make -C /path/to/emacs-gfx/apps/egfx-browser native
```

```elisp
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx")
(add-to-list 'load-path "/path/to/emacs-gfx/apps/egfx-browser")
(require 'egfx-browser)
(egfx-browser-open "https://emacs-gfx.github.io/zh-cn/")
```

执行 `M-x egfx-browser-doctor` 可检查当前平台原生引擎、SQLite 存储、活跃 Profile 与全部能力。
