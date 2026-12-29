# Reel

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Emacs GFX Monorepo</a>
</p>

**Reel** (`M-x reel`) is an industrial-grade 60 FPS GPU screen-recording packager, smooth Auto-Zoom motion composer, and multi-track non-linear video editor for **GNU Emacs 29.1+**, built declaratively on [`egaf`](../../packages/egaf) and [`egfx`](../../packages/egfx).

## Highlights

- **3-Zone Workstation & Screen Studio Packaging**: Collapsible Multi-Asset Media & FX Bin, WYSIWYG 60 FPS GPU Monitor (10 studio gradients, macOS window chrome, Rule-of-Thirds & 90% Title-Safe wireframe, and Keynote Intro/Outro card previews), and 4-mode Context Inspector (`Stage` / `Color` / `Audio` / `Cards` + per-item inspectors).
- **Multi-Source Heterogeneous Clips, `xfade` Transitions & Ripple Sync**: Stitch multiple videos across mixed resolutions, frame rates, and silent/narrated audio tracks; apply `fade`, `wipeleft`, `slideup`, `smoothleft`, or `fadeblack` transitions, non-destructive freeze-frame holds, and one-click **Auto-Cut Silences** (`A`) that ripple-aligns all downstream zooms, annotations, chapters, and captions automatically.
- **6-Track Direct-Manipulation Timeline (`egaf-ui-timeline`)**: Drag timeline items directly to move or edge-trim intervals across `V1 Clips`, `A1 Audio Envelope`, `M1 BGM`, `Z1 Auto-Zoom`, `N1 Spotlight / Callout / Privacy Redact`, and `C1 Bilingual Subtitles & Keystroke HUDs`, plus ruler In/Out sub-ranges and clickable Chapter Markers.
- **Color Grading, `mpv` Live Audio Monitor & Sidechain Mastering**: 6 LUT look presets (`Neutral`, `Crisp UI`, `Cinema Warm`, `Cool Tech`, `Vivid`, `Mono`) + fine `eq`/`unsharp` controls, sample-accurate `mpv` JSON IPC preview audio monitoring, EBU R128 `-16 LUFS` loudness normalization, and automatic BGM `sidechaincompress` voice ducking.
- **6-Target Hardware Delivery**: Zero-dependency keep-alive Node.js compositor (`scripts/reel-worker.mjs`) exporting 60 FPS `h264_videotoolbox` / `hevc_videotoolbox` Master MP4 (with embedded chapters + `.srt` + `.chapters.txt`), 540p fast Proxy MP4, byte-budget adaptive GIF, dual `16:9` + `4:3` covers (`Editorial Zero-Crop` & `Dark Cinema`), stage snapshots, and `3x3` Storyboard QA Contact Sheets.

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
