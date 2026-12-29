// Cursor & Modifier-Chord Telemetry Sidecar Recorder + Smart Camera / Click-Ripple Synthesizer.
// Uses macOS `NSEvent` mouse/button/modifier polling (zero TCC Accessibility prompt, never logs passwords)
// plus FFmpeg visual motion-hotspot analysis fallback for pre-recorded videos without sidecar telemetry.

import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

const SWIFT_CURSOR_TAP_SRC = `
import AppKit
import Foundation

let outPath = CommandLine.arguments[1]
FileManager.default.createFile(atPath: outPath, contents: nil)
guard let fh = FileHandle(forWritingAtPath: outPath) else { exit(1) }

var keepRunning = true
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigIntSrc.setEventHandler { try? fh.close(); exit(0) }
sigIntSrc.resume()
let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigTermSrc.setEventHandler { try? fh.close(); exit(0) }
sigTermSrc.resume()

let t0 = ProcessInfo.processInfo.systemUptime
var prevButtons = 0
var prevX = -1.0
var prevY = -1.0
var lastMods = ""

func modLabel(_ flags: NSEvent.ModifierFlags) -> String {
  var parts: [String] = []
  if flags.contains(.control) { parts.append("C") }
  if flags.contains(.option)  { parts.append("M") }
  if flags.contains(.command) { parts.append("s") }
  if flags.contains(.shift)   { parts.append("S") }
  return parts.count >= 2 ? parts.joined(separator: "-") : ""
}

let timer = DispatchSource.makeTimerSource(queue: .main)
timer.schedule(deadline: .now(), repeating: .milliseconds(33))
timer.setEventHandler {
  let screenFrame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
  let loc = NSEvent.mouseLocation
  let nx = max(0.0, min(1.0, Double((loc.x - screenFrame.minX) / max(1.0, screenFrame.width))))
  // Convert AppKit bottom-left Y to top-left normalized Y
  let ny = max(0.0, min(1.0, Double(1.0 - (loc.y - screenFrame.minY) / max(1.0, screenFrame.height))))
  let buttons = NSEvent.pressedMouseButtons
  let clickEdge = (buttons != 0 && prevButtons == 0) ? 1 : 0
  prevButtons = buttons

  let mods = modLabel(NSEvent.modifierFlags)
  let modChanged = (!mods.isEmpty && mods != lastMods)
  lastMods = mods

  let moved = abs(nx - prevX) > 0.008 || abs(ny - prevY) > 0.008
  if clickEdge == 1 || modChanged || moved {
    prevX = nx
    prevY = ny
    let t = round((ProcessInfo.processInfo.systemUptime - t0) * 1000.0) / 1000.0
    let rx = round(nx * 1000.0) / 1000.0
    let ry = round(ny * 1000.0) / 1000.0
    var line = "{\\"t\\":\\(t),\\"x\\":\\(rx),\\"y\\":\\(ry)"
    if clickEdge == 1 { line += ",\\"click\\":1" }
    if modChanged { line += ",\\"mods\\":\\"\\(mods)\\"" }
    line += "}\\n"
    if let d = line.data(using: .utf8) {
      try? fh.write(contentsOf: d)
    }
  }
}
timer.resume()
dispatchMain()
`;

export function telemetrySidecarPath(videoFile) {
  const abs = path.resolve(videoFile);
  const base = abs.slice(0, abs.length - path.extname(abs).length);
  return `${base}.telemetry.jsonl`;
}

