# egaf-ncm

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egaf/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `apps/egaf-ncm/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

**`egaf-ncm`** 是基于 [`egaf`](https://github.com/emacs-gfx/egaf) 与 [`egfx`](https://github.com/emacs-gfx/egfx) 声明式构建的网易云音乐 3.x 原生 GPU 桌面客户端（`M-x egaf-ncm`）、迷你播放侧栏（`M-x egaf-ncm-sidebar`）与视图解耦的无头可编程音乐引擎，面向原版 **GNU Emacs 29.1+**。

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-04-search-and-ret-play.webp" alt="在 egaf-ncm 歌单中用 C-s / swiper 搜索高亮目标歌曲并按 RET 播放" width="49%">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-05-vinyl-set-mark-copy-lyrics.webp" alt="在 60 FPS 旋转黑胶全屏 GPU 歌词页直接用 C-SPC 框选复制歌词到 Org 笔记" width="49%">
</p>

## 一、核心架构与功能体系

1. **自适应桌面界面与原生主题融合**：完整还原网易云 3.1 桌面端视觉结构，包含窄分屏自动折叠为 `60px` 图标栏的自适应导航轨、实时联想搜索框与 `76px` 常驻播放控制栏；默认采用 `'emacs` 原生主题自动贴合当前 Emacs 配色，同时内置 `netease-light`、`netease-dark` 双品牌主题、6 套精选中英排版字体与独立偏好设置页（`,`）。
2. **全曲库浏览、个人资产与 60 FPS 无损播放管线**：
   - 覆盖个性推荐、每日推荐、精选歌单、官方榜单、歌手主页、播客电台、私人漫游、我喜欢的音乐、自建/收藏歌单、听歌排行与本地无损 FLAC 下载；
   - 音频引擎通过非阻塞 `mpv.sock` IPC 独立驱动，结合 60 FPS 黑胶唱片动效、YRC 逐字与双语 LRC 同步歌词、评论与队列侧滑抽屉、均衡器预设、倍速播放与定时关闭。
3. **无头音乐服务与 Emacs 文本生态深度协同**：
   - **空间文本画布同构与原位队列编辑**：在 GPU 曲库与队列中直接使用 `C-s` / `swiper` / `avy` 检索跳转，`M-w` 复制携带 `'egaf-object` 曲目元数据的结构化条目并用 `C-y` 跨歌单/队列粘贴，按 `C-x C-q` 不隐藏画布直接用 `flush-lines`、`sort-lines`、`C-/` 批量重整播放队列（`C-c C-c` 生效）；
   - **无窗口后台运行**：无需开启 `*egaf-ncm*` 界面即可启用 `M-x egaf-ncm-mode-line-mode` 在状态栏展示实时同步歌词、随时按 `M-x egaf-ncm-dispatch` 唤出全局 `transient` 面板控制播放，后续打开 GPU 窗口无缝接管同一会话；
   - **原生歌词缓冲区、Org 时间戳链接与书签**：按 `L` 打开 `*NetEase Lyrics*` 原生 buffer（任意行按 `RET` 跳至对应秒数播放），支持插入 `[[netease:song:<id>@<sec>]]` Org 时间戳链接（`M-x egaf-ncm-org-insert-link`）与 `C-x r m` 原生书签。

## 二、安装方式

### 方式一：egfx 归档源一键安装（推荐）

音频播放需本机安装 `mpv`；Node.js 18+ 运行时自动探测，本机未安装时可在应用内点击「一键安装内置 Node」（或 `M-x egaf-nodejs-install`）零配置安装共享便携版：

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-ncm RET         ;; 自动安装 egfx / egaf / egaf-ncm
;; M-x egfx-install-all-native RET              ;; 一键下载预编译 egfx GPU 引擎
```

### 方式二：从源码运行

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
```

```elisp
(load "~/.cache/emacs-gfx/dev-autoloads.el")
;; M-x egaf-ncm
```

## 三、常用入口与交互键位

- `M-x egaf-ncm` / `M-x egaf-ncm-sidebar`：全窗桌面客户端 / 迷你播放侧栏
- `M-x egaf-ncm-quit`（窗口内 `Q`）：停止后台 `mpv` 音乐播放并退出客户端（按 `q` 仅隐藏窗口、音乐后台继续播放）
- `M-x egaf-ncm-dispatch`（窗口内 `?`）：全局 Magit 风格 `transient` 控制面板
- `M-x egaf-ncm-mode-line-mode`（窗口内 `M`）：`mode-line` 实时曲目与同步歌词开关
- `M-x egaf-ncm-lyrics-buffer`（窗口内 `L`）：原生 `*NetEase Lyrics*` 歌词 buffer（`RET` 按行跳播）
- 窗口内高频单键：`SPC` 播放暂停、`n`/`p` 切歌、`[`/`]` 快退快进、`-`/`=` 音量、`f` 红心收藏、`a` 切换音质、`e` 均衡器、`v` 倍速、`r` 循环随机、`z` 定时关闭、`d`/`K`/`m` 日推/红心歌单/私人漫游、`l` 全屏黑胶歌词、`c` 评论抽屉、`u` 播放队列、`O` 复制/插入 Org 链接、`/` 搜索、`t` 切换主题、`F` 切换字体、`,` 偏好设置、`1` 至 `8` 切换导航视图
