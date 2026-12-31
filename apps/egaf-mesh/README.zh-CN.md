# egaf-mesh

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egfx-mesh/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `apps/egaf-mesh/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

**`egaf-mesh`** 是基于 [`egaf`](https://github.com/emacs-gfx/egaf) 与 [`egfx-mesh`](https://github.com/emacs-gfx/egfx-mesh) 声明式构建的 120 FPS 多机持久工作区控制面，为原版 **GNU Emacs 29.1+** 提供可翻转停靠侧边栏（`M-x egaf-mesh-sidebar`）与全窗工作台（`M-x egaf-mesh`）。

它将本机与所有已连接远程服务器上的持久终端、远程文件系统与监听 Web 服务收拢进按主机严格隔离的统一视觉入口，与主编辑区内的终端、原生 `Dired` 与内置浏览器形成 1:1 双向同步闭环。

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-mesh.webp" alt="GNU Emacs 内运行的 egaf-mesh 侧边栏、120 FPS GPU 终端、原生 Dired 与 ace-window 跳窗透出" width="100%">
</p>

## 一、核心设计与交互体系

- **原生主题自适应与全宽窄响应式布局**：默认采用 `'emacs` 原生主题实时跟随当前 Emacs 配色，内置 6 套精选中英排版字体与偏好设置面板（`,`）；支持左/右窗口边缘停靠（按 `L`、点 `⇄` 或执行 `M-x egaf-mesh-sidebar-flip` 实时翻转），窄至 `240px` 仍保持零横向滚动的多机平铺排版。
- **内嵌免配置节点接入（`+`）**：点顶部 `+` 打开内嵌添加主机抽屉，输入任意 `user@host` 或从 `~/.ssh/config` 候选接入，后台自动探测远端架构、自举 `egfx-meshd` 并建立加密局域网 P2P 或 SSH 通道。
- **三大标准主机动作（`Term` / `Dired` / `Web`）**：针对当前选中节点一键开启 120 FPS 原生 GPU 持久终端（支持系统原生中文输入法与重开 Emacs 现场恢复）、打开零阻塞 `/mesh:<host>:<path>` 原生 `Dired`，或在并排窗口打开内置 [`egfx-browser`](https://github.com/emacs-gfx/egfx-browser)。
- **三组按主机 1:1 隔离的实时资源列表（`Terminals` / `Pages` / `Services`）**：切换主机时同步切换该节点的活跃持久终端（实时显示前景进程或 CLI Agent）、已开网页标签与监听中的 HTTP 服务端口（点击自动映射至本地 `127.0.0.1` 并同屏预览）。

## 二、安装方式（免装 Rust 工具链）

### 方式一：egfx 归档源一键安装（推荐）

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-mesh RET        ;; 自动装齐 egfx / egaf / egfx-mesh / egaf-mesh
;; M-x egfx-install-all-native RET              ;; 一键下载预编译 egfx 与 egfx-meshd
```

### 方式二：从 Monorepo 源码运行

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
```

```elisp
(load "~/.cache/emacs-gfx/dev-autoloads.el")
;; M-x egaf-mesh-sidebar
```

## 三、常用命令与快捷键

| 入口 / 键位 | 作用 |
| --- | --- |
| `M-x egaf-mesh-sidebar` | 开关常驻多机工作区侧边栏 |
| `M-x egaf-mesh` | 打开全窗多机工作台 |
| `M-x egaf-mesh-dispatch`（窗口内 `?`） | 打开居中 GPU 快捷键与控制面板 |
| `M-x egaf-mesh-sidebar-flip`（`L` 或点击 `⇄`） | 在左/右窗口边缘之间实时无损翻转侧边栏 |
| `TAB` / `f` / `c`（点击 `+`） | 切换当前主机 / 展开主机列表 / 内嵌添加远程主机抽屉 |
| `m` / `d` / `S` | 开启 120 FPS GPU 终端 / 打开节点 `Dired` / 停靠侧栏或展开全窗 |
| `t` / `F` / `,` / `g` / `SPC` | 切换主题 / 切换字体 / 偏好设置 / 刷新遥测 / 暂停轮询 |

## 参考文档

- 中文手册：[https://emacs-gfx.github.io/zh-cn/egfx-mesh/](https://emacs-gfx.github.io/zh-cn/egfx-mesh/)