export function createTelemetryEngine({ cacheRoot, swiftc, ffmpeg, childEnv, runProc, ensureDir }) {
  let tapChecked = false;
  let tapBin = null;

  async function ensureTapBin() {
    if (tapChecked) return tapBin;
    tapChecked = true;
    if (!swiftc) return null;
    const binDir = ensureDir(path.join(cacheRoot, 'bin'));
    const hash = crypto.createHash('sha1').update(SWIFT_CURSOR_TAP_SRC).digest('hex').slice(0, 10);
    const outBin = path.join(binDir, `cursor-tap-${hash}`);
    if (fs.existsSync(outBin)) {
      tapBin = outBin;
      return outBin;
    }
    const srcFile = path.join(binDir, `cursor-tap-${hash}.swift`);
    fs.writeFileSync(srcFile, SWIFT_CURSOR_TAP_SRC, 'utf8');
    const res = await runProc(swiftc, ['-O', srcFile, '-o', outBin]);
    if (res.code === 0 && fs.existsSync(outBin)) {
      tapBin = outBin;
      return outBin;
    }
    return null;
  }

  async function startTapForVideo(videoFile) {
    const bin = await ensureTapBin();
    if (!bin) return null;
    const outJsonl = telemetrySidecarPath(videoFile);
    const child = spawn(bin, [outJsonl], {
      env: childEnv,
      stdio: ['ignore', 'ignore', 'ignore'],
    });
    child.on('error', () => {});
    return {
      file: outJsonl,
      stop() {
        if (!child.killed) {
          try {
            child.kill('SIGINT');
          } catch { /* ignore */ }
        }
      },
    };
  }

  function parseTelemetryJsonl(jsonlFile) {
    if (!jsonlFile || !fs.existsSync(jsonlFile)) return [];
    const lines = fs.readFileSync(jsonlFile, 'utf8').split('\n');
    const events = [];
    for (const line of lines) {
      const s = line.trim();
      if (!s) continue;
      try {
        const obj = JSON.parse(s);
        if (typeof obj.t === 'number' && typeof obj.x === 'number' && typeof obj.y === 'number') {
          events.push(obj);
        }
      } catch { /* skip malformed */ }
    }
    return events;
  }

  /** Detect real inter-frame UI activity centroids `(x, y)` on existing videos without telemetry sidecars. */
  async function detectVisualMotionHotspots(videoFile, srcStart, srcEnd) {
    const span = Math.max(0.5, srcEnd - srcStart);
    const sampleHz = span <= 12 ? 2.0 : 1.0;
    const gw = 16;
    const gh = 9;
    const res = await runProc(ffmpeg, [
      '-hide_banner', '-loglevel', 'error',
      '-ss', srcStart.toFixed(3),
      '-t', span.toFixed(3),
      '-i', videoFile,
      '-vf', `fps=${sampleHz},scale=${gw}:${gh}:flags=area,format=gray`,
      '-f', 'rawvideo',
      'pipe:1',
    ]);
    const frameBytes = gw * gh;
    if (res.code !== 0 || res.stdout.length < frameBytes * 2) return [];
    const nFrames = Math.floor(res.stdout.length / frameBytes);
    const hotspots = [];
    for (let f = 1; f < nFrames; f++) {
      const prevOff = (f - 1) * frameBytes;
      const curOff = f * frameBytes;
      let sumDiff = 0;
      let wx = 0;
      let wy = 0;
      let peakDiff = 0;
      for (let y = 0; y < gh; y++) {
        for (let x = 0; x < gw; x++) {
          const idx = y * gw + x;
          const d = Math.abs(res.stdout[curOff + idx] - res.stdout[prevOff + idx]);
          if (d > 10) {
            const weight = d * d;
            sumDiff += weight;
            wx += ((x + 0.5) / gw) * weight;
            wy += ((y + 0.5) / gh) * weight;
            if (d > peakDiff) peakDiff = d;
          }
        }
      }
      if (sumDiff > 900 && peakDiff >= 18) {
        hotspots.push({
          t: srcStart + f / sampleHz,
          x: Math.max(0.14, Math.min(0.86, Math.round((wx / sumDiff) * 100) / 100)),
          y: Math.max(0.14, Math.min(0.86, Math.round((wy / sumDiff) * 100) / 100)),
          score: sumDiff,
          click: 1,
        });
      }
    }
    return hotspots;
  }

  /** Synthesize Auto-Zoom segments, Click Ripples, and HUD cues across timeline clips. */
  async function synthesizeFromTelemetry(params = {}) {
    const rawClips = Array.isArray(params.clips) && params.clips.length
      ? params.clips
      : params.source_file
        ? [{ file: params.source_file, src_start: 0, src_end: Number(params.out_duration || 10), start: 0, end: Number(params.out_duration || 10), speed: 1.0 }]
        : [];
    const outDur = Math.max(1.0, Number(params.out_duration || 10.0));
    const explicitTelemetry = params.telemetry_file && fs.existsSync(path.resolve(params.telemetry_file))
      ? path.resolve(params.telemetry_file)
      : '';

    const mappedClicks = [];
    const mappedMods = [];
    let usedSidecar = false;

    for (const c of rawClips) {
      if (c.muted) continue;
      const cf = path.resolve(c.file || params.source_file || '');
      if (!cf || !fs.existsSync(cf)) continue;
      const ss = Number(c.src_start ?? 0);
      const se = Number(c.src_end ?? ss + 5);
      const cs = Number(c.start ?? 0);
      const ce = Number(c.end ?? cs + (se - ss));
      const spd = Math.max(0.25, Number(c.speed || 1.0));
      const sidecar = explicitTelemetry || telemetrySidecarPath(cf);
      let evs = parseTelemetryJsonl(sidecar).filter((e) => e.t >= ss && e.t <= se);

      if (evs.length > 0) {
        usedSidecar = true;
      } else {
        evs = await detectVisualMotionHotspots(cf, ss, se);
      }

      for (const e of evs) {
        const outSec = Math.round((cs + (e.t - ss) / spd) * 100) / 100;
        if (outSec < cs || outSec > Math.min(outDur, ce)) continue;
        if (e.click) {
          mappedClicks.push({
            sec: outSec,
            x: Math.max(0.12, Math.min(0.88, Number(e.x))),
            y: Math.max(0.12, Math.min(0.88, Number(e.y))),
            score: Number(e.score || 5000),
          });
        }
        if (e.mods || e.key) {
          mappedMods.push({
            sec: outSec,
            keys: String(e.key || `${e.mods} + Click`),
          });
        }
      }
    }

    // Deduplicate clicks within 0.85s (keep strongest motion / first click)
    mappedClicks.sort((a, b) => a.sec - b.sec);
    const cleanClicks = [];
    for (const ck of mappedClicks) {
      const prev = cleanClicks[cleanClicks.length - 1];
      if (!prev || ck.sec - prev.sec >= 0.95) {
        cleanClicks.push({ sec: ck.sec, x: ck.x, y: ck.y });
      }
    }

    // Cluster clicks into non-overlapping smooth spring/cosine Auto-Zoom segments
    const zooms = [];
    let cursorEnd = 0.0;
    for (const ck of cleanClicks) {
      if (zooms.length >= 8) break;
      if (ck.sec < cursorEnd + 0.55) continue;
      const zs = Math.round(Math.max(0.1, ck.sec - 0.32) * 100) / 100;
      const ze = Math.round(Math.min(outDur - 0.1, zs + 2.25) * 100) / 100;
      if (ze - zs < 0.9) continue;
      const distFromCenter = Math.hypot(ck.x - 0.5, ck.y - 0.5);
      const scale = distFromCenter > 0.25 ? 1.95 : 1.80;
      zooms.push({
        start: zs,
        end: ze,
        scale,
        fx: ck.x,
        fy: ck.y,
        label: `${scale.toFixed(2)}x`,
      });
      cursorEnd = ze;
    }

    const huds = [];
    let hudEnd = 0;
    for (const m of mappedMods) {
      if (m.sec < hudEnd + 0.5) continue;
      const hs = m.sec;
      const he = Math.round(Math.min(outDur, hs + 1.6) * 100) / 100;
      if (he - hs >= 0.5) {
        huds.push({ start: hs, end: he, keys: m.keys });
        hudEnd = he;
      }
    }

    return {
      source: usedSidecar ? 'telemetry_sidecar' : 'motion_hotspots',
      clicks: cleanClicks.slice(0, 24),
      zooms,
      huds,
    };
  }

  return { startTapForVideo, synthesizeFromTelemetry, telemetrySidecarPath };
}
