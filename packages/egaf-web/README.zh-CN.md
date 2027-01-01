# egaf-web — EGAF 独立 Web 应用运行时与无头自部署服务器

`egaf-web` 通过 `egaf` 的 `egaf-remote-*` 公开宿主扩展协议，在不改动一行应用源码、也不污染 `egaf` 纯 Emacs GUI 核心的前提下，将任意 `egaf-defapp` 应用投射为完整的高帧率 Web 应用与可独立部署的无头服务端。

## 核心能力

- **120 FPS 二进制画布总线与多层浮窗合成**：本地回环二进制 TCP 通道 + `"EGF1"` 增量协议 + HiDPI `<canvas>` 2D 合成器，模态框、`?` 命令面板、`/` 搜索框与角落浮窗全部在网页内原生渲染拖拽，配合 `SCROLL_META` 零延迟乐观滚轮。
- **多标签页与多终端视图隔离**：基于浏览器标签页 `sessionStorage` 会话 ID 隔离视图状态（多开标签页或电脑与手机同时访问互不串台，也可传 `--shared-session` 共享同一画面），并在 `F5` 刷新与网络闪断重连时秒级恢复热会话。
- **双层配置持久化**：
  - **服务端配置目录层（`--config-dir`，默认 `~/.config/egaf`）**：按需加载 `<config-dir>/init.el` 手写配置，并将网页设置页中修改的工作区 `defcustom` 变量自动防抖原子持久化到 `<config-dir>/custom.el`；显式指定 `--config-dir` 自托管部署时，应用自身状态目录也一并收敛进该目录。
  - **浏览器设备层（`localStorage`）**：将明暗主题、字体预设与界面缩放比例按设备保存在浏览器本地，电脑大屏、平板与手机各自独立记忆显示比例与亮暗模式。
- **浏览器音频流、系统通知与 URL 深链接路由**：内置虚拟 `mpv`（`scripts/egaf-web-mpv`）与 HTTP Range 音频流代理，支持浏览器 `<audio>` / WebAudio 人声增强与 `MediaSession` 系统媒体键；桥接浏览器 Web `Notification` 与后台标签页未读角标；自动将应用书签状态同步为 `#key=val` URL 深链接并接入浏览器前进/后退历史。
- **PWA 独立窗口、开源 WebFont 与移动端触控**：支持一键安装为独立桌面/手机 PWA 应用（收回浏览器快捷键），按需分发开源字体（严禁外发商用 PragmataPro），支持双指捏合缩放、长按右键菜单与手机软键盘 `visualViewport` 自动避让。

## 命令行启动

```sh
# 本机默认启动（端口 8765，配置与持久化位于 ~/.config/egaf）：
./scripts/egaf-serve

# 指定单应用或逗号分隔多个应用：
./scripts/egaf-serve --app egaf-market --port 8765
./scripts/egaf-serve --app egaf-market,egaf-monitor,egaf-podcast

# 局域网 / 服务器自托管：
./scripts/egaf-serve --host 0.0.0.0 --port 8765 --auth-token "change-me" --config-dir /srv/egaf
```
