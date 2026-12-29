# Reel

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Emacs GFX Monorepo</a>
</p>

**Reel** (`M-x reel`) is an industrial-grade 60 FPS GPU screen-recording packager, smooth Auto-Zoom motion composer, and multi-track non-linear video editor for **GNU Emacs 29.1+**, built declaratively on [`egaf`](../../packages/egaf) and [`egfx`](../../packages/egfx).

## Highlights

- **Persistent VideoToolbox Frame Engine & `mpv` Hardware Clock**: Persistent macOS `AVAssetImageGenerator` daemon decodes exact/scrub HiDPI frames across multi-hour recordings in milliseconds without process-spawn overhead, while `mpv` JSON IPC `time-pos` observation locks the playhead to hardware audio DAC timing across `j / k / l` bi-directional shuttle speeds (`-4x .. +4x`).
- **3-Zone Stage, Dual-Up Trim Monitor & Cursor Telemetry**: Collapsible Multi-Asset Media & FX Bin, WYSIWYG 60 FPS GPU Monitor (10 studio gradients, macOS window chrome, Dual-Up Trim Slip comparison view, Rule-of-Thirds wireframe, and Keynote Intro/Outro card previews), plus sidecar cursor telemetry (`<video>.telemetry.jsonl`) & motion-hotspot synthesis generating Auto-Zoom camera curves, click-ripple rings, and Keystroke HUDs automatically.
- **Offline `whisper.cpp` Word-Level ASR & Text-Based Video Editing**: Local Metal-accelerated `whisper-cli` transcription generates word-timestamped subtitles and detects vocal filler words (`um`, `uh`, `嗯`, `呃`); deleting a subtitle row in the `Captions` view, `C-x C-q` Spatial Edit Mode, or `*Reel Transcript*` (`C-c C-k` / `C-c C-c`) non-destructively razor-cuts and ripple-shifts `V1` video and all overlay tracks.
- **7-Track Magnetic Timeline (`egaf-ui-timeline`)**: Direct mouse drag-move and edge-trimming with magnetic snap guidelines across `V1 Clips` (`xfade` transitions & freeze-frame holds), `A1 Audio Envelope`, `M1 BGM`, `Z1 Auto-Zoom`, `N1 Spotlight / Callout / Privacy Redact`, `C1 Bilingual Subtitles`, and `K1 Keystroke HUDs`, plus ruler In/Out brackets and right-edge-clamped Chapter Markers.
- **`.cube` 3D LUTs, Live RGB/LUFS Scopes & Smart Multi-Platform Queue**: Load DaVinci `.cube` 3D LUTs (with 3 built-in studio LUTs) alongside live 32-bin RGB vector scopes and EBU R128 `-16 LUFS` / True-Peak meters; export 60 FPS VideoToolbox MP4, Smart Subject-Tracking `9:16` Vertical Shorts, 540p Proxy, adaptive byte-budget GIF, dual `16:9` + `4:3` covers, stage snapshots, and `3x3` Storyboard QA Sheets singly or through the background **Batch Render Queue** (`Q`).

## Quick Start

```elisp
(require 'reel)

;; Launch the full 3-zone Reel NLE workstation (or docked capture sidebar):
;; M-x reel RET
;; M-x reel-sidebar RET
```

## Programmable Elisp API

```elisp
(require 'egaf)
(require 'reel)

;; Query the active multi-track project headlessly or drive actions from Elisp:
(egaf-app-query 'reel :project-summary)
```
