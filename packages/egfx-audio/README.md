# egfx-audio

> Read-only projection of `packages/egfx-audio/` from [`emacs-gfx/emacs-gfx`](https://github.com/emacs-gfx/emacs-gfx). Open issues and PRs in the monorepo.

Shared zero-dependency OS-native audio library for the `emacs-gfx` ecosystem.

## Architecture

Uses platform-native audio APIs directly with zero third-party libraries:

- **macOS**: AudioToolbox (`AudioQueue`)
- **Windows**: WinMM (`waveOut`)
- **Linux**: PulseAudio Simple (`libpulse-simple.so.0` loaded at runtime via `dlopen`)

Two modes share the same native audio core (`native/include/egfx_audio.h`, `native/src/egfx_audio.c`):

1. **Streaming PCM Sink (`egfx_audio_stream_t`)**: lock-free SPSC stereo `int16` ring buffer consumed directly by emulators (`games/egfx-retro`) and native C game engines (`games/egfx-doom`).
2. **32-Voice Stereo Mixer (`egfx_audio_mixer_t`)**: real-time BGM + concurrent SFX mixer with built-in PCM WAV parser, automatic linear resampling, procedural waveform synthesizer (`sine`, `square`, `triangle`, `saw`, `noise`), stereo panning, pitch rate, and global mute hook (`egfx-audio-mute-hook`).

## Build & Verify

```sh
make -C packages/egfx-audio native
make -C packages/egfx-audio check
```

## Quick Elisp Usage

```elisp
(require 'egfx-audio)
(egfx-audio-start)
(egfx-audio-play-tone :wave 'triangle :freq 523.25 :duration 0.18 :volume 0.5)
(let ((bgm (egfx-audio-load-wav "~/music/theme.wav")))
  (egfx-audio-play-bgm bgm :volume 0.6 :loop t))
(egfx-audio-set-mute t t) ;; Global Boss Key mute across all games
```
