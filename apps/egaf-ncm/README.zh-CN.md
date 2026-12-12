# egaf-ncm

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egaf/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `apps/egaf-ncm/` 目录。提交 Issue 或 PR 请前往 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

基于 [`egaf`](https://github.com/emacs-gfx/egaf) 与 [`egfx`](https://github.com/emacs-gfx/egfx) 打造的网易云音乐 3.x 原生 GPU 桌面客户端（`M-x egaf-ncm`）、迷你侧边栏（`M-x egaf-ncm-sidebar`）与无头可编程音乐引擎，面向原版 **GNU Emacs 29.1+**。

## 核心功能

- **网易云 3.1 完整桌面体验**：自适应左侧导航栏（窄分屏自动折叠为 `60px` 图标栏）、联想搜索、76px 黑胶播放条，默认 `'emacs` 主题自动融合当前 Emacs 配色，同时支持 `netease-light` 与 `netease-dark`。
- **完整曲库与个人音乐**：推荐页、每日推荐、精选与榜单、歌手详情、播客、私人漫游、我喜欢的音乐、个人歌单、听歌排行与本地无损 FLAC 下载。
- **60 FPS 黑胶播放与逐字歌词**：黑胶唱片动效、YRC 逐字与双语 LRC 同步歌词、评论与播放队列侧滑抽屉、均衡器预设、倍速播放、定时关闭，音频通过非阻塞 `mpv.sock` IPC 驱动。
- **深度 Emacs 生态融合**：
  - **空间文本画布同构与 `C-x C-q` 原位编辑**：直接在 GPU 曲库画面里用 `C-s` / `swiper` / `avy` 搜索跳转，`M-w` 复制文本与 `'egaf-object` 歌曲对象并直接 `C-y` 粘贴进队列或歌单，`C-x C-q` 不隐藏画布直接用 `flush-lines` / `sort-lines` / `C-/` 撤销编辑队列后 `C-c C-c` 提交。
  - **无头后台运行**：不开 `*egaf-ncm*` 窗口也能启用 `M-x egaf-ncm-mode-line-mode` 在状态栏看实时歌词、随时按 `M-x egaf-ncm-dispatch` 弹 `transient` 面板切歌，稍后打开 GPU 窗口无缝接管。
  - **原生歌词 buffer、Org 链接与书签**：按 `L` 打开 `*NetEase Lyrics*` 原生 buffer（任意行按 `RET` 跳到该句秒数播放）；支持 `[[netease:song:<id>@<sec>]]` Org 时间戳链接（`M-x egaf-ncm-org-insert-link`）与 `C-x r m` 原生书签。

## 安装方式

### 方式一：egfx 归档源一键安装（推荐）

运行时需本机 `PATH` 中有 `mpv` 与 `node`：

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

## 常用入口与快捷键

- `M-x egaf-ncm` / `M-x egaf-ncm-sidebar`：全窗桌面客户端 / 迷你侧边栏
- `M-x egaf-ncm-dispatch`（窗口内 `?`）：全局 `transient` 控制面板
- `M-x egaf-ncm-mode-line-mode`：`mode-line` 实时歌曲与同步歌词
- `M-x egaf-ncm-lyrics-buffer`（窗口内 `L`）：打开原生 `*NetEase Lyrics*` 歌词 buffer（`RET` 跳转播放）
- 窗口内高频单键：`SPC` 播放暂停、`n`/`p` 切歌、`[`/`]` 快退快进、`-`/`=` 音量、`f` 喜欢、`l` 全屏黑胶歌词、`c` 评论、`u` 播放队列、`/` 搜索、`t` 切主题、`1`–`8` 切视图
