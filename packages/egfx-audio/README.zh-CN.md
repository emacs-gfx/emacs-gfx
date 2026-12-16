# egfx-audio

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/">中文手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓库</a>
</p>

> **只读投影仓库。** 本仓库镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `packages/egfx-audio/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

面向 GNU Emacs 29.1+ 的零外部依赖三端原生低延迟 PCM 音频流与 32 声道立体声 BGM/SFX 混音器。

## 架构

直接调用三端系统原生音频 API，零第三方音频库依赖：

- **macOS**：AudioToolbox（`AudioQueue`）
- **Windows**：WinMM（`waveOut`）
- **Linux**：PulseAudio Simple（运行时 `dlopen` 加载 `libpulse-simple.so.0`）

同一套 C 音频核心（`native/include/egfx_audio.h`、`native/src/egfx_audio.c`）提供两种工作模式：

1. **流式 PCM 输出（`egfx_audio_stream_t`）**：无锁 SPSC 立体声 `int16` 环形缓冲，供复古主机宿主（`egfx-retro`）与原生 C 游戏引擎（`egfx-doom`）实时推流。
2. **32 声道立体声混音器（`egfx_audio_mixer_t`）**：实时 BGM 与多路 SFX 混音，内置 PCM WAV 解码、线性重采样、程序波形合成（`sine`、`square`、`triangle`、`saw`、`noise`）、立体声声像、变速变调与全局静音钩子（`egfx-audio-mute-hook`）。

## 安装

### 方式一：egfx 归档源一键安装（推荐）

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-audio RET
;; M-x egfx-install-native RET
```

### 方式二：源码编译

```sh
git clone https://github.com/emacs-gfx/egfx-audio.git
make -C egfx-audio native
make -C egfx-audio check
```

编译依赖：C11 编译器（`clang`、`gcc` 或 MinGW-w64）与 Emacs 29.1+ 头文件。Linux 运行时 `dlopen` 加载 `libpulse-simple.so.0`，无需安装 PulseAudio `-dev` 开发包。

```elisp
(add-to-list 'load-path "/path/to/egfx-audio")
(require 'egfx-audio)
```

## 快速使用与自检

在 Emacs 中运行 `M-x egfx-audio-doctor` 检查动态模块与原生音频输出状态。

```elisp
(require 'egfx-audio)
(egfx-audio-start)
(egfx-audio-play-tone :wave 'triangle :freq 523.25 :duration 0.18 :volume 0.5)
(let ((bgm (egfx-audio-load-wav "~/music/theme.wav")))
  (egfx-audio-play-bgm bgm :volume 0.6 :loop t))
(egfx-audio-set-mute t t) ;; 全局静音全部音频流
```

## 参与贡献

本仓库为只读投影，欢迎直接在本仓提交 Issue；Pull Request 请统一提交到主仓库 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**，规范见 [CONTRIBUTING.md](https://github.com/emacs-gfx/emacs-gfx/blob/main/CONTRIBUTING.md)。

## 许可

GPL-3.0-or-later，见 [LICENSE](LICENSE)。
