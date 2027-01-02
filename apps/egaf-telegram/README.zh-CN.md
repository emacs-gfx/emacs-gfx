# egaf-telegram

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egaf/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `apps/egaf-telegram/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

**`egaf-telegram`** 是基于 [`egaf`](https://github.com/emacs-gfx/egaf) 与 [`egfx`](https://github.com/emacs-gfx/egfx) 构建、底层直连官方 **TDLib**（`libtdjson`）的亚毫秒级 60/120 FPS 声明式 GPU Telegram 桌面客户端（`M-x egaf-telegram`）、停靠侧边栏（`M-x egaf-telegram-sidebar`）与可编程 Elisp 通讯桥，支持原版 **GNU Emacs 29.1+** 在 macOS、Linux 与 Windows 上开箱运行。

## 1. 核心特性

1. **零闪屏首帧水合、细粒度信号隔离与精确高度虚拟化**：
   - **Frame-0 首帧瞬时恢复**：挂载前同步读取本地 `ui-cache.eld` 快照、主题调色板与中英排版栈，启动首帧直达上次会话现场，后台 `scripts/tdlib-worker.py` 异步完成 TDLib `authorizationStateReady` 增量同步。
   - **亚毫秒级组件隔离**：`folder-rail`、`chat-list`、`conv-header`、`voice-pill`、`timeline`（单条消息 O(1) VNode 记忆化与像素级精确高度虚拟化）、`composer`、`info-dock`、`overlays` 与 `media-viewer` 各自通过 `egaf-defcomponent` 独立订阅信号，输入框打字或 24 FPS 视频解码播放绝不触发相邻栏位与历史气泡重算。
2. **全视口影院级媒体画廊与 24 FPS 窗内 GPU 视频播放器**：
   - 点击任意照片、多图相册、视频、GIF 或圆形视频消息（或按 `V`）展开 100% 视口无边框画廊，内置环形实时下载进度与下载完成自动起播。
   - `scripts/video-frame-stream.py` 配合 `mpv` / `ffplay` 音频流实现 24 FPS GPU MJPEG 环形帧同步渲染，支持时间轴拖拽、播放/暂停（`SPC`）、倍速（`1x..2x`，`v`）、静音（`m`）、循环（`l`）、GPU 缩放平移（`+` / `-` / `0` / 滚轮 / 双击）、`90°` 旋转（`r`）、会话缩略图胶片条（`[` / `]`）、保存至 `~/Downloads`（`s`）、复制剪贴板（`c`）、外部 `mpv` 弹出（`x`）与全屏（`f`）。
3. **完整 Telegram Desktop 交互体验与 Emacs 深度融合**：
   - **独立会话库、代理测速与设备管理**：内置零依赖 ISO/IEC 18004 二维码扫码登录与手机号 / 两步验证云密码登录，数据库与 `0600` 配置文件隔离存放在 `~/.emacs.d/egaf-telegram/`（不与 `~/.telega` 争抢文件锁）；设置面板支持 `Direct / SOCKS5 / HTTP / MTProto` 代理编辑与 `Apply & Ping` 延迟实测、TDLib `optimizeStorage` 一键清理媒体缓存及 `Active Devices` 在线设备会话管理。
   - **全类型富媒体消息、语音录制与历史穿透**：支持 48 kHz Opus `.ogg` 实时语音录制（`C-c r`）与 5-bit TDLib 波形编码、系统多文件拖拽相册预览（原图文档 / 压缩媒体、防剧透遮罩、静默发送、`+1h` 定时发送）、剪贴板截图直粘（`C-c C-v`）、`@member` 与 `/command` 自动补全、`Emoji · Stickers · GIFs` 三合一面板与贴纸包安装预览、投票创建（`P`）、行内翻译（`T`）、语音转文字（`X`）、代码块卡片（一键复制或打开对应 major-mode Buffer）、36 表情回应、未加载历史上下文直达（回复引用跳转、`C-c d` 按日期跳转、`C-c P` 置顶列表、`u` 下一未读会话、`@` 未读提及悬浮钮）与会话文件夹 / 超级群话题（Forum Topics）。
   - **原生主题融合、精选中英排版与文本同构**：完整保留 Emacs 原生 `mode-line`，默认采用 `'emacs` OKLCH **原生**主题（按 `t` 切换 `原生` / `暗夜` / `浅色`），统一接入 EGAF 精选 6 套中英排版栈（`霞鹜文楷`、`思源黑体`、`思源宋体`、`更纱黑体`、`跟随 Emacs`、`系统原生`，按 `F` 切换，支持西文 × 中文自由组合、界面矢量缩放与全局默认外观保存），主窗口、停靠侧边栏与 `mode-line` 共享单一 TDLib 会话进程；提供 `M-x egaf-telegram-search`（`C-c j`）、`M-x egaf-telegram-send-region`、`M-x egaf-telegram-send-buffer`、`M-x egaf-telegram-send-file`、`M-x egaf-telegram-chat-buffer`（`E`）、`M-x egaf-telegram-export-chat`（`C-c e` 导出 Org / Markdown）、`[[tg:chat:<cid>/msg:<mid>]]` Org 深度链接（`O`）、`egaf-telegram-mode-line-mode` 未读徽标与 `egaf-dom` 空间文本同构（`C-s`、`M-w`、`C-x C-q`）。

