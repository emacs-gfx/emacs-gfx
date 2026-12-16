# egfx-audio

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `packages/egfx-audio/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

Zero-dependency OS-native streaming PCM sink and 32-voice stereo BGM/SFX audio mixer for GNU Emacs 29.1+.

## Architecture

Uses platform-native audio APIs directly with zero third-party audio libraries:

- **macOS**: AudioToolbox (`AudioQueue`)
- **Windows**: WinMM (`waveOut`)
- **Linux**: PulseAudio Simple (`libpulse-simple.so.0` loaded at runtime via `dlopen`)

Two modes share the same native audio core (`native/include/egfx_audio.h`, `native/src/egfx_audio.c`):

1. **Streaming PCM Sink (`egfx_audio_stream_t`)**: lock-free SPSC stereo `int16` ring buffer consumed directly by emulators (`egfx-retro`) and native C engines (`egfx-doom`).
2. **32-Voice Stereo Mixer (`egfx_audio_mixer_t`)**: real-time BGM and concurrent SFX mixer with a PCM WAV parser, linear resampling, procedural waveform synthesis (`sine`, `square`, `triangle`, `saw`, `noise`), stereo panning, pitch rate, and global mute hook (`egfx-audio-mute-hook`).

## Installation

### Option 1: egfx Package Archive (Recommended)

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-audio RET
;; M-x egfx-install-native RET
```

### Option 2: From Source

```sh
git clone https://github.com/emacs-gfx/egfx-audio.git
make -C egfx-audio native
make -C egfx-audio check
```

Build prerequisites: C11 compiler (`clang`, `gcc`, or MinGW-w64) and Emacs 29.1+ headers. On Linux, `libpulse-simple.so.0` is loaded dynamically at runtime (`dlopen`); no PulseAudio `-dev` headers are required.

```elisp
(add-to-list 'load-path "/path/to/egfx-audio")
(require 'egfx-audio)
```

## Quick Usage & Diagnostics

Run `M-x egfx-audio-doctor` inside Emacs to verify the dynamic module and native OS audio sink.

```elisp
(require 'egfx-audio)
(egfx-audio-start)
(egfx-audio-play-tone :wave 'triangle :freq 523.25 :duration 0.18 :volume 0.5)
(let ((bgm (egfx-audio-load-wav "~/music/theme.wav")))
  (egfx-audio-play-bgm bgm :volume 0.6 :loop t))
(egfx-audio-set-mute t t) ;; Global mute across all active audio streams
```

## Contributing

This repository is a read-only projection. Please feel free to open issues here, and submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)** following [CONTRIBUTING.md](https://github.com/emacs-gfx/emacs-gfx/blob/main/CONTRIBUTING.md).

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
