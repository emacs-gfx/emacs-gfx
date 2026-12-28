# egaf-xyz

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egaf/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `apps/egaf-xyz/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

**`egaf-xyz`** 是基于 [`egaf`](https://github.com/emacs-gfx/egaf) 与 [`egfx`](https://github.com/emacs-gfx/egfx) 构建的原生 GPU **小宇宙 FM** 桌面播客客户端（`M-x egaf-xyz`）、侧边迷你播放器（`M-x egaf-xyz-sidebar`）与无头 Elisp 播客引擎，支持原版 **GNU Emacs 29.1+** 在 macOS、Linux 与 Windows 上开箱运行。

## 1. 核心特性

1. **原汁原味三栏小宇宙架构（`发现` · `订阅` · `个人`）**：
   - **`发现`**：完整 19 个分类频道切换（`近期热门` · `为你推荐` · `全部节目`）、**今日编辑精选**与 **TA 们的喜欢**引语卡片、**小宇宙榜单**（`最热榜` · `锋芒榜` · `新星榜`）、**播客寻宝**星球卡片矩阵与右上角倾斜星球一键换一批推荐。
   - **`订阅`**：紧凑单行可折叠**我的订阅**封面架（默认对齐小宇宙官方 `最近更新` 排序，支持一键切换 `订阅时间` / `星标置顶`）、星标常听开关、状态筛选胶囊（`全部更新` · `星标常听` · `未听完`）与带单集摘要和续播进度的更新时间流。
   - **`个人`**：标志性**小宇宙收听时长 × 星球自转周期**里程卡片与常听播客分布条形图（`累计` · `近 30 天` · `近 7 天`）、完整**我的贴纸特藏**徽章墙，还有分页加载的 `收听历史` · `我的收藏` · `离线下载`。
2. **沉浸式单集播放页与 52px 高能鼓掌波形条**：
   - 悬浮圆角胶囊播放栏（360° 天青环形进度播放键，零横线残留），按 `e` 或点击平滑展开为封面氛围色全屏播放页。
   - 交互式 **52px 高能时间点波形柱状图**，直接展示高光峰值、当前播放时间与负剩余时长（`-44:26`），支持点击/拖拽秒级跳播与 `0.8x..2.0x` 倍速切换。
   - 同屏联动**节目简介**（自动提取可点击 `[MM:SS]` 章节时间点）· **时间轴文稿**（官方逐字稿 + 可选 `egaf-xyz-transcribe-command` 本地/远端 Whisper 转写兜底）· **听友评论**（支持 `+ 标记时点` 插入当前秒数）。
3. **跨平台中英文字体预设、零验证码扫码登录与 Emacs 笔记联动**：
   - 内置 6 套精选 CJK × Latin 字体组合（`霞鹜文楷`、`人文宋体`、`现代几何`、`书卷雅楷`、`极客更纱`、`系统原生`），自动适配 macOS CoreText、Linux Fontconfig 与 Windows DirectWrite 回退链；默认跟随 `'emacs` OKLCH 宿主主题，可随时切换 `xyz-light` / `xyz-dark`。
   - 默认采用官方网页手机扫码登录（零短信滑块验证码，零后台容器探测弹窗；macOS 另支持按需一键导入本机小宇宙 App 登录态，未登录也可直接粘贴单集链接收听）；支持云端待播列表与秒级播放进度双向同步、`*Xiaoyuzhou Shownotes*`（`N`）与 `*Xiaoyuzhou Transcript*`（`L`）原生 Buffer 回车跳秒、`[[xyz:episode:<eid>@<sec>]]` Org 时间戳笔记链接（`O`），还有 `C-x C-q` 原位编辑待播队列。

## 2. 安装指南

后台音频流与倍速播放需安装 **`mpv`**；**Node.js 18+** 运行时自动探测，本机未安装时可在应用内点击「一键安装内置 Node」（或 `M-x egaf-nodejs-install`）自动安装共享便携版：
- **macOS**：`brew install mpv`（`node` 可选）
- **Linux**：`sudo apt install mpv`（或对应发行版包管理器）
- **Windows**：`winget install mpv`（或 `scoop install mpv`）

### 方式一：通过 egfx 归档源安装（推荐）

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-xyz RET         ;; 自动安装 egfx, egaf, egaf-xyz
;; M-x egfx-install-all-native RET              ;; 下载经 SHA-256 校验的 egfx GPU 原生引擎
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
;; M-x egaf-xyz
```

## 3. 常用命令与快捷键

```elisp
;; M-x egaf-xyz                ;; 打开小宇宙 FM 完整 GPU 客户端
;; M-x egaf-xyz-sidebar        ;; 开关右侧 36 列迷你播放器边栏
;; M-x egaf-xyz-dispatch       ;; 从任意 Buffer 呼出 GPU 控制面板
;; M-x egaf-xyz-set-font       ;; 切换内置中英文字体组合
;; M-x egaf-xyz-mode-line-mode ;; 在 mode-line 实时显示可点击播客进度与文稿
;; M-x egaf-xyz-play-url       ;; 粘贴任意小宇宙单集链接直接起播
;; M-x egaf-xyz-quit           ;; 同步收听进度、关闭后台 mpv 并退出客户端
```