## 2. 安装指南

运行需 **Python 3.8+**（仅用标准库 `ctypes`）与官方 **TDLib** 动态库（`libtdjson`）；语音与窗内 24 FPS 视频播放建议同时安装 **`mpv`** 与 **`ffmpeg`**：
- **macOS**：`brew install tdlib mpv ffmpeg`
- **Linux**：通过发行版安装 `libtdjson`（或编译安装至 `~/td/tdlib`）、`mpv` 与 `ffmpeg`
- **Windows**：安装 `tdjson.dll`（MSYS2 UCRT64 / Scoop / `~/td/tdlib/bin`）、`python3`、`mpv` 与 `ffmpeg`

### 方式一：egfx 归档源一键安装（推荐）

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-telegram RET    ;; 自动安装 egfx / egaf / egaf-telegram
;; M-x egfx-install-all-native RET              ;; 一键下载预编译 egfx GPU 引擎
```

### 方式二：从源码加载

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
```

```elisp
(load "~/.cache/emacs-gfx/dev-autoloads.el")
;; M-x egaf-telegram
```

## 3. 常用命令与快捷键

```elisp
;; M-x egaf-telegram                 ;; 打开完整 GPU Telegram 桌面客户端
;; M-x egaf-telegram-sidebar         ;; 开关右侧停靠 Telegram 侧边栏
;; M-x egaf-telegram-dispatch        ;; 呼出居中 GPU 命令与快捷键面板 (?)
;; M-x egaf-telegram-search          ;; 居中 GPU 会话全局跳转 Omnibox (C-c j)
;; M-x egaf-telegram-send-region     ;; 将当前选中文本按代码块发送到指定 Telegram 会话
;; M-x egaf-telegram-send-buffer     ;; 将当前 Buffer 文本或关联文件发送到 Telegram
;; M-x egaf-telegram-send-file       ;; 发送本地文件（或 Dired 光标处文件）到 Telegram
;; M-x egaf-telegram-chat-buffer     ;; 将当前会话投影为原生 Emacs 文本 Buffer (E)
;; M-x egaf-telegram-export-chat     ;; 将当前会话或勾选消息导出为 Org / Markdown (C-c e)
;; M-x egaf-telegram-org-insert-link ;; 复制或插入 Org [[tg:chat:<cid>/msg:<mid>]] 链接 (O)
;; M-x egaf-telegram-mode-line-mode  ;; 在 mode-line 显示可点击实时未读数徽标
;; M-x egaf-telegram-quit            ;; 停止后台 TDLib 与媒体进程并关闭客户端 Buffer (Q)
```
