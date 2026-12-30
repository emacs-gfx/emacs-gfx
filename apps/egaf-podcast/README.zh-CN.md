# egaf-podcast

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egaf/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `apps/egaf-podcast/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

**`egaf-podcast`** 是基于 [`egaf`](https://github.com/emacs-gfx/egaf) 与 [`egfx`](https://github.com/emacs-gfx/egfx) 构建的免登录开放协议原生 GPU 桌面播客客户端（`M-x egaf-podcast`）、侧边迷你播放器（`M-x egaf-podcast-sidebar`）与无头 Elisp 播客引擎，支持原版 **GNU Emacs 29.1+** 在 macOS、Linux 与 Windows 上开箱运行。

## 1. 核心特性

1. **纯开放协议与 Podcasting 2.0 架构，零账号绑定与零封号风险（`发现` · `订阅` · `我的`）**：
   - **`发现`（固定零抖动四频道栏）**：顶部固定 `精选` · `榜单` · `分类` · `播客库` 四大平行频道，支持一键切换 **`中文` / `Global`** 双语公开播客目录，包含**继续收听**在听恢复卡片、今日精选单集、科技前沿专题、热门播客榜与独立分类频道；全程不登录任何平台账号，不调用私有移动端接口。
   - **直连标准 RSS / Podcasting 2.0 / 公开链接与 OPML 2.0**：原生解析标准 RSS / Atom XML 源、Podcasting 2.0 `<podcast:transcript>`（SRT / WebVTT / JSON 字幕）与 Podlove `<psc:chapters>` 章节；支持直接粘贴 Apple Podcasts 链接与小宇宙公开单集或节目链接免登录解析播放，支持一键导入与导出标准 **OPML 2.0** 订阅备份。
   - **`订阅`与节目专属偏好**：可折叠**我的订阅**封面架内置名称筛选框、`最近更新 / 订阅时间 / 星标置顶` 排序、`全部更新 / 星标常听 / 未听完` 筛选与**全部已听**批量归档；节目详情页支持节目内单集全文检索、`只看未听`、同类播客推荐，并可按节目独立配置专属倍速、跳过片头与跳过片尾秒数（`节目偏好`）。
   - **`我的`四栏媒体库与双端 SQLite WAL 持久化**：订阅源、RSS 单集、Shownotes、章节、逐字稿、目录缓存与**收听统计**（`累计` · `近 30 天` · `近 7 天` 常听播客时长排行）统一存储在本地 `podcast.sqlite`（Emacs 内置 C `sqlite` 与 Node `node:sqlite` 共享 WAL 库，毫秒级冷启动直读），配合 `收听历史` · `我的收藏` · 跨单集 `书签笔记`（`★ MM:SS` 一键跳播与复制 Org 引用）· `离线下载`（实时进度条、取消下载、空间统计与缓存清理）。
2. **原生融合单集播放页、无框对称声波进度条与 `mpv` 人声增强面板**：
   - 悬浮圆角胶囊播放栏配备 360° 环形进度播放键（`egaf-ui-progress-ring`），按 `e` 或点击展开为贴合当前主题的单集播放页（宽屏双栏工作台 / 窄分屏紧凑通栏阅读模式自适应）。
   - **无框对称矢量声波进度条**支持鼠标悬停时间点预览（`→ MM:SS`）、点击或拖拽秒级跳播、`m` 键添加本地时间点书签。
   - 独立**音量与播客音频增强面板**（`A`）：支持 `0..100%` 音量滑块、一键静音（`M`）、`0.8x..2.5x` 7 档倍速与 `mpv` 原生**静音跳过**（`S`）、**人声增强**（`B`）开关。
   - 同屏联动富文本**节目简介**（正文内 `[MM:SS]` 时间戳点击直达、`https://` 链接点击打开、`{` / `}` 跳章）与可检索自动跟随**逐字稿**（支持检索过滤、自动跟随滚动、过滤音乐过场与单段一键摘录）。
3. **精选双层外观排版（`[Aa 外观]` + `,` 偏好设置）与 Emacs 深度联动**：
   - 默认采用 `'emacs` OKLCH **原生**主题（按 `t` 或点顶栏 `[Aa 外观]` 实时切换 `原生` / `浅色` / `深空`），内置 6 档经字面率光学配平的精选中英文排版预设（`霞鹜文楷`、`思源黑体`、`思源宋体`、`更纱黑体`、`跟随 Emacs`、`系统原生`，按 `F` 切换），并提供统一**偏好设置**页（`,` / 顶栏 `[⚙]` / `M-x egaf-podcast-settings`），支持西文与中文字体独立自由组合、界面矢量缩放、默认语速与声学滤镜、OPML 迁移及 Org 摘录配置。
   - 支持带分类标签的居中 GPU Omnibox 全局检索跳播（`J`）、居中 GPU 控制面板（`?` / `M-x egaf-podcast-dispatch`）、`*Podcast Shownotes*`（`N`）、`*Podcast Transcript*`（`L`）与 `*Podcast Notes*`（`X` 导出整集 Org 笔记）Buffer、`[[podcast:episode:<eid>@<sec>]]` Org 链接（`O`）、一键摘录 ±20 秒文稿至 Org 笔记（`C`），支持 `C-x C-q` 原位编辑待播队列、订阅列表与收藏单集。

## 2. 安装指南

后台音频流、倍速与音频滤镜需安装 **`mpv`**；**Node.js 18+** 运行时自动探测，本机未安装时可运行 `M-x egaf-nodejs-install` 一键安装共享便携版：
- **macOS**：`brew install mpv`
- **Linux**：`sudo apt install mpv`（或对应发行版包管理器）
- **Windows**：`winget install mpv`（或 `scoop install mpv`）

### 方式一：egfx 归档源一键安装（推荐）

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-podcast RET     ;; 自动安装 egfx / egaf / egaf-podcast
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
;; M-x egaf-podcast
```

## 3. 常用命令与快捷键

```elisp
;; M-x egaf-podcast                ;; 打开开放播客完整 GPU 客户端
;; M-x egaf-podcast-sidebar        ;; 开关右侧 36 列迷你播放器边栏
;; M-x egaf-podcast-dispatch       ;; 从任意 Buffer 呼出居中 GPU 控制面板 (?)
;; M-x egaf-podcast-quick-jump     ;; 检索跳转章节、书签、队列与已订阅播客 (J)
;; M-x egaf-podcast-add-feed       ;; 管理 RSS 订阅源、公开分享链接与 OPML (a)
;; M-x egaf-podcast-import-opml    ;; 导入标准 OPML 2.0 订阅文件
;; M-x egaf-podcast-export-opml    ;; 导出标准 OPML 2.0 订阅备份
;; M-x egaf-podcast-capture-clip   ;; 一键摘录当前秒数与 ±20s 文稿至 Org 笔记 (C)
;; M-x egaf-podcast-export-notes   ;; 导出整集章节、书签、简介与文稿至 Org (X)
;; M-x egaf-podcast-mode-line-mode ;; 在 mode-line 显示可点击播放进度
;; M-x egaf-podcast-settings       ;; 打开图形偏好设置（外观排版、中英混搭、声学滤镜与存储）(,)
;; M-x egaf-podcast-quit           ;; 保存收听进度、关闭后台 mpv 并退出客户端 (Q)
```
