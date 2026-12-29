#!/usr/bin/env node
// Keep-Alive NDJSON Multi-Asset NLE, Motion Graphics, Audio Mastering & Monitor Worker for `reel`.
// Zero npm dependencies (Node.js 18+ stdlib + FFmpeg/FFprobe + optional mpv, rsvg-convert, macos-screencast & Swift CoreText).

import { spawn, spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { createInterface } from 'node:readline';
import zlib from 'node:zlib';
import { createFrameEngine, escapeFilterPath } from './lib/av-frames.mjs';
import { createTelemetryEngine, telemetrySidecarPath } from './lib/telemetry.mjs';
import { createWhisperEngine } from './lib/asr-whisper.mjs';
import { createScopesEngine } from './lib/scopes-lut.mjs';

const HOME = os.homedir();
const EXTRA_PATHS = [
  '/opt/homebrew/opt/ffmpeg-full/bin',
  '/opt/homebrew/bin',
  '/usr/local/bin',
  path.join(HOME, '.local', 'bin'),
];
const CHILD_ENV = {
  ...process.env,
  PATH: [...EXTRA_PATHS, process.env.PATH || ''].filter(Boolean).join(path.delimiter),
};

let cacheRoot = path.join(
  process.env.XDG_CACHE_HOME || path.join(HOME, '.cache'),
  'emacs-gfx',
  'reel'
);
let stateDir = path.join(HOME, '.emacs.d', 'reel');

for (let i = 2; i < process.argv.length; i++) {
  if (process.argv[i] === '--cache-dir' && process.argv[i + 1]) {
    cacheRoot = process.argv[++i];
  } else if (process.argv[i] === '--state-dir' && process.argv[i + 1]) {
    stateDir = process.argv[++i];
  }
}

function ensureDir(dir, mode = 0o755) {
  fs.mkdirSync(dir, { recursive: true, mode });
  return dir;
}

function sendLine(obj) {
  process.stdout.write(JSON.stringify(obj) + '\n');
}

function emitEvent(event, payload = {}) {
  sendLine({ event, ...payload });
}

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

function findBinary(name) {
  for (const dir of (CHILD_ENV.PATH || '').split(path.delimiter)) {
    if (!dir) continue;
    const cand = path.join(dir, name);
    try {
      fs.accessSync(cand, fs.constants.X_OK);
      return cand;
    } catch {
      // keep scanning
    }
  }
  return null;
}

const FFMPEG = findBinary('ffmpeg') || 'ffmpeg';
const FFPROBE = findBinary('ffprobe') || 'ffprobe';
const MPV_BIN = findBinary('mpv') || (fs.existsSync('/Applications/mpv.app/Contents/MacOS/mpv') ? '/Applications/mpv.app/Contents/MacOS/mpv' : null);
const RSVG = findBinary('rsvg-convert');
const SCREENCAST = findBinary('macos-screencast');
const SWIFTC = process.platform === 'darwin' ? findBinary('swiftc') : null;
const OSASCRIPT = process.platform === 'darwin' ? findBinary('osascript') : null;
const WHISPER_CLI = findBinary('whisper-cli') || findBinary('whisper');

let cachedEncoders = null;
function probeEncoders() {
  if (cachedEncoders) return cachedEncoders;
  cachedEncoders = { h264_vt: false, hevc_vt: false };
  if (process.platform !== 'darwin') return cachedEncoders;
  try {
    const r = spawnSync(FFMPEG, ['-hide_banner', '-encoders'], {
      env: CHILD_ENV,
      encoding: 'utf8',
      timeout: 4000,
    });
    const out = r.stdout || '';
    cachedEncoders.h264_vt = out.includes('h264_videotoolbox');
    cachedEncoders.hevc_vt = out.includes('hevc_videotoolbox');
  } catch {
    // ignore
  }
  return cachedEncoders;
}

function hasVideoToolbox() {
  return probeEncoders().h264_vt;
}

function runProc(cmd, args, opts = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(cmd, args, {
      env: CHILD_ENV,
      stdio: ['ignore', 'pipe', 'pipe'],
      ...opts,
    });
    const outChunks = [];
    const errChunks = [];
    child.stdout.on('data', (c) => outChunks.push(c));
    child.stderr.on('data', (c) => errChunks.push(c));
    child.on('error', reject);
    child.on('close', (code) => {
      resolve({
        code: code ?? -1,
        stdout: Buffer.concat(outChunks),
        stderr: Buffer.concat(errChunks).toString('utf8'),
      });
    });
  });
}

const frameEngine = createFrameEngine({
  cacheRoot,
  swiftc: SWIFTC,
  ffmpeg: FFMPEG,
  childEnv: CHILD_ENV,
  runProc,
  ensureDir,
});

const telemetryEngine = createTelemetryEngine({
  cacheRoot,
  swiftc: SWIFTC,
  ffmpeg: FFMPEG,
  childEnv: CHILD_ENV,
  runProc,
  ensureDir,
});

const whisperEngine = createWhisperEngine({
  cacheRoot,
  whisperCli: WHISPER_CLI,
  ffmpeg: FFMPEG,
  runProc,
  ensureDir,
});

const scopesEngine = createScopesEngine({
  cacheRoot,
  ffmpeg: FFMPEG,
  runProc,
  ensureDir,
});

function escapeXml(str) {
  return String(str ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&apos;');
}

function formatSrtTime(sec) {
  const ms = Math.max(0, Math.round(Number(sec || 0) * 1000));
  const h = String(Math.floor(ms / 3600000)).padStart(2, '0');
  const m = String(Math.floor(ms / 60000) % 60).padStart(2, '0');
  const s = String(Math.floor(ms / 1000) % 60).padStart(2, '0');
  const rem = String(ms % 1000).padStart(3, '0');
  return `${h}:${m}:${s},${rem}`;
}

function formatMmSs(sec, precise = false) {
  const v = Math.max(0, Number(sec || 0));
  const m = Math.floor(v / 60);
  const r = v - m * 60;
  return precise
    ? `${String(m).padStart(2, '0')}:${r.toFixed(1).padStart(4, '0')}`
    : `${String(m).padStart(2, '0')}:${String(Math.floor(r)).padStart(2, '0')}`;
}

// ---------------------------------------------------------------------------
// Background `mpv` JSON IPC Live Audio Monitor (Adapted from `egaf-podcast`)
// ---------------------------------------------------------------------------

let activeMpvFile = '';
let mpvClockSock = null;
let lastMpvClockEmit = 0;

async function ensureMpvClockObserver() {
  if (mpvClockSock && !mpvClockSock.destroyed) return;
  const sockPath = resolveMpvSock();
  const sock = await connectMpv(sockPath, 200);
  if (!sock) return;
  mpvClockSock = sock;
  let buf = '';
  sock.on('close', () => { if (mpvClockSock === sock) mpvClockSock = null; });
  sock.on('error', () => { if (mpvClockSock === sock) mpvClockSock = null; });
  sock.on('data', (d) => {
    buf += d.toString('utf8');
    let nl;
    while ((nl = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, nl);
      buf = buf.slice(nl + 1);
      let msg;
      try { msg = JSON.parse(line); } catch { continue; }
      if (msg && msg.event === 'property-change' && msg.name === 'time-pos' && typeof msg.data === 'number') {
        const now = Date.now();
        if (activeMpvFile && now - lastMpvClockEmit >= 65) {
          lastMpvClockEmit = now;
          emitEvent('monitor_clock', {
            file: activeMpvFile,
            src_sec: Math.round(msg.data * 1000) / 1000,
          });
        }
      }
    }
  });
  try {
    sock.write(JSON.stringify({ command: ['observe_property', 1001, 'time-pos'] }) + '\n');
  } catch { /* ignore */ }
}

function resolveMpvSock() {
  if (process.platform === 'win32') {
    const user = (os.userInfo().username || 'user').replace(/[^a-zA-Z0-9_-]/g, '_');
    return `\\\\.\\pipe\\egaf-reel-mpv-${user}`;
  }
  const cand = path.join(stateDir, 'mpv.sock');
  if (Buffer.byteLength(cand, 'utf8') < 96) return cand;
  const uid = typeof process.getuid === 'function' ? process.getuid() : 'u';
  const shortDir = ensureDir(path.join(os.tmpdir(), `egaf-reel-${uid}`), 0o700);
  return path.join(shortDir, 'mpv.sock');
}

function connectMpv(sockPath, timeoutMs = 280) {
  return new Promise((resolve) => {
    const sock = net.createConnection(sockPath);
    let settled = false;
    const finish = (res) => {
      if (settled) return;
      settled = true;
      clearTimeout(tm);
      resolve(res);
    };
    const tm = setTimeout(() => {
      try { sock.destroy(); } catch { /* ignore */ }
      finish(null);
    }, timeoutMs);
    sock.once('connect', () => finish(sock));
    sock.once('error', () => {
      try { sock.destroy(); } catch { /* ignore */ }
      finish(null);
    });
  });
}

function makeMpvClient(sock) {
  let seq = 0;
  let buf = '';
  let closed = false;
  const pending = new Map();
  const failAll = (reason) => {
    closed = true;
    for (const [, fn] of pending) fn({ __error: reason });
    pending.clear();
  };
  sock.on('close', () => failAll('closed'));
  sock.on('error', () => failAll('error'));
  sock.on('data', (d) => {
    buf += d.toString('utf8');
    let nl;
    while ((nl = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, nl);
      buf = buf.slice(nl + 1);
      let msg;
      try { msg = JSON.parse(line); } catch { continue; }
      if (msg.request_id && pending.has(msg.request_id)) {
        const resolve = pending.get(msg.request_id);
        pending.delete(msg.request_id);
        resolve(msg.error === 'success' || msg.error === undefined ? msg.data : { __error: msg.error });
      }
    }
  });
  const send = (command, timeoutMs = 1500) =>
    new Promise((resolve) => {
      if (closed || sock.destroyed) return resolve({ __error: 'closed' });
      const rid = ++seq;
      const tm = setTimeout(() => {
        pending.delete(rid);
        resolve({ __error: 'timeout' });
      }, timeoutMs);
      pending.set(rid, (val) => {
        clearTimeout(tm);
        resolve(val);
      });
      try {
        sock.write(JSON.stringify({ command, request_id: rid }) + '\n');
      } catch (err) {
        clearTimeout(tm);
        pending.delete(rid);
        resolve({ __error: err.message });
      }
    });
  return {
    send,
    close: () => {
      failAll('closed');
      try { sock.destroy(); } catch { /* ignore */ }
    },
  };
}

async function ensureMpv() {
  if (!MPV_BIN) return null;
  ensureDir(stateDir, 0o700);
  const sockPath = resolveMpvSock();
  let sock = await connectMpv(sockPath, 220);
  if (sock) return makeMpvClient(sock);

  if (process.platform !== 'win32' && fs.existsSync(sockPath)) {
    try { fs.unlinkSync(sockPath); } catch { /* ignore */ }
  }
  const logFile = path.join(stateDir, 'mpv.log');
  const outFd = fs.openSync(logFile, 'a');
  try {
    const child = spawn(
      MPV_BIN,
      [
        '--idle=yes',
        '--no-video',
        '--force-window=no',
        '--audio-display=no',
        '--no-terminal',
        '--keep-open=yes',
        '--hr-seek=yes',
        `--input-ipc-server=${sockPath}`,
      ],
      {
        detached: true,
        windowsHide: true,
        stdio: ['ignore', outFd, outFd],
        env: CHILD_ENV,
      }
    );
    child.on('error', () => {});
    child.unref();
  } finally {
    try { fs.closeSync(outFd); } catch { /* ignore */ }
  }
  const deadline = Date.now() + 3000;
  while (Date.now() < deadline) {
    await sleep(120);
    sock = await connectMpv(sockPath, 220);
    if (sock) return makeMpvClient(sock);
  }
  return null;
}

async function syncMonitorPlayer(params = {}) {
  if (!MPV_BIN) return { available: false };
  const playing = Boolean(params.playing);
  const muted = Boolean(params.muted);
  const file = params.file ? path.resolve(params.file) : '';
  const sockPath = resolveMpvSock();

  if (!playing || !file || !fs.existsSync(file)) {
    const sock = await connectMpv(sockPath, 160);
    if (sock) {
      const c = makeMpvClient(sock);
      await c.send(['set_property', 'pause', true], 600);
      c.close();
    }
    return { available: true, playing: false };
  }

  const mpv = await ensureMpv();
  if (!mpv) return { available: false };
  try {
    const vol = Math.max(0, Math.min(150, Math.round(Number(params.volume ?? 1.0) * 100)));
    const spd = Math.max(0.25, Math.min(4.0, Number(params.speed || 1.0)));
    const targetSec = Math.max(0, Number(params.sec || 0));
    const af = params.voice_boost ? 'lavfi=[highpass=f=75,dynaudnorm=f=150:g=13:p=0.9:m=5]' : '';

    await mpv.send(['set_property', 'mute', muted]);
    await mpv.send(['set_property', 'volume', vol]);
    await mpv.send(['set_property', 'speed', spd]);
    await mpv.send(['set_property', 'af', af]);

    if (activeMpvFile !== file) {
      activeMpvFile = file;
      await mpv.send(['loadfile', file, 'replace']);
      await sleep(70);
      await mpv.send(['seek', targetSec, 'absolute+exact']);
      await mpv.send(['set_property', 'pause', false]);
    } else {
      const [curPos, curPause] = await Promise.all([
        mpv.send(['get_property', 'time-pos'], 500),
        mpv.send(['get_property', 'pause'], 500),
      ]);
      if (typeof curPos === 'number' && Math.abs(curPos - targetSec) > 0.35) {
        await mpv.send(['seek', targetSec, 'absolute+exact']);
      }
      if (curPause !== false) {
        await mpv.send(['set_property', 'pause', false]);
      }
    }
    ensureMpvClockObserver().catch(() => {});
    return { available: true, playing: true, file, sec: targetSec };
  } finally {
    mpv.close();
  }
}

async function quitMonitorPlayer() {
  activeMpvFile = '';
  if (mpvClockSock && !mpvClockSock.destroyed) {
    try { mpvClockSock.destroy(); } catch { /* ignore */ }
  }
  mpvClockSock = null;
  const sockPath = resolveMpvSock();
  const sock = await connectMpv(sockPath, 180);
  if (!sock) return { quit: true };
  const c = makeMpvClient(sock);
  try {
    await c.send(['quit'], 600);
  } finally {
    c.close();
  }
  if (process.platform !== 'win32' && fs.existsSync(sockPath)) {
    try { fs.unlinkSync(sockPath); } catch { /* ignore */ }
  }
  return { quit: true };
}

// ---------------------------------------------------------------------------
// Zero-Dependency 32-bit RGBA PNG Encoder & Procedural Backdrop / Mask Painter
// ---------------------------------------------------------------------------

const CRC_TABLE = (() => {
  const tbl = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) {
      c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    tbl[n] = c >>> 0;
  }
  return tbl;
})();

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type, data) {
  const typeBuf = Buffer.from(type, 'ascii');
  const lenBuf = Buffer.alloc(4);
  lenBuf.writeUInt32BE(data.length, 0);
  const crcInput = Buffer.concat([typeBuf, data]);
  const crcBuf = Buffer.alloc(4);
  crcBuf.writeUInt32BE(crc32(crcInput), 0);
  return Buffer.concat([lenBuf, crcInput, crcBuf]);
}

function encodeRgbaPng(width, height, rgba) {
  const stride = width * 4;
  const raw = Buffer.alloc((stride + 1) * height);
  for (let y = 0; y < height; y++) {
    const rowOff = y * (stride + 1);
    raw[rowOff] = 0;
    rgba.copy(raw, rowOff + 1, y * stride, (y + 1) * stride);
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8;
  ihdr[9] = 6;
  ihdr[10] = 0;
  ihdr[11] = 0;
  ihdr[12] = 0;
  const compressed = zlib.deflateSync(raw, { level: 3 });
  return Buffer.concat([
    Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
    pngChunk('IHDR', ihdr),
    pngChunk('IDAT', compressed),
    pngChunk('IEND', Buffer.alloc(0)),
  ]);
}

function parseHexColor(hex, fallback = [24, 28, 38, 255]) {
  if (typeof hex !== 'string') return fallback;
  const h = hex.trim().replace(/^#/, '');
  if (h.length === 6) {
    return [
      parseInt(h.slice(0, 2), 16) || 0,
      parseInt(h.slice(2, 4), 16) || 0,
      parseInt(h.slice(4, 6), 16) || 0,
      255,
    ];
  }
  if (h.length === 8) {
    return [
      parseInt(h.slice(0, 2), 16) || 0,
      parseInt(h.slice(2, 4), 16) || 0,
      parseInt(h.slice(4, 6), 16) || 0,
      parseInt(h.slice(6, 8), 16) || 255,
    ];
  }
  return fallback;
}

const WALLPAPER_PRESETS = {
  obsidian: ['#0f172a', '#1e293b'],
  indigo: ['#1e1b4b', '#312e81'],
  sequoia: ['#172554', '#3b0764'],
  frost: ['#1e293b', '#334155'],
  sunset: ['#431407', '#7c2d12'],
  slate: ['#18181b', '#27272a'],
  paper: ['#e2e8f0', '#cbd5e1'],
  noir: ['#09090b', '#111827'],
  aurora: ['#0c4a6e', '#1e1b4b'],
  warmstone: ['#292524', '#44403c'],
};

function sdfRoundedBox(px, py, cx, cy, hw, hh, r) {
  const dx = Math.abs(px - cx) - (hw - r);
  const dy = Math.abs(py - cy) - (hh - r);
  const ox = Math.max(dx, 0);
  const oy = Math.max(dy, 0);
  return Math.hypot(ox, oy) + Math.min(Math.max(dx, dy), 0) - r;
}

function renderStageBackdropPng(outFile, W, H, frameBox, opts = {}) {
  const preset = WALLPAPER_PRESETS[opts.wallpaper_id] || WALLPAPER_PRESETS.obsidian;
  const c1 = parseHexColor(opts.wallpaper_c1 || preset[0]);
  const c2 = parseHexColor(opts.wallpaper_c2 || preset[1]);
  const radius = Math.max(0, Number(opts.radius ?? 14));
  const shadowMode = opts.shadow || 'floating';
  const shadowBlur =
    shadowMode === 'none' ? 0 : shadowMode === 'subtle' ? 16 : shadowMode === 'cinema' ? 46 : 30;
  const shadowAlpha =
    shadowMode === 'none' ? 0 : shadowMode === 'subtle' ? 0.28 : shadowMode === 'cinema' ? 0.62 : 0.46;
  const shadowDy = shadowMode === 'none' ? 0 : Math.round(shadowBlur * 0.34);

  const fx = frameBox.x;
  const fy = frameBox.y;
  const fw = frameBox.w;
  const fh = frameBox.h;
  const fcx = fx + fw * 0.5;
  const fcy = fy + fh * 0.5;
  const fhw = fw * 0.5;
  const fhh = fh * 0.5;
  const effR = Math.min(radius, fhw, fhh);

  const buf = Buffer.alloc(W * H * 4);
  const invDiag = 1.0 / Math.max(1, W + H);

  for (let y = 0; y < H; y++) {
    for (let x = 0; x < W; x++) {
      const t = Math.min(1, Math.max(0, (x * 0.62 + y * 0.78) * invDiag));
      let r = c1[0] + (c2[0] - c1[0]) * t;
      let g = c1[1] + (c2[1] - c1[1]) * t;
      let b = c1[2] + (c2[2] - c1[2]) * t;

      const nx = (x - W * 0.5) / (W * 0.5);
      const ny = (y - H * 0.42) / (H * 0.58);
      const vig = Math.max(0, 1 - 0.14 * (nx * nx + ny * ny));
      r *= vig;
      g *= vig;
      b *= vig;

      if (shadowBlur > 0) {
        const d = sdfRoundedBox(x + 0.5, y + 0.5 - shadowDy, fcx, fcy, fhw, fhh, effR);
        if (d < shadowBlur * 1.6) {
          const u = Math.max(0, d) / shadowBlur;
          const sa = shadowAlpha * Math.exp(-u * u * 1.75);
          r *= 1 - sa;
          g *= 1 - sa;
          b *= 1 - sa;
        }
      }

      if (opts.window_bar && frameBox.barH > 0) {
        const dCard = sdfRoundedBox(x + 0.5, y + 0.5, fcx, fcy, fhw, fhh, effR);
        if (dCard <= 0.6 && y < fy + frameBox.barH + 2) {
          const edgeA = Math.min(1, Math.max(0, 0.5 - dCard));
          r = r * (1 - edgeA) + 22 * edgeA;
          g = g * (1 - edgeA) + 25 * edgeA;
          b = b * (1 - edgeA) + 33 * edgeA;
        }
      }

      const off = (y * W + x) * 4;
      buf[off] = Math.min(255, Math.max(0, Math.round(r)));
      buf[off + 1] = Math.min(255, Math.max(0, Math.round(g)));
      buf[off + 2] = Math.min(255, Math.max(0, Math.round(b)));
      buf[off + 3] = 255;
    }
  }

  if (opts.window_bar && frameBox.barH >= 18) {
    const dotY = fy + frameBox.barH * 0.5;
    const dotR = Math.max(4.5, Math.min(6.5, frameBox.barH * 0.19));
    const dots = [
      [fx + 18, dotY, [255, 95, 87]],
      [fx + 18 + dotR * 3.1, dotY, [254, 188, 46]],
      [fx + 18 + dotR * 6.2, dotY, [40, 200, 64]],
    ];
    for (const [cx, cy, col] of dots) {
      const x0 = Math.max(0, Math.floor(cx - dotR - 2));
      const x1 = Math.min(W - 1, Math.ceil(cx + dotR + 2));
      const y0 = Math.max(0, Math.floor(cy - dotR - 2));
      const y1 = Math.min(H - 1, Math.ceil(cy + dotR + 2));
      for (let py = y0; py <= y1; py++) {
        for (let px = x0; px <= x1; px++) {
          const dist = Math.hypot(px + 0.5 - cx, py + 0.5 - cy) - dotR;
          if (dist < 1.0) {
            const a = Math.min(1, Math.max(0, 0.5 - dist));
            const off = (py * W + px) * 4;
            buf[off] = Math.round(buf[off] * (1 - a) + col[0] * a);
            buf[off + 1] = Math.round(buf[off + 1] * (1 - a) + col[1] * a);
            buf[off + 2] = Math.round(buf[off + 2] * (1 - a) + col[2] * a);
          }
        }
      }
    }
  }

  fs.writeFileSync(outFile, encodeRgbaPng(W, H, buf));
}

function renderRoundedMaskPng(outFile, W, H, topRadius, bottomRadius) {
  const buf = Buffer.alloc(W * H * 4);
  const cx = W * 0.5;
  const cy = H * 0.5;
  const hw = W * 0.5;
  const hh = H * 0.5;
  const tr = Math.min(Math.max(0, topRadius), hw, hh);
  const br = Math.min(Math.max(0, bottomRadius), hw, hh);

  for (let y = 0; y < H; y++) {
    const r = y < cy ? tr : br;
    for (let x = 0; x < W; x++) {
      const d = sdfRoundedBox(x + 0.5, y + 0.5, cx, cy, hw, hh, r);
      const lum = Math.min(255, Math.max(0, Math.round(255 * Math.min(1, Math.max(0, 0.5 - d)))));
      const off = (y * W + x) * 4;
      buf[off] = lum;
      buf[off + 1] = lum;
      buf[off + 2] = lum;
      buf[off + 3] = 255;
    }
  }
  fs.writeFileSync(outFile, encodeRgbaPng(W, H, buf));
}

function renderAnnotationOverlayPng(outFile, W, H, ann) {
  const buf = Buffer.alloc(W * H * 4);
  const kind = ann.kind || 'spotlight';
  const rx = Math.round(Math.max(0, Math.min(0.95, Number(ann.x ?? 0.25))) * W);
  const ry = Math.round(Math.max(0, Math.min(0.95, Number(ann.y ?? 0.25))) * H);
  const rw = Math.round(Math.max(0.05, Math.min(1.0, Number(ann.w ?? 0.4))) * W);
  const rh = Math.round(Math.max(0.05, Math.min(1.0, Number(ann.h ?? 0.3))) * H);
  const cx = rx + rw * 0.5;
  const cy = ry + rh * 0.5;
  const hw = rw * 0.5;
  const hh = rh * 0.5;
  const rad = Math.min(12, hw * 0.4, hh * 0.4);
  const strokeCol = parseHexColor(ann.color || '#60a5fa', [96, 165, 250, 255]);

  for (let y = 0; y < H; y++) {
    for (let x = 0; x < W; x++) {
      const d = sdfRoundedBox(x + 0.5, y + 0.5, cx, cy, hw, hh, rad);
      const off = (y * W + x) * 4;
      if (kind === 'spotlight') {
        // Smooth dim outside target box + crisp border ring
        if (Math.abs(d) <= 1.6) {
          const ba = Math.min(1, Math.max(0, 1.6 - Math.abs(d)));
          buf[off] = strokeCol[0];
          buf[off + 1] = strokeCol[1];
          buf[off + 2] = strokeCol[2];
          buf[off + 3] = Math.round(235 * ba);
        } else if (d > 0) {
          const dimA = Math.min(0.58, Math.max(0, d / 14.0) * 0.58);
          buf[off] = 6;
          buf[off + 1] = 9;
          buf[off + 2] = 15;
          buf[off + 3] = Math.round(255 * dimA);
        }
      } else if (kind === 'callout') {
        if (Math.abs(d) <= 1.8) {
          const ba = Math.min(1, Math.max(0, 1.8 - Math.abs(d)));
          buf[off] = strokeCol[0];
          buf[off + 1] = strokeCol[1];
          buf[off + 2] = strokeCol[2];
          buf[off + 3] = Math.round(245 * ba);
        } else if (d < 0) {
          buf[off] = strokeCol[0];
          buf[off + 1] = strokeCol[1];
          buf[off + 2] = strokeCol[2];
          buf[off + 3] = 24;
        }
      }
    }
  }
  fs.writeFileSync(outFile, encodeRgbaPng(W, H, buf));
}

// ---------------------------------------------------------------------------
// Keynote SVG Cards & Editorial Zero-Crop Covers (Adapted from `product-video` & `video-cover`)
// ---------------------------------------------------------------------------

function makeIntroSvg(W, H, opts = {}) {
  const eyebrow = escapeXml(opts.eyebrow || 'EMACS GFX · REEL STUDIO');
  const title = escapeXml(opts.title || 'Reel');
  const subtitle = escapeXml(opts.subtitle || '60 FPS GPU Screen Packaging & Multi-Track NLE');
  const footer = escapeXml(opts.footer || 'emacs-gfx/reel');
  const chips = Array.isArray(opts.chips) && opts.chips.length
    ? opts.chips.slice(0, 4)
    : ['Smooth Auto-Zoom', 'Multi-Track NLE', 'Voice Ducking', '60 FPS VideoToolbox'];
  const sx = W / 1920;
  const sy = H / 1080;
  const totalW = Math.round(1560 * sx);
  const gap = Math.round(20 * sx);
  const cw = Math.floor((totalW - gap * Math.max(0, chips.length - 1)) / Math.max(1, chips.length));
  const x0 = Math.round((W - totalW) * 0.5);
  const chipSvg = chips
    .map((c, i) => {
      const cx = x0 + i * (cw + gap);
      return `<rect x="${cx}" y="${Math.round(736 * sy)}" width="${cw}" height="${Math.round(64 * sy)}" rx="${Math.round(12 * sy)}" fill="#1e293b" fill-opacity="0.88" stroke="#60a5fa" stroke-opacity="0.34" stroke-width="1.5"/>`
        + `<text x="${Math.round(cx + cw * 0.5)}" y="${Math.round(776 * sy)}" text-anchor="middle" font-family="PragmataPro, LXGW WenKai, PingFang SC, sans-serif" font-size="${Math.round(20 * sy)}" font-weight="600" fill="#e2e8f0">${escapeXml(c)}</text>`;
    })
    .join('');
  const titleFs = Math.round((title.length <= 16 ? 104 : Math.max(64, (104 * 16) / title.length)) * sy);
  return `<svg xmlns="http://www.w3.org/2000/svg" width="${W}" height="${H}" viewBox="0 0 ${W} ${H}">
  <defs>
    <linearGradient id="bg" x1="0" y1="0" x2="1" y2="1"><stop offset="0%" stop-color="#0f172a"/><stop offset="55%" stop-color="#1e293b"/><stop offset="100%" stop-color="#090d16"/></linearGradient>
    <radialGradient id="g1" cx="0.28" cy="0.28" r="0.55"><stop offset="0%" stop-color="#3b82f6" stop-opacity="0.18"/><stop offset="100%" stop-color="#3b82f6" stop-opacity="0"/></radialGradient>
  </defs>
  <rect width="${W}" height="${H}" fill="url(#bg)"/>
  <rect width="${W}" height="${H}" fill="url(#g1)"/>
  <rect x="${Math.round(60 * sx)}" y="${Math.round(52 * sy)}" width="${Math.round(W - 120 * sx)}" height="${Math.round(H - 104 * sy)}" rx="${Math.round(24 * sy)}" fill="none" stroke="#60a5fa" stroke-opacity="0.18" stroke-width="1.5"/>
  <rect x="${Math.round(W * 0.5 - 230 * sx)}" y="${Math.round(212 * sy)}" width="${Math.round(460 * sx)}" height="${Math.round(44 * sy)}" rx="${Math.round(22 * sy)}" fill="#3b82f6" fill-opacity="0.14" stroke="#60a5fa" stroke-opacity="0.42" stroke-width="1.5"/>
  <text x="${Math.round(W * 0.5)}" y="${Math.round(241 * sy)}" text-anchor="middle" font-family="PragmataPro, Menlo, monospace" font-size="${Math.round(20 * sy)}" font-weight="600" letter-spacing="1.5" fill="#93c5fd">${eyebrow}</text>
  <text x="${Math.round(W * 0.5)}" y="${Math.round(438 * sy)}" text-anchor="middle" font-family="PragmataPro, LXGW WenKai, PingFang SC, sans-serif" font-size="${titleFs}" font-weight="700" fill="#f8fafc">${title}</text>
  <rect x="${Math.round(W * 0.5 - 92 * sx)}" y="${Math.round(496 * sy)}" width="${Math.round(184 * sx)}" height="${Math.round(4 * sy)}" rx="2" fill="#60a5fa" fill-opacity="0.85"/>
  <text x="${Math.round(W * 0.5)}" y="${Math.round(576 * sy)}" text-anchor="middle" font-family="LXGW WenKai, PingFang SC, sans-serif" font-size="${Math.round(34 * sy)}" font-weight="600" fill="#cbd5e1">${subtitle}</text>
  ${chipSvg}
  <text x="${Math.round(W * 0.5)}" y="${Math.round(944 * sy)}" text-anchor="middle" font-family="PragmataPro, Menlo, monospace" font-size="${Math.round(20 * sy)}" fill="#64748b">${footer}</text>
</svg>`;
}

function makeOutroSvg(W, H, opts = {}) {
  const eyebrow = escapeXml(opts.eyebrow || 'READY IN GNU EMACS 29.1+');
  const headline = escapeXml(opts.headline || 'Build & Edit Studio Demos Without Leaving Emacs');
  const cmd = escapeXml(opts.cmd || 'M-x reel');
  const cta = escapeXml(opts.cta || '60 FPS GPU Stage · Ripple Multi-Track NLE · VideoToolbox Export');
  const sx = W / 1920;
  const sy = H / 1080;
  return `<svg xmlns="http://www.w3.org/2000/svg" width="${W}" height="${H}" viewBox="0 0 ${W} ${H}">
  <defs>
    <linearGradient id="bg" x1="0" y1="0" x2="1" y2="1"><stop offset="0%" stop-color="#0f172a"/><stop offset="60%" stop-color="#1e1b4b"/><stop offset="100%" stop-color="#090d16"/></linearGradient>
  </defs>
  <rect width="${W}" height="${H}" fill="url(#bg)"/>
  <rect x="${Math.round(60 * sx)}" y="${Math.round(52 * sy)}" width="${Math.round(W - 120 * sx)}" height="${Math.round(H - 104 * sy)}" rx="${Math.round(24 * sy)}" fill="none" stroke="#818cf8" stroke-opacity="0.20" stroke-width="1.5"/>
  <text x="${Math.round(W * 0.5)}" y="${Math.round(220 * sy)}" text-anchor="middle" font-family="PragmataPro, Menlo, monospace" font-size="${Math.round(21 * sy)}" font-weight="600" letter-spacing="2" fill="#a5b4fc">${eyebrow}</text>
  <text x="${Math.round(W * 0.5)}" y="${Math.round(330 * sy)}" text-anchor="middle" font-family="LXGW WenKai, PingFang SC, sans-serif" font-size="${Math.round(46 * sy)}" font-weight="700" fill="#f8fafc">${headline}</text>
  <rect x="${Math.round(W * 0.5 - 520 * sx)}" y="${Math.round(416 * sy)}" width="${Math.round(1040 * sx)}" height="${Math.round(196 * sy)}" rx="${Math.round(18 * sy)}" fill="#090d16" fill-opacity="0.92" stroke="#6366f1" stroke-opacity="0.38" stroke-width="1.5"/>
  <circle cx="${Math.round(W * 0.5 - 482 * sx)}" cy="${Math.round(450 * sy)}" r="${Math.round(6.5 * sy)}" fill="#ff5f57"/>
  <circle cx="${Math.round(W * 0.5 - 458 * sx)}" cy="${Math.round(450 * sy)}" r="${Math.round(6.5 * sy)}" fill="#febc2e"/>
  <circle cx="${Math.round(W * 0.5 - 434 * sx)}" cy="${Math.round(450 * sy)}" r="${Math.round(6.5 * sy)}" fill="#28c840"/>
  <text x="${Math.round(W * 0.5)}" y="${Math.round(536 * sy)}" text-anchor="middle" font-family="PragmataPro, Menlo, monospace" font-size="${Math.round(36 * sy)}" font-weight="700" fill="#e2e8f0">${cmd}</text>
  <text x="${Math.round(W * 0.5)}" y="${Math.round(764 * sy)}" text-anchor="middle" font-family="LXGW WenKai, PingFang SC, sans-serif" font-size="${Math.round(28 * sy)}" font-weight="600" fill="#cbd5e1">${cta}</text>
</svg>`;
}

function makeEditorialCoverSvg(ratio, heroPngPath, opts = {}) {
  const b64 = fs.readFileSync(heroPngPath).toString('base64');
  const label = escapeXml(opts.badge || 'EMACS GFX · REEL');
  const titleRaw = String(opts.title || 'Reel');
  const title = escapeXml(titleRaw);
  const subLines = String(opts.subtitle || '产品级录屏包装与多轨非线性剪辑工作台')
    .split(/\r?\n|·/)
    .map((s) => s.trim())
    .filter(Boolean)
    .slice(0, 2);
  const foot = escapeXml(opts.foot || 'github.com/emacs-gfx/emacs-gfx');

  const titleUnits = Array.from(titleRaw).reduce(
    (acc, ch) => acc + (ch.charCodeAt(0) > 0x2e80 ? 1.05 : 0.58),
    0
  );

  if (ratio === '4x3') {
    const tSize = Math.max(38, Math.min(62, Math.floor(1220 / Math.max(1, titleUnits))));
    return `<svg xmlns="http://www.w3.org/2000/svg" width="1440" height="1080" viewBox="0 0 1440 1080">
  <rect width="1440" height="1080" fill="#F4F0E9"/>
  <rect x="80" y="72" width="12" height="12" fill="#4F46E5"/>
  <text x="106" y="84" font-family="PragmataPro, LXGW WenKai, PingFang SC, sans-serif" font-size="18" letter-spacing="2.2" fill="#6B6257">${label}</text>
  <text x="1360" y="84" text-anchor="end" font-family="PragmataPro, Menlo, monospace" font-size="16" fill="#6B6257">${foot}</text>
  <text x="76" y="164" font-family="PragmataPro, LXGW WenKai, PingFang SC, sans-serif" font-size="${tSize}" font-weight="600" fill="#17140F">${title}</text>
  <rect x="80" y="196" width="76" height="3" fill="#17140F"/>
  <text x="80" y="246" font-family="LXGW WenKai, PingFang SC, sans-serif" font-size="28" font-weight="600" fill="#2D2821">${escapeXml(subLines[0] || '')}</text>
  <text x="80" y="288" font-family="LXGW WenKai, PingFang SC, sans-serif" font-size="25" fill="#575046">${escapeXml(subLines[1] || '')}</text>
  <rect x="64" y="328" width="1312" height="696" fill="#182126" stroke="#17140F" stroke-width="2"/>
  <image href="data:image/png;base64,${b64}" x="66" y="330" width="1308" height="692" preserveAspectRatio="xMidYMid meet"/>
</svg>`;
  }

  const tSize = Math.max(40, Math.min(72, Math.floor(650 / Math.max(1, titleUnits))));
  return `<svg xmlns="http://www.w3.org/2000/svg" width="1920" height="1080" viewBox="0 0 1920 1080">
  <rect width="1920" height="1080" fill="#F4F0E9"/>
  <rect x="96" y="152" width="13" height="13" fill="#4F46E5"/>
  <text x="124" y="165" font-family="PragmataPro, LXGW WenKai, PingFang SC, sans-serif" font-size="20" letter-spacing="2.2" fill="#6B6257">${label}</text>
  <text x="92" y="278" font-family="PragmataPro, LXGW WenKai, PingFang SC, sans-serif" font-size="${tSize}" font-weight="600" fill="#17140F">${title}</text>
  <rect x="96" y="324" width="88" height="3.5" fill="#17140F"/>
  <text x="96" y="408" font-family="LXGW WenKai, PingFang SC, sans-serif" font-size="36" font-weight="600" fill="#1F1B16">${escapeXml(subLines[0] || '')}</text>
  <text x="96" y="468" font-family="LXGW WenKai, PingFang SC, sans-serif" font-size="32" fill="#4A4338">${escapeXml(subLines[1] || '')}</text>
  <text x="96" y="988" font-family="PragmataPro, Menlo, monospace" font-size="19" fill="#8A8175">${foot}</text>
  <rect x="812" y="186" width="1044" height="688" fill="#182126" stroke="#17140F" stroke-width="2"/>
  <image href="data:image/png;base64,${b64}" x="814" y="188" width="1040" height="684" preserveAspectRatio="xMidYMid meet"/>
</svg>`;
}

async function renderSvgToPng(svgText, outPng, width, height) {
  if (RSVG) {
    const svgFile = path.join(
      os.tmpdir(),
      `reel-svg-${process.pid}-${Date.now()}-${Math.random().toString(36).slice(2, 7)}.svg`
    );
    try {
      fs.writeFileSync(svgFile, svgText, 'utf8');
      const r = await runProc(RSVG, ['-w', String(width), '-h', String(height), '-o', outPng, svgFile]);
      if (r.code === 0 && fs.existsSync(outPng)) return true;
    } finally {
      try {
        fs.rmSync(svgFile, { force: true });
      } catch { /* ignore */ }
    }
  }
  return false;
}

// ---------------------------------------------------------------------------
// Native CoreText Overlay Helper (macOS Swift, cached binary) + Fallback Pill
// ---------------------------------------------------------------------------

const SWIFT_OVERLAY_SRC = `
import AppKit
import Foundation

struct Item: Decodable {
  let out: String
  let kind: String
  let width: Int
  let height: Int
  let primary: String
  let secondary: String?
  let badge: String?
  let style: String?
}

let specPath = CommandLine.arguments[1]
let data = try Data(contentsOf: URL(fileURLWithPath: specPath))
let items = try JSONDecoder().decode([Item].self, from: data)

func pickFont(_ size: CGFloat, bold: Bool, mono: Bool) -> NSFont {
  let candidates = mono
    ? ["PragmataPro", "SF Mono", "Menlo"]
    : ["PingFang SC", "LXGW WenKai", "SF Pro Display", "Helvetica Neue"]
  for name in candidates {
    if let f = NSFont(name: name, size: size) {
      return bold ? NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) : f
    }
  }
  return mono
    ? NSFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .medium)
    : NSFont.systemFont(ofSize: size, weight: bold ? .bold : .medium)
}

for item in items {
  let w = max(32, item.width)
  let h = max(24, item.height)
  guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32
  ) else { continue }

  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  NSColor.clear.setFill()
  NSRect(x: 0, y: 0, width: w, height: h).fill()

  let para = NSMutableParagraphStyle()
  para.alignment = (item.kind == "cover" || item.kind == "pill") ? .left : .center
  para.lineBreakMode = .byTruncatingTail

  if item.kind == "hud" {
    let fnt = pickFont(CGFloat(h) * 0.42, bold: true, mono: true)
    let attrs: [NSAttributedString.Key: Any] = [
      .font: fnt,
      .foregroundColor: NSColor(calibratedWhite: 0.98, alpha: 1.0),
      .paragraphStyle: para
    ]
    let str = NSAttributedString(string: item.primary, attributes: attrs)
    let sz = str.size()
    let pw = min(CGFloat(w - 8), max(CGFloat(h) * 1.5, sz.width + 28))
    let ph = CGFloat(h - 6)
    let px: CGFloat = 4
    let py = (CGFloat(h) - ph) * 0.5
    let path = NSBezierPath(roundedRect: NSRect(x: px, y: py, width: pw, height: ph),
                            xRadius: 10, yRadius: 10)
    NSColor(calibratedRed: 0.07, green: 0.09, blue: 0.14, alpha: 0.88).setFill()
    path.fill()
    NSColor(calibratedWhite: 1.0, alpha: 0.24).setStroke()
    path.lineWidth = 1.2
    path.stroke()
    str.draw(in: NSRect(x: px + 10, y: py + (ph - sz.height) * 0.5 - 1, width: pw - 20, height: sz.height + 4))
  } else if item.kind == "pill" {
    let fnt = pickFont(CGFloat(h) * 0.42, bold: true, mono: false)
    let attrs: [NSAttributedString.Key: Any] = [
      .font: fnt,
      .foregroundColor: NSColor(calibratedWhite: 0.94, alpha: 1.0),
      .paragraphStyle: para
    ]
    let str = NSAttributedString(string: item.primary, attributes: attrs)
    let sz = str.size()
    let pw = min(CGFloat(w - 6), sz.width + 36)
    let ph = CGFloat(h - 4)
    let path = NSBezierPath(roundedRect: NSRect(x: 2, y: 2, width: pw, height: ph), xRadius: 9, yRadius: 9)
    NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.15, alpha: 0.88).setFill()
    path.fill()
    NSColor(calibratedRed: 0.38, green: 0.65, blue: 0.98, alpha: 0.42).setStroke()
    path.lineWidth = 1.2
    path.stroke()
    let dot = NSBezierPath(ovalIn: NSRect(x: 13, y: CGFloat(h) * 0.5 - 3.5, width: 7, height: 7))
    NSColor(calibratedRed: 0.38, green: 0.65, blue: 0.98, alpha: 1.0).setFill()
    dot.fill()
    str.draw(in: NSRect(x: 26, y: (CGFloat(h) - sz.height) * 0.5 - 1, width: pw - 34, height: sz.height + 4))
  } else if item.kind == "caption" {
    let stMode = item.style ?? "glass"
    let hasSub = !(item.secondary ?? "").isEmpty
    let f1 = pickFont(hasSub ? CGFloat(h) * 0.31 : CGFloat(h) * 0.38, bold: true, mono: false)
    let f2 = pickFont(CGFloat(h) * 0.23, bold: false, mono: false)
    let shadow = NSShadow()
    shadow.shadowBlurRadius = stMode == "clean" ? 8 : 3
    shadow.shadowOffset = NSSize(width: 0, height: -1.5)
    shadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.85)
    let mainCol = stMode == "broadcast"
      ? NSColor(calibratedRed: 0.99, green: 0.88, blue: 0.28, alpha: 1.0)
      : NSColor.white
    let a1: [NSAttributedString.Key: Any] = [.font: f1, .foregroundColor: mainCol, .paragraphStyle: para, .shadow: shadow]
    let a2: [NSAttributedString.Key: Any] = [.font: f2, .foregroundColor: NSColor(calibratedWhite: 0.86, alpha: 1.0), .paragraphStyle: para, .shadow: shadow]
    let s1 = NSAttributedString(string: item.primary, attributes: a1)
    let s2 = NSAttributedString(string: item.secondary ?? "", attributes: a2)
    let sz1 = s1.size()
    let sz2 = hasSub ? s2.size() : .zero
    let pw = stMode == "banner" ? CGFloat(w - 64) : min(CGFloat(w - 24), max(sz1.width, sz2.width) + 36)
    let ph = min(CGFloat(h - 4), sz1.height + (hasSub ? sz2.height + 6 : 0) + 16)
    let px = (CGFloat(w) - pw) * 0.5
    let py = (CGFloat(h) - ph) * 0.5
    if stMode != "clean" {
      let path = NSBezierPath(roundedRect: NSRect(x: px, y: py, width: pw, height: ph),
                              xRadius: stMode == "banner" ? 6 : 10, yRadius: stMode == "banner" ? 6 : 10)
      NSColor(calibratedRed: 0.05, green: 0.07, blue: 0.11, alpha: stMode == "banner" ? 0.88 : 0.80).setFill()
      path.fill()
      NSColor(calibratedWhite: 1.0, alpha: 0.15).setStroke()
      path.lineWidth = 1.0
      path.stroke()
    }
    if hasSub {
      s1.draw(in: NSRect(x: px + 14, y: py + ph - sz1.height - 7, width: pw - 28, height: sz1.height + 3))
      s2.draw(in: NSRect(x: px + 14, y: py + 6, width: pw - 28, height: sz2.height + 3))
    } else {
      s1.draw(in: NSRect(x: px + 14, y: py + (ph - sz1.height) * 0.5 - 1, width: pw - 28, height: sz1.height + 3))
    }
  } else if item.kind == "cover" {
    if let bdg = item.badge, !bdg.isEmpty {
      let bf = pickFont(CGFloat(h) * 0.030, bold: true, mono: true)
      let ba: [NSAttributedString.Key: Any] = [.font: bf, .foregroundColor: NSColor(calibratedRed: 0.58, green: 0.77, blue: 0.99, alpha: 1.0)]
      let bs = NSAttributedString(string: bdg, attributes: ba)
      let bsz = bs.size()
      let bRect = NSRect(x: CGFloat(w) * 0.065, y: CGFloat(h) - CGFloat(h) * 0.135, width: bsz.width + 24, height: bsz.height + 10)
      let bp = NSBezierPath(roundedRect: bRect, xRadius: 8, yRadius: 8)
      NSColor(calibratedRed: 0.15, green: 0.28, blue: 0.52, alpha: 0.45).setFill()
      bp.fill()
      bs.draw(at: NSPoint(x: bRect.minX + 12, y: bRect.minY + 5))
    }
    let tf = pickFont(CGFloat(h) * 0.058, bold: true, mono: false)
    let sf = pickFont(CGFloat(h) * 0.030, bold: false, mono: false)
    let shadow = NSShadow()
    shadow.shadowBlurRadius = 12
    shadow.shadowOffset = NSSize(width: 0, height: -3)
    shadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.55)
    let ta: [NSAttributedString.Key: Any] = [.font: tf, .foregroundColor: NSColor.white, .paragraphStyle: para, .shadow: shadow]
    let sa: [NSAttributedString.Key: Any] = [.font: sf, .foregroundColor: NSColor(calibratedWhite: 0.82, alpha: 1.0), .paragraphStyle: para]
    let ts = NSAttributedString(string: item.primary, attributes: ta)
    let ss = NSAttributedString(string: item.secondary ?? "", attributes: sa)
    ts.draw(in: NSRect(x: CGFloat(w) * 0.065, y: CGFloat(h) - CGFloat(h) * 0.245, width: CGFloat(w) * 0.87, height: CGFloat(h) * 0.09))
    if !(item.secondary ?? "").isEmpty {
      ss.draw(in: NSRect(x: CGFloat(w) * 0.065, y: CGFloat(h) - CGFloat(h) * 0.30, width: CGFloat(w) * 0.87, height: CGFloat(h) * 0.055))
    }
  } else if item.kind == "card" {
    let bg = NSGradient(starting: NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 1.0),
                        ending: NSColor(calibratedRed: 0.12, green: 0.15, blue: 0.24, alpha: 1.0))
    bg?.draw(in: NSRect(x: 0, y: 0, width: w, height: h), angle: -35)
    if let bdg = item.badge, !bdg.isEmpty {
      let bf = pickFont(CGFloat(h) * 0.026, bold: true, mono: true)
      let ba: [NSAttributedString.Key: Any] = [.font: bf, .foregroundColor: NSColor(calibratedRed: 0.58, green: 0.77, blue: 0.99, alpha: 1.0), .paragraphStyle: para]
      NSAttributedString(string: bdg, attributes: ba).draw(in: NSRect(x: 60, y: CGFloat(h) * 0.72, width: CGFloat(w - 120), height: 40))
    }
    let tf = pickFont(CGFloat(h) * 0.072, bold: true, mono: false)
    let sf = pickFont(CGFloat(h) * 0.032, bold: false, mono: false)
    let ta: [NSAttributedString.Key: Any] = [.font: tf, .foregroundColor: NSColor.white, .paragraphStyle: para]
    let sa: [NSAttributedString.Key: Any] = [.font: sf, .foregroundColor: NSColor(calibratedWhite: 0.80, alpha: 1.0), .paragraphStyle: para]
    NSAttributedString(string: item.primary, attributes: ta).draw(in: NSRect(x: 60, y: CGFloat(h) * 0.48, width: CGFloat(w - 120), height: CGFloat(h) * 0.14))
    NSAttributedString(string: item.secondary ?? "", attributes: sa).draw(in: NSRect(x: 60, y: CGFloat(h) * 0.36, width: CGFloat(w - 120), height: CGFloat(h) * 0.08))
  }
  NSGraphicsContext.restoreGraphicsState()
  if let png = rep.representation(using: .png, properties: [:]) {
    try png.write(to: URL(fileURLWithPath: item.out))
  }
}
`;

let overlayBinChecked = false;
let overlayBinPath = null;

async function ensureOverlayHelper() {
  if (overlayBinChecked) return overlayBinPath;
  overlayBinChecked = true;
  if (!SWIFTC) return null;
  const binDir = ensureDir(path.join(cacheRoot, 'bin'));
  const srcHash = crypto.createHash('sha1').update(SWIFT_OVERLAY_SRC).digest('hex').slice(0, 10);
  const binFile = path.join(binDir, `overlay-gen-${srcHash}`);
  if (fs.existsSync(binFile)) {
    overlayBinPath = binFile;
    return binFile;
  }
  const srcFile = path.join(binDir, `overlay-gen-${srcHash}.swift`);
  fs.writeFileSync(srcFile, SWIFT_OVERLAY_SRC, 'utf8');
  const res = await runProc(SWIFTC, ['-O', srcFile, '-o', binFile]);
  if (res.code === 0 && fs.existsSync(binFile)) {
    overlayBinPath = binFile;
    return binFile;
  }
  return null;
}

function renderFallbackPillPng(outFile, W, H) {
  const buf = Buffer.alloc(W * H * 4);
  const pw = Math.round(W * 0.52);
  const ph = Math.round(H * 0.72);
  const cx = W * 0.5;
  const cy = H * 0.5;
  for (let y = 0; y < H; y++) {
    for (let x = 0; x < W; x++) {
      const d = sdfRoundedBox(x + 0.5, y + 0.5, cx, cy, pw * 0.5, ph * 0.5, 9);
      if (d < 0.8) {
        const a = Math.round(205 * Math.min(1, Math.max(0, 0.5 - d)));
        const off = (y * W + x) * 4;
        buf[off] = 16;
        buf[off + 1] = 20;
        buf[off + 2] = 30;
        buf[off + 3] = a;
      }
    }
  }
  fs.writeFileSync(outFile, encodeRgbaPng(W, H, buf));
}

async function renderTextOverlays(items, scratchDir) {
  if (!items.length) return;
  const helper = await ensureOverlayHelper();
  if (helper) {
    const specFile = path.join(scratchDir, 'overlays.json');
    fs.writeFileSync(specFile, JSON.stringify(items), 'utf8');
    const res = await runProc(helper, [specFile]);
    if (res.code === 0) return;
  }
  for (const it of items) {
    renderFallbackPillPng(it.out, it.width, it.height);
  }
}

async function renderCardPng(kind, outPng, W, H, opts = {}, scratchDir) {
  const svg = kind === 'outro' ? makeOutroSvg(W, H, opts) : makeIntroSvg(W, H, opts);
  const ok = await renderSvgToPng(svg, outPng, W, H);
  if (ok) return outPng;
  await renderTextOverlays(
    [
      {
        out: outPng,
        kind: 'card',
        width: W,
        height: H,
        primary: String(kind === 'outro' ? opts.headline || 'M-x reel' : opts.title || 'Reel'),
        secondary: String(kind === 'outro' ? opts.cmd || opts.cta || '' : opts.subtitle || ''),
        badge: String(opts.eyebrow || 'EMACS GFX · REEL'),
      },
    ],
    scratchDir
  );
  return outPng;
}

// ---------------------------------------------------------------------------
// Media Analysis: Probe, 144-Frame HiDPI Filmstrip, 128-Bin Waveform & Phrases
// ---------------------------------------------------------------------------

function analyzePcmEnvelope(pcm, duration, binsCount = 128, minSilenceSec = 0.42) {
  const waveform = new Array(binsCount).fill(0.06);
  const silences = [];
  const phrases = [];
  if (!pcm || pcm.length < 4) {
    return { waveform, silences, phrases };
  }
  const totalSamples = Math.floor(pcm.length / 2);
  if (totalSamples <= 0) return { waveform, silences, phrases };

  const samplesPerBin = Math.max(1, Math.floor(totalSamples / binsCount));
  let globalPeak = 1100;
  const rawPeaks = new Float32Array(binsCount);
  for (let b = 0; b < binsCount; b++) {
    const s0 = b * samplesPerBin;
    const s1 = Math.min(totalSamples, s0 + samplesPerBin);
    let sumSq = 0;
    let peak = 0;
    for (let i = s0; i < s1; i++) {
      const v = Math.abs(pcm.readInt16LE(i * 2));
      if (v > peak) peak = v;
      sumSq += v * v;
    }
    const rms = Math.sqrt(sumSq / Math.max(1, s1 - s0));
    const val = rms * 0.65 + peak * 0.35;
    rawPeaks[b] = val;
    if (val > globalPeak) globalPeak = val;
  }
  for (let b = 0; b < binsCount; b++) {
    waveform[b] = Math.round(Math.min(1.0, Math.max(0.05, rawPeaks[b] / globalPeak)) * 1000) / 1000;
  }

  const winSamples = 200; // 50ms @ 4000 Hz
  const silenceThresh = globalPeak * 0.085;
  let silStart = null;
  const totalWins = Math.floor(totalSamples / winSamples);
  for (let w = 0; w < totalWins; w++) {
    let sum = 0;
    const base = w * winSamples;
    for (let k = 0; k < winSamples; k++) {
      const v = pcm.readInt16LE((base + k) * 2);
      sum += v * v;
    }
    const rms = Math.sqrt(sum / winSamples);
    const tSec = (base / totalSamples) * duration;
    if (rms < silenceThresh) {
      if (silStart === null) silStart = tSec;
    } else if (silStart !== null) {
      if (tSec - silStart >= minSilenceSec) {
        silences.push({
          start: Math.round(silStart * 100) / 100,
          end: Math.round(tSec * 100) / 100,
        });
      }
      silStart = null;
    }
  }
  if (silStart !== null && duration - silStart >= minSilenceSec) {
    silences.push({
      start: Math.round(silStart * 100) / 100,
      end: Math.round(duration * 100) / 100,
    });
  }

  // Derive active speech/sound phrase segments from complement of silences
  let cur = 0.0;
  for (const s of silences) {
    if (s.start - cur >= 0.45) {
      phrases.push({
        start: Math.round(cur * 100) / 100,
        end: Math.round(s.start * 100) / 100,
      });
    }
    cur = s.end;
  }
  if (duration - cur >= 0.45) {
    phrases.push({
      start: Math.round(cur * 100) / 100,
      end: Math.round(duration * 100) / 100,
    });
  }
  return { waveform, silences, phrases };
}

async function analyzeAndExtract(videoFile, opts = {}) {
  const absFile = path.resolve(videoFile);
  if (!fs.existsSync(absFile)) {
    throw new Error(`Media file not found: ${absFile}`);
  }
  const stat = fs.statSync(absFile);
  const fileKey = crypto
    .createHash('sha1')
    .update(`v2:${absFile}:${stat.size}:${Math.floor(stat.mtimeMs)}`)
    .digest('hex')
    .slice(0, 16);
  const mediaCacheDir = ensureDir(path.join(cacheRoot, 'media', fileKey));
  const metaJson = path.join(mediaCacheDir, 'analysis.json');

  if (!opts.force && fs.existsSync(metaJson)) {
    try {
      const cached = JSON.parse(fs.readFileSync(metaJson, 'utf8'));
      if (
        Array.isArray(cached.frames) &&
        cached.frames.length > 0 &&
        fs.existsSync(cached.frames[0])
      ) {
        return cached;
      }
    } catch {
      // regenerate
    }
  }

  const probeRes = await runProc(FFPROBE, [
    '-v', 'quiet',
    '-print_format', 'json',
    '-show_format',
    '-show_streams',
    absFile,
  ]);
  if (probeRes.code !== 0) {
    throw new Error(`ffprobe failed: ${probeRes.stderr.slice(0, 240)}`);
  }
  const info = JSON.parse(probeRes.stdout.toString('utf8') || '{}');
  const streams = Array.isArray(info.streams) ? info.streams : [];
  const vStream = streams.find((s) => s.codec_type === 'video') || {};
  const aStream = streams.find((s) => s.codec_type === 'audio');
  const width = Number(vStream.width || 1280);
  const height = Number(vStream.height || 720);
  let fps = 30;
  if (typeof vStream.r_frame_rate === 'string' && vStream.r_frame_rate.includes('/')) {
    const [n, d] = vStream.r_frame_rate.split('/').map(Number);
    if (n > 0 && d > 0) fps = Math.min(120, Math.max(1, Math.round((n / d) * 100) / 100));
  }
  const duration = Math.max(
    0.5,
    Number(info.format?.duration || vStream.duration || 10.0)
  );

  // Extract crisp 960px filmstrip proxy frames (up to 144 frames) & 4kHz PCM in parallel
  const frameCount = Math.min(144, Math.max(20, Math.round(duration * 5)));
  const extractFps = (frameCount / duration).toFixed(4);
  const framePattern = path.join(mediaCacheDir, 'frame_%04d.jpg');

  const frameJob = runProc(FFMPEG, [
    '-y', '-hide_banner', '-loglevel', 'error',
    '-i', absFile,
    '-vf', `fps=${extractFps},scale=960:-2`,
    '-q:v', '3',
    framePattern,
  ]);

  const audioJob = aStream
    ? runProc(FFMPEG, [
        '-hide_banner', '-loglevel', 'error',
        '-i', absFile,
        '-vn', '-ac', '1', '-ar', '4000', '-f', 's16le', 'pipe:1',
      ])
    : Promise.resolve(null);

  const [, audioRes] = await Promise.all([frameJob, audioJob]);

  const frames = fs
    .readdirSync(mediaCacheDir)
    .filter((f) => /^frame_\d+\.jpg$/.test(f))
    .sort()
    .map((f) => path.join(mediaCacheDir, f));

  const envData = audioRes && audioRes.code === 0
    ? analyzePcmEnvelope(audioRes.stdout, duration, 128, Number(opts.min_silence_sec ?? 0.42))
    : { waveform: new Array(128).fill(0.05), silences: [], phrases: [] };

  // Detect optional sidecar subtitle file next to video
  const baseNoExt = absFile.slice(0, absFile.length - path.extname(absFile).length);
  let sidecarSub = '';
  for (const ext of ['.srt', '.vtt']) {
    if (fs.existsSync(baseNoExt + ext)) {
      sidecarSub = baseNoExt + ext;
      break;
    }
  }

  const sidecarTelemetry = fs.existsSync(telemetrySidecarPath(absFile))
    ? telemetrySidecarPath(absFile)
    : '';

  const result = {
    id: `asset-${fileKey.slice(0, 8)}`,
    file: absFile,
    title: path.basename(absFile, path.extname(absFile)),
    width,
    height,
    fps,
    codec: vStream.codec_name || 'h264',
    audio_codec: aStream?.codec_name || '',
    duration: Math.round(duration * 100) / 100,
    has_audio: Boolean(aStream),
    size_bytes: stat.size,
    sidecar_subtitle: sidecarSub,
    telemetry_file: sidecarTelemetry,
    frames,
    waveform: envData.waveform,
    silences: envData.silences,
    phrases: envData.phrases,
  };
  fs.writeFileSync(metaJson, JSON.stringify(result, null, 2), 'utf8');
  return result;
}

async function probeAudioFile(audioFile) {
  const absFile = path.resolve(audioFile);
  if (!fs.existsSync(absFile)) {
    throw new Error(`Audio file not found: ${absFile}`);
  }
  const stat = fs.statSync(absFile);
  const key = crypto
    .createHash('sha1')
    .update(`aud:${absFile}:${stat.size}:${Math.floor(stat.mtimeMs)}`)
    .digest('hex')
    .slice(0, 16);
  const dir = ensureDir(path.join(cacheRoot, 'audio', key));
  const metaJson = path.join(dir, 'audio.json');
  if (fs.existsSync(metaJson)) {
    try {
      return JSON.parse(fs.readFileSync(metaJson, 'utf8'));
    } catch { /* regenerate */ }
  }
  const pr = await runProc(FFPROBE, [
    '-v', 'quiet', '-print_format', 'json', '-show_format', absFile,
  ]);
  if (pr.code !== 0) throw new Error(`ffprobe audio failed: ${pr.stderr.slice(0, 200)}`);
  const info = JSON.parse(pr.stdout.toString('utf8') || '{}');
  const duration = Math.max(0.5, Number(info.format?.duration || 10.0));
  const pcmRes = await runProc(FFMPEG, [
    '-hide_banner', '-loglevel', 'error',
    '-i', absFile, '-vn', '-ac', '1', '-ar', '4000', '-f', 's16le', 'pipe:1',
  ]);
  const envData = pcmRes.code === 0
    ? analyzePcmEnvelope(pcmRes.stdout, duration, 128, 0.5)
    : { waveform: new Array(128).fill(0.25) };
  const res = {
    file: absFile,
    title: path.basename(absFile, path.extname(absFile)),
    duration: Math.round(duration * 100) / 100,
    size_bytes: stat.size,
    waveform: envData.waveform,
  };
  fs.writeFileSync(metaJson, JSON.stringify(res, null, 2), 'utf8');
  return res;
}

async function extractExactFrame(params = {}) {
  return frameEngine.decodeFrame(params);
}

// ---------------------------------------------------------------------------
// Subtitle Parsing (`.srt` / `.vtt`), Writing & Smart Auto-Captioning
// ---------------------------------------------------------------------------

function parseSubtitlesText(text) {
  const clean = String(text || '').replace(/\r\n/g, '\n').replace(/^\uFEFF/, '');
  const blocks = clean.split(/\n{2,}/);
  const items = [];
  const timeRe =
    /(\d{1,2}:)?(\d{2}):(\d{2})[,.](\d{3})\s*-->\s*(\d{1,2}:)?(\d{2}):(\d{2})[,.](\d{3})/;
  const toSec = (h, m, s, ms) =>
    (h ? parseInt(h, 10) * 3600 : 0) + parseInt(m, 10) * 60 + parseInt(s, 10) + parseInt(ms, 10) / 1000;

  for (const blk of blocks) {
    const lines = blk
      .split('\n')
      .map((l) => l.trim())
      .filter((l) => l && l !== 'WEBVTT');
    if (!lines.length) continue;
    let tIdx = -1;
    let m = null;
    for (let i = 0; i < Math.min(3, lines.length); i++) {
      m = lines[i].match(timeRe);
      if (m) {
        tIdx = i;
        break;
      }
    }
    if (tIdx < 0 || !m) continue;
    const start = Math.round(toSec(m[1], m[2], m[3], m[4]) * 100) / 100;
    const end = Math.round(toSec(m[5], m[6], m[7], m[8]) * 100) / 100;
    const textLines = lines
      .slice(tIdx + 1)
      .map((l) => l.replace(/<[^>]+>/g, '').replace(/\{\\[^}]+\}/g, '').trim())
      .filter(Boolean);
    if (!textLines.length || end <= start + 0.05) continue;
    items.push({
      start,
      end,
      primary: textLines[0],
      secondary: textLines.slice(1).join(' '),
    });
  }
  return items;
}

function parseSubtitleFile(params = {}) {
  const abs = path.resolve(params.file || '');
  if (!fs.existsSync(abs)) throw new Error(`Subtitle file not found: ${abs}`);
  const items = parseSubtitlesText(fs.readFileSync(abs, 'utf8'));
  return { file: abs, count: items.length, captions: items };
}

function writeSubtitleFile(params = {}) {
  const abs = path.resolve(params.file || path.join(HOME, 'Movies', 'Reel', 'captions.srt'));
  ensureDir(path.dirname(abs));
  const caps = Array.isArray(params.captions) ? params.captions : [];
  const body = caps
    .filter((c) => c && String(c.primary || '').trim())
    .map((c, idx) => {
      const l1 = String(c.primary || '').trim();
      const l2 = String(c.secondary || '').trim();
      return `${idx + 1}\n${formatSrtTime(c.start)} --> ${formatSrtTime(c.end)}\n${l2 ? `${l1}\n${l2}` : l1}\n`;
    })
    .join('\n');
  fs.writeFileSync(abs, body, 'utf8');
  return { file: abs, count: caps.length };
}

async function autoGenerateCaptions(params = {}) {
  const srcFile = params.source_file ? path.resolve(params.source_file) : '';
  if (srcFile && fs.existsSync(srcFile)) {
    const base = srcFile.slice(0, srcFile.length - path.extname(srcFile).length);
    for (const ext of ['.srt', '.vtt']) {
      if (fs.existsSync(base + ext)) {
        const parsed = parseSubtitleFile({ file: base + ext });
        if (parsed.captions.length > 0) {
          return { source: 'sidecar', file: base + ext, captions: parsed.captions };
        }
      }
    }
  }

  // Build rhythm-aligned caption segments across laid-out timeline clips & voice phrases
  const outDur = Math.max(1.0, Number(params.out_duration || 10.0));
  const clips = Array.isArray(params.clips) && params.clips.length
    ? params.clips
    : [{ start: 0, end: outDur, label: params.title || 'Scene 1' }];

  const generated = [];
  for (let i = 0; i < clips.length; i++) {
    const c = clips[i];
    const cs = Number(c.start ?? 0);
    const ce = Number(c.end ?? cs + 2.5);
    if (ce - cs < 0.5) continue;
    const span = ce - cs;
    const chunks = Math.max(1, Math.min(3, Math.round(span / 3.6)));
    const step = span / chunks;
    for (let k = 0; k < chunks; k++) {
      const s = Math.round((cs + k * step + 0.12) * 100) / 100;
      const e = Math.round(Math.min(ce - 0.08, cs + (k + 1) * step - 0.12) * 100) / 100;
      if (e - s >= 0.45) {
        const lbl = c.label || `镜头 ${i + 1}`;
        generated.push({
          start: s,
          end: e,
          primary: chunks > 1 ? `${lbl} · 要点 ${k + 1}` : `${lbl} · 核心演示`,
          secondary: `Scene ${i + 1}.${k + 1} · ${formatMmSs(s, true)} - ${formatMmSs(e, true)}`,
        });
      }
    }
  }
  return { source: 'rhythm', count: generated.length, captions: generated };
}

// ---------------------------------------------------------------------------
// Built-in Multi-Asset Showcase Media & Procedural BGM Generator (`ensure_demo`)
// ---------------------------------------------------------------------------

async function ensureDemoBgm() {
  const demoDir = ensureDir(path.join(cacheRoot, 'demo'));
  const bgmWav = path.join(demoDir, 'reel-ambient-bgm.wav');
  if (!fs.existsSync(bgmWav) || fs.statSync(bgmWav).size < 4096) {
    // Warm, calm Cmaj9 instrumental pad (zero vocals, ideal for sidechain ducking)
    const exprL = '0.13*sin(2*PI*130.81*t)+0.10*sin(2*PI*196.00*t)+0.08*sin(2*PI*246.94*t)+0.07*sin(2*PI*293.66*t)*(0.65+0.35*sin(2*PI*0.25*t))';
    const exprR = '0.13*sin(2*PI*130.81*t+0.3)+0.10*sin(2*PI*164.81*t)+0.08*sin(2*PI*246.94*t+0.5)+0.07*sin(2*PI*329.63*t)*(0.65+0.35*cos(2*PI*0.25*t))';
    await runProc(FFMPEG, [
      '-y', '-hide_banner', '-loglevel', 'error',
      '-f', 'lavfi',
      '-i', `aevalsrc='${exprL}|${exprR}':s=44100:d=16.0`,
      '-af', 'lowpass=f=1800,afade=t=in:st=0:d=1.2,afade=t=out:st=14.5:d=1.5',
      '-c:a', 'pcm_s16le',
      bgmWav,
    ]);
  }
  return probeAudioFile(bgmWav);
}

async function ensureDemoMedia() {
  const demoDir = ensureDir(path.join(cacheRoot, 'demo'));
  const demoMp4 = path.join(demoDir, 'reel-showcase.mp4');
  const brollMp4 = path.join(demoDir, 'reel-broll-metrics.mp4');
  const enc = hasVideoToolbox()
    ? ['-c:v', 'h264_videotoolbox', '-b:v', '3500k']
    : ['-c:v', 'libx264', '-preset', 'ultrafast', '-crf', '21'];

  if (!fs.existsSync(demoMp4) || fs.statSync(demoMp4).size < 4096) {
    const baseVf = [
      'drawbox=x=0:y=0:w=220:h=720:color=#161b22:t=fill',
      'drawbox=x=220:y=0:w=1060:h=46:color=#1c2128:t=fill',
      'drawbox=x=256:y=82:w=460:h=260:color=#21262d:t=fill',
      'drawbox=x=744:y=82:w=492:h=260:color=#1f2937:t=fill',
      'drawbox=x=256:y=372:w=980:h=296:color=#161b22:t=fill',
      'drawbox=x=276:y=424:w=940:h=36:color=#2563eb@0.35:t=fill',
      'drawbox=x=276:y=476:w=940:h=36:color=#38bdf8@0.25:t=fill',
      'drawbox=x=276:y=528:w=940:h=36:color=#818cf8@0.28:t=fill',
    ].join(',');
    const fc = [
      `[0:v]${baseVf}[bg]`,
      `[bg][1:v]overlay=x='280+380*(0.5+0.5*sin(t*1.35))':y='116+120*(0.5+0.5*cos(t*0.95))':shortest=1[s1]`,
      `[s1][2:v]overlay=x='276+920*(t/10.0)':y=414:shortest=1[vout]`,
    ].join(';');
    const af =
      "aevalsrc='if(between(t,4.0,5.3),0,0.22*sin(2*PI*330*t)*(0.55+0.45*sin(2*PI*2.5*t))+0.12*sin(2*PI*495*t))':s=44100:d=10.0";
    const gen = await runProc(FFMPEG, [
      '-y', '-hide_banner', '-loglevel', 'error',
      '-f', 'lavfi', '-i', 'color=c=#0d1117:s=1280x720:r=30:d=10.0',
      '-f', 'lavfi', '-i', 'color=c=#3b82f6@0.85:s=180x96:r=30:d=10.0',
      '-f', 'lavfi', '-i', 'color=c=#60a5fa:s=6x170:r=30:d=10.0',
      '-f', 'lavfi', '-i', af,
      '-filter_complex', fc,
      '-map', '[vout]', '-map', '3:a',
      ...enc, '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-b:a', '128k', '-shortest',
      demoMp4,
    ]);
    if (gen.code !== 0) {
      throw new Error(`Demo video generation failed: ${gen.stderr.slice(0, 300)}`);
    }
  }

  if (!fs.existsSync(brollMp4) || fs.statSync(brollMp4).size < 4096) {
    const bVf = [
      'drawbox=x=0:y=0:w=1280:h=48:color=#1e1b4b:t=fill',
      'drawbox=x=48:y=88:w=560:h=560:color=#111827:t=fill',
      'drawbox=x=652:y=88:w=580:h=268:color=#1e293b:t=fill',
      'drawbox=x=652:y=380:w=580:h=268:color=#172554:t=fill',
    ].join(',');
    const bFc = `[0:v]${bVf}[bg];[bg][1:v]overlay=x='680+320*(0.5+0.5*cos(t*1.8))':y='132+110*(0.5+0.5*sin(t*1.4))':shortest=1[vout]`;
    const bAf = "aevalsrc='0.18*sin(2*PI*392*t)*(0.5+0.5*sin(2*PI*3.0*t))':s=44100:d=5.0";
    await runProc(FFMPEG, [
      '-y', '-hide_banner', '-loglevel', 'error',
      '-f', 'lavfi', '-i', 'color=c=#090d16:s=1280x720:r=30:d=5.0',
      '-f', 'lavfi', '-i', 'color=c=#818cf8@0.88:s=210x104:r=30:d=5.0',
      '-f', 'lavfi', '-i', bAf,
      '-filter_complex', bFc,
      '-map', '[vout]', '-map', '2:a',
      ...enc, '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-b:a', '128k', '-shortest',
      brollMp4,
    ]);
  }

  const [primary, broll, bgm] = await Promise.all([
    analyzeAndExtract(demoMp4),
    fs.existsSync(brollMp4) ? analyzeAndExtract(brollMp4) : Promise.resolve(null),
    ensureDemoBgm(),
  ]);
  return { ...primary, broll, demo_bgm: bgm };
}

// ---------------------------------------------------------------------------
// Atomic Project Persistence (`save_project`, `load_project`, `list_projects`)
// ---------------------------------------------------------------------------

function projectsDir() {
  return ensureDir(path.join(stateDir, 'projects'), 0o700);
}

function slugifyProject(name) {
  return (
    String(name || 'reel-project')
      .trim()
      .replace(/[^\w\u4e00-\u9fa5.-]+/g, '-')
      .replace(/^-+|-+$/g, '')
      .slice(0, 64) || 'reel-project'
  );
}

function saveProjectSnapshot(params = {}) {
  const dir = params.file ? path.dirname(path.resolve(params.file)) : projectsDir();
  ensureDir(dir, 0o700);
  const slug = slugifyProject(params.slug || params.title || 'autosave');
  const outFile = params.file ? path.resolve(params.file) : path.join(dir, `${slug}.reel.json`);
  const payload = {
    schema: 2,
    saved_at: new Date().toISOString(),
    title: params.title || slug,
    project: params.project || {},
  };
  const tmp = `${outFile}.tmp-${process.pid}`;
  fs.writeFileSync(tmp, JSON.stringify(payload, null, 2), { encoding: 'utf8', mode: 0o600 });
  fs.renameSync(tmp, outFile);
  return { file: outFile, title: payload.title, saved_at: payload.saved_at };
}

function loadProjectSnapshot(params = {}) {
  const abs = path.resolve(params.file || '');
  if (!fs.existsSync(abs)) throw new Error(`Project file not found: ${abs}`);
  const parsed = JSON.parse(fs.readFileSync(abs, 'utf8'));
  return { file: abs, ...parsed };
}

function listProjectSnapshots() {
  const dir = projectsDir();
  const items = [];
  for (const name of fs.readdirSync(dir)) {
    if (!name.endsWith('.reel.json')) continue;
    const full = path.join(dir, name);
    try {
      const st = fs.statSync(full);
      const raw = JSON.parse(fs.readFileSync(full, 'utf8'));
      const proj = raw.project || {};
      items.push({
        file: full,
        name,
        title: raw.title || proj.title || name.replace(/\.reel\.json$/, ''),
        saved_at: raw.saved_at || new Date(st.mtimeMs).toISOString(),
        mtime: st.mtimeMs,
        out_duration: Number(proj.out_duration || 0),
        clips_count: Array.isArray(proj.clips) ? proj.clips.length : 0,
      });
    } catch { /* skip corrupt */ }
  }
  items.sort((a, b) => b.mtime - a.mtime);
  return { projects: items.slice(0, 24) };
}

// ---------------------------------------------------------------------------
// Screen Recording Integration (`macos-screencast` + recursive media scan)
// ---------------------------------------------------------------------------

let activeRec = null;

async function listCaptureTargets() {
  const displays = [{ id: 'main', label: '主显示器 (Full Screen)', kind: 'screen' }];
  const windows = [];

  if (SCREENCAST) {
    try {
      const inv = await runProc(SCREENCAST, ['windows']);
      if (inv.code === 0) {
        const lines = inv.stdout.toString('utf8').split('\n');
        for (const ln of lines) {
          const trimmed = ln.trim();
          if (!trimmed || trimmed.startsWith('ID') || trimmed.startsWith('--')) continue;
          const m = trimmed.match(/^(\d+)\s+(.+)$/);
          if (m) {
            windows.push({ id: m[1], label: m[2].trim(), kind: 'window' });
          }
        }
      }
    } catch { /* ignore */ }
  }

  const recDir = ensureDir(path.join(cacheRoot, 'recordings'));
  const searchDirs = [
    recDir,
    path.join(HOME, 'Movies', 'emacs-screencast'),
    path.join(HOME, 'Movies', 'Reel'),
    path.join(HOME, 'Movies'),
    path.join(HOME, 'Desktop'),
  ];
  const seen = new Set();
  const recentFiles = [];
  for (const d of searchDirs) {
    if (!fs.existsSync(d)) continue;
    try {
      for (const name of fs.readdirSync(d)) {
        if (!/\.(mp4|mov|mkv|webm)$/i.test(name)) continue;
        const full = path.join(d, name);
        if (seen.has(full)) continue;
        seen.add(full);
        const st = fs.statSync(full);
        if (st.isFile() && st.size > 1024) {
          recentFiles.push({
            file: full,
            name,
            size_mb: Math.round((st.size / (1024 * 1024)) * 10) / 10,
            mtime: st.mtimeMs,
          });
        }
      }
    } catch { /* skip */ }
  }
  recentFiles.sort((a, b) => b.mtime - a.mtime);

  return {
    has_screencast_cli: Boolean(SCREENCAST),
    has_hw_encoder: hasVideoToolbox(),
    has_mpv: Boolean(MPV_BIN),
    has_rsvg: Boolean(RSVG),
    has_whisper: whisperEngine.available(),
    whisper_model: whisperEngine.modelPath() || '',
    builtin_luts: scopesEngine.ensureStudioLuts(),
    displays,
    windows: windows.slice(0, 24),
    recent_files: recentFiles.slice(0, 20),
    projects: listProjectSnapshots().projects,
  };
}

async function startRecording(params = {}) {
  if (activeRec && activeRec.child && !activeRec.child.killed) {
    throw new Error('Recording is already in progress');
  }
  if (!SCREENCAST) {
    throw new Error('macos-screencast CLI is not installed on PATH');
  }
  const recDir = ensureDir(path.join(cacheRoot, 'recordings'));
  const stamp = new Date()
    .toISOString()
    .replace(/[-:]/g, '')
    .replace(/\..+/, '')
    .replace('T', '-');
  const outFile = path.join(recDir, `reel-capture-${stamp}.mp4`);
  const args = ['record', '--no-copy', '--output', outFile];

  if (params.target_kind === 'window' && params.target_id) {
    args.push('--window', String(params.target_id));
  } else if (params.app_name) {
    args.push('--app', String(params.app_name));
  } else {
    args.push('--screen');
  }
  if (params.audio_mode && params.audio_mode !== 'none') {
    args.push('--audio', String(params.audio_mode));
  }
  if (Number(params.max_duration) > 0) {
    args.push('--duration', String(Math.round(Number(params.max_duration))));
  }

  const child = spawn(SCREENCAST, args, {
    env: CHILD_ENV,
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let logs = '';
  child.stdout.on('data', (c) => { logs += c.toString('utf8'); });
  child.stderr.on('data', (c) => { logs += c.toString('utf8'); });

  const startedAt = Date.now();
  const tickTimer = setInterval(() => {
    emitEvent('record_tick', {
      elapsed: Math.round((Date.now() - startedAt) / 100) / 10,
      output: outFile,
    });
  }, 400);

  const exitPromise = new Promise((resolve) => {
    child.on('close', (code) => {
      clearInterval(tickTimer);
      resolve({ code, logs });
    });
  });

  const telemetryTap = await telemetryEngine.startTapForVideo(outFile).catch(() => null);

  activeRec = { child, outFile, startedAt, exitPromise, tickTimer, telemetryTap };
  await sleep(350);
  if (child.exitCode !== null) {
    clearInterval(tickTimer);
    if (telemetryTap) telemetryTap.stop();
    activeRec = null;
    throw new Error(`Recording exited immediately: ${logs.trim().slice(0, 260)}`);
  }
  return {
    recording: true,
    output: outFile,
    telemetry_file: telemetryTap?.file || '',
    pid: child.pid,
  };
}

async function stopRecording() {
  if (!activeRec || !activeRec.child) {
    throw new Error('No active recording session');
  }
  const session = activeRec;
  activeRec = null;
  clearInterval(session.tickTimer);
  if (session.telemetryTap) session.telemetryTap.stop();
  try {
    session.child.kill('SIGINT');
  } catch { /* ignore */ }
  const { logs } = await session.exitPromise;
  if (!fs.existsSync(session.outFile) || fs.statSync(session.outFile).size < 512) {
    throw new Error(`Recording output missing: ${logs.trim().slice(0, 260)}`);
  }
  const analysis = await analyzeAndExtract(session.outFile, { force: true });
  return { stopped: true, media: analysis };
}

// ---------------------------------------------------------------------------
// Industrial Multi-Source NLE Compositor (`mp4`, `proxy`, `gif`, `snapshot`)
// ---------------------------------------------------------------------------

function resolveOutputDimensions(aspect, resolution, srcW, srcH) {
  const baseH =
    resolution === '4k' ? 2160
      : resolution === '1440p' ? 1440
        : resolution === '540p' ? 540
          : resolution === '720p' ? 720
            : 1080;
  let w = 1920;
  let h = 1080;
  switch (aspect) {
    case '4:3':
      h = baseH;
      w = Math.round((baseH * 4) / 3);
      break;
    case '1:1':
      h = baseH;
      w = baseH;
      break;
    case '9:16':
      w = baseH === 2160 ? 1080 : baseH === 1440 ? 810 : baseH === 540 ? 540 : baseH === 720 ? 720 : 1080;
      h = Math.round((w * 16) / 9);
      break;
    case 'original': {
      const ratio = (srcW || 16) / Math.max(1, srcH || 9);
      h = baseH;
      w = Math.round(baseH * ratio);
      break;
    }
    case '16:9':
    default:
      h = baseH;
      w = Math.round((baseH * 16) / 9);
      break;
  }
  if (w % 2 !== 0) w += 1;
  if (h % 2 !== 0) h += 1;
  return { W: w, H: h };
}

function computeStageGeometry(W, H, srcW, srcH, paddingDp, windowBar, smartReframe = false) {
  const scaleRef = Math.min(W, H) / 720.0;
  const pad = Math.round(Math.max(0, Number(paddingDp ?? 52)) * scaleRef);
  const barH = windowBar ? Math.max(20, Math.round(28 * scaleRef)) : 0;
  const availW = Math.max(120, W - pad * 2);
  const availH = Math.max(100, H - pad * 2 - barH);
  const srcRatio = (srcW || 16) / Math.max(1, srcH || 9);
  const outStageRatio = availW / Math.max(1, availH);
  const useSmartCrop = Boolean(smartReframe) && outStageRatio < srcRatio * 0.84;

  let vw = availW;
  let vh = useSmartCrop ? availH : Math.round(vw / srcRatio);
  if (!useSmartCrop && vh > availH) {
    vh = availH;
    vw = Math.round(vh * srcRatio);
  }
  if (vw % 2 !== 0) vw -= 1;
  if (vh % 2 !== 0) vh -= 1;
  let preW = useSmartCrop ? Math.max(vw, Math.round(vh * srcRatio)) : vw;
  if (preW % 2 !== 0) preW += 1;
  const fw = vw;
  const fh = vh + barH;
  const fx = Math.round((W - fw) * 0.5);
  const fy = Math.round((H - fh) * 0.5);
  return {
    x: fx,
    y: fy,
    w: fw,
    h: fh,
    barH,
    vx: fx,
    vy: fy + barH,
    vw,
    vh,
    preW,
    preH: vh,
    useSmartCrop,
    scaleRef,
  };
}

function renderClickRipplePng(outFile, size = 56) {
  const buf = Buffer.alloc(size * size * 4);
  const c = size * 0.5;
  const rOuter = size * 0.42;
  const rInner = size * 0.14;
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      const dist = Math.hypot(x + 0.5 - c, y + 0.5 - c);
      const ringAlpha = Math.max(0, 1.0 - Math.abs(dist - rOuter) / 2.6);
      const dotAlpha = dist <= rInner ? 0.85 : dist <= rInner + 1.5 ? Math.max(0, 1 - (dist - rInner) / 1.5) * 0.85 : 0;
      const glowAlpha = dist < rOuter ? Math.max(0, (1 - dist / rOuter) * 0.18) : 0;
      const a = Math.min(1, ringAlpha * 0.92 + dotAlpha + glowAlpha);
      if (a > 0.01) {
        const off = (y * size + x) * 4;
        buf[off] = 96;
        buf[off + 1] = 165;
        buf[off + 2] = 250;
        buf[off + 3] = Math.round(a * 255);
      }
    }
  }
  fs.writeFileSync(outFile, encodeRgbaPng(size, size, buf));
  return outFile;
}

function buildAtempoChain(speed) {
  const s = Math.max(0.25, Math.min(4.0, Number(speed || 1.0)));
  if (Math.abs(s - 1.0) < 0.01) return '';
  const parts = [];
  let rem = s;
  while (rem > 2.0) {
    parts.push('atempo=2.0');
    rem /= 2.0;
  }
  while (rem < 0.5) {
    parts.push('atempo=0.5');
    rem /= 0.5;
  }
  parts.push(`atempo=${rem.toFixed(4)}`);
  return parts.join(',');
}

function buildColorGradeFilter(grade = {}) {
  const preset = String(grade.preset || 'neutral');
  let bri = Number(grade.brightness ?? 0);
  let con = Number(grade.contrast ?? 1.0);
  let sat = Number(grade.saturation ?? 1.0);
  let shp = Number(grade.sharpness ?? 0);
  let warm = 0;

  if (preset === 'crisp-ui') {
    con *= 1.05;
    sat *= 1.04;
    shp = Math.max(shp, 0.55);
  } else if (preset === 'cinema-warm') {
    con *= 1.08;
    sat *= 0.96;
    warm = 0.06;
  } else if (preset === 'cool-tech') {
    con *= 1.07;
    sat *= 1.05;
    warm = -0.06;
  } else if (preset === 'vivid') {
    con *= 1.10;
    sat *= 1.24;
  } else if (preset === 'mono') {
    sat = 0.0;
    con *= 1.12;
  }

  const chain = [];
  if (Math.abs(bri) > 0.005 || Math.abs(con - 1.0) > 0.01 || Math.abs(sat - 1.0) > 0.01) {
    chain.push(`eq=brightness=${bri.toFixed(3)}:contrast=${con.toFixed(3)}:saturation=${sat.toFixed(3)}`);
  }
  if (Math.abs(warm) > 0.01) {
    chain.push(`colorbalance=rs=${warm.toFixed(3)}:gs=${(warm * 0.25).toFixed(3)}:bs=${(-warm).toFixed(3)}`);
  }
  if (shp > 0.02) {
    chain.push(`unsharp=5:5:${Math.min(1.8, shp).toFixed(2)}:5:5:0.0`);
  }
  return chain.join(',');
}

function buildZoomExpressions(zooms) {
  const active = (Array.isArray(zooms) ? zooms : []).filter(
    (z) => Number(z.end) > Number(z.start) + 0.08 && Number(z.scale) > 1.02
  );
  if (!active.length) return null;

  let zExpr = '1.0';
  let fxExpr = '0.5';
  let fyExpr = '0.5';

  for (let i = active.length - 1; i >= 0; i--) {
    const z = active[i];
    const s = Number(z.start).toFixed(3);
    const e = Number(z.end).toFixed(3);
    const dur = Math.max(0.12, Number(z.end) - Number(z.start));
    const r = Math.min(0.42, dur * 0.30).toFixed(3);
    const sc = Math.min(3.5, Math.max(1.05, Number(z.scale || 1.8))).toFixed(3);
    const fx = Math.min(0.92, Math.max(0.08, Number(z.fx ?? 0.5))).toFixed(3);
    const fy = Math.min(0.92, Math.max(0.08, Number(z.fy ?? 0.5))).toFixed(3);

    const env = `if(lt(t,${s}+${r}),0.5-0.5*cos(PI*(t-${s})/${r}),if(gt(t,${e}-${r}),0.5-0.5*cos(PI*(${e}-t)/${r}),1.0))`;
    zExpr = `if(between(t,${s},${e}),1.0+(${sc}-1.0)*(${env}),${zExpr})`;
    fxExpr = `if(between(t,${s},${e}),0.5+(${fx}-0.5)*(${env}),${fxExpr})`;
    fyExpr = `if(between(t,${s},${e}),0.5+(${fy}-0.5)*(${env}),${fyExpr})`;
  }
  return { zExpr, fxExpr, fyExpr };
}

/** Verified macOS file-URL clipboard writer (borrowed from `video-gif.mjs`). */
function copyFileToClipboard(filePath) {
  const abs = path.resolve(filePath);
  if (SCREENCAST) {
    const r = spawnSync(SCREENCAST, ['copy-file', abs], { env: CHILD_ENV, timeout: 5000 });
    if (r.status === 0) return true;
  }
  if (OSASCRIPT) {
    const set = () =>
      spawnSync(OSASCRIPT, ['-e', `set the clipboard to (POSIX file ${JSON.stringify(abs)})`], {
        env: CHILD_ENV,
        encoding: 'utf8',
        timeout: 5000,
      });
    const readBack = () =>
      spawnSync(OSASCRIPT, ['-e', 'POSIX path of (the clipboard as «class furl»)'], {
        env: CHILD_ENV,
        encoding: 'utf8',
        timeout: 5000,
      });
    if (set().status === 0) {
      const rb = readBack();
      if (rb.status === 0 && rb.stdout.trim() === abs) return true;
    }
    for (let attempt = 0; attempt < 2; attempt++) {
      spawnSync('sleep', ['0.15']);
      set();
      const rb = readBack();
      if (rb.status === 0 && rb.stdout.trim() === abs) return true;
    }
  }
  return false;
}

const VALID_XFADES = new Set([
  'fade',
  'fadeblack',
  'fadewhite',
  'wipeleft',
  'wiperight',
  'slideup',
  'slidedown',
  'smoothleft',
  'smoothright',
]);

async function composeAndExport(params = {}, mode = 'mp4') {
  const fallbackSrc = params.source_file ? path.resolve(params.source_file) : '';
  const rawClipsInput = Array.isArray(params.clips) && params.clips.length
    ? params.clips.filter((c) => !c.muted && Number(c.src_end ?? c.end) > Number(c.src_start ?? c.start) + 0.04)
    : fallbackSrc
      ? [{ file: fallbackSrc, src_start: 0, src_end: 99999, speed: 1.0, volume: 1.0 }]
      : [];

  if (!rawClipsInput.length) {
    throw new Error('Timeline has no active non-muted video clips');
  }

  // Probe every unique source file referenced by clips
  const metaByFile = new Map();
  for (const c of rawClipsInput) {
    const cf = path.resolve(c.file || fallbackSrc || '');
    if (!cf || !fs.existsSync(cf)) {
      throw new Error(`Clip source media missing: ${cf}`);
    }
    if (!metaByFile.has(cf)) {
      metaByFile.set(cf, await analyzeAndExtract(cf));
    }
  }
  const primaryMeta = metaByFile.values().next().value;

  const isProxy = mode === 'proxy';
  const effMode = isProxy ? 'mp4' : mode;
  const fps = Math.max(
    12,
    Math.min(60, Number(isProxy ? 30 : params.fps || (effMode === 'gif' ? 15 : 60)))
  );
  const resTier = isProxy
    ? '540p'
    : effMode === 'gif'
      ? params.resolution || '720p'
      : params.resolution || '1080p';
  const { W, H } = resolveOutputDimensions(
    params.aspect || '16:9',
    resTier,
    primaryMeta.width,
    primaryMeta.height
  );

  const radiusDp = Math.max(0, Number(params.radius ?? 14));
  const windowBar = Boolean(params.window_bar ?? true);
  const padDp = Number(params.padding ?? 48);
  const smartReframe = params.smart_reframe !== false;
  const geom = computeStageGeometry(
    W,
    H,
    primaryMeta.width,
    primaryMeta.height,
    padDp,
    windowBar,
    smartReframe
  );
  const effRadius = Math.round(radiusDp * geom.scaleRef);

  const exportDir = ensureDir(
    params.export_dir ? path.resolve(params.export_dir) : path.join(HOME, 'Movies', 'Reel')
  );
  const scratchDir = fs.mkdtempSync(path.join(os.tmpdir(), 'reel-render-'));

  try {
    emitEvent('export_progress', { percent: 5, stage: 'preparing_layers' });

    // 1. Register unique video inputs & normalize clip intervals + transitions
    const ffInputs = [];
    let nextInputIdx = 0;
    const inputIdxByFile = new Map();
    for (const [cf] of metaByFile.entries()) {
      inputIdxByFile.set(cf, nextInputIdx++);
      ffInputs.push('-i', cf);
    }

    let anySourceHasAudio = false;
    const normClips = rawClipsInput.map((c, idx) => {
      const cf = path.resolve(c.file || fallbackSrc);
      const m = metaByFile.get(cf);
      if (m.has_audio) anySourceHasAudio = true;
      const s = Math.max(0, Math.min(m.duration - 0.04, Number(c.src_start ?? c.start ?? 0)));
      const e = Math.max(s + 0.04, Math.min(m.duration, Number(c.src_end ?? c.end ?? m.duration)));
      const spd = Math.max(0.25, Math.min(4.0, Number(c.speed || 1.0)));
      const vol = Math.max(0.0, Math.min(2.5, Number(c.volume ?? 1.0)));
      const freeze = Math.max(0.0, Math.min(6.0, Number(c.freeze_tail || 0)));
      const fadeIn = Math.max(0.0, Math.min(2.0, Number(c.fade_in || 0)));
      const fadeOut = Math.max(0.0, Math.min(2.0, Number(c.fade_out || 0)));
      const rawTr = String(c.transition || 'none');
      const tr = idx > 0 && VALID_XFADES.has(rawTr) ? rawTr : 'none';
      const baseLen = (e - s) / spd + freeze;
      const trDur = tr !== 'none'
        ? Math.min(1.2, Math.max(0.15, Number(c.transition_dur || 0.35)), baseLen * 0.42)
        : 0;
      return {
        file: cf,
        inputIdx: inputIdxByFile.get(cf),
        hasAudio: m.has_audio,
        s,
        e,
        spd,
        vol,
        freeze,
        fadeIn,
        fadeOut,
        tr,
        trDur,
        outLen: baseLen,
      };
    });

    // Compute exact main-stage duration accounting for xfade overlaps
    let mainStageDur = 0;
    for (let i = 0; i < normClips.length; i++) {
      const td = i > 0 ? Math.min(normClips[i].trDur, mainStageDur * 0.45) : 0;
      normClips[i].effTrDur = td;
      mainStageDur += normClips[i].outLen - td;
    }
    mainStageDur = Math.max(0.2, mainStageDur);

    const bgmFile = params.bgm_file && fs.existsSync(path.resolve(params.bgm_file))
      ? path.resolve(params.bgm_file)
      : '';
    const includeAudio = effMode === 'mp4' && !params.mute_audio && (anySourceHasAudio || Boolean(bgmFile));

    const rawIn = params.in_point;
    const rawOut = params.out_point;
    const hasIn =
      rawIn !== null &&
      rawIn !== undefined &&
      rawIn !== false &&
      Number.isFinite(Number(rawIn)) &&
      Number(rawIn) > 0.01;
    const hasOut =
      rawOut !== null &&
      rawOut !== undefined &&
      rawOut !== false &&
      Number.isFinite(Number(rawOut)) &&
      Number(rawOut) > 0.05 &&
      Number(rawOut) < mainStageDur - 0.02;
    const hasSubRange = hasIn || hasOut;

    // Optional Intro & Outro cards (only on full/proxy MP4 or GIF without sub-range, never on snapshot)
    const useIntro = effMode !== 'snapshot' && !hasSubRange && Boolean(params.intro_enabled);
    const useOutro = effMode !== 'snapshot' && !hasSubRange && Boolean(params.outro_enabled);
    const introDur = useIntro ? Math.max(1.2, Math.min(8.0, Number(params.intro_duration || 2.6))) : 0;
    const outroDur = useOutro ? Math.max(1.5, Math.min(10.0, Number(params.outro_duration || 3.2))) : 0;
    const totalFullDur = introDur + mainStageDur + outroDur;

    let introInputIdx = -1;
    let outroInputIdx = -1;
    if (useIntro) {
      const introPng = path.join(scratchDir, 'intro_card.png');
      await renderCardPng(
        'intro',
        introPng,
        W,
        H,
        {
          eyebrow: params.intro_eyebrow || params.cover_badge || 'EMACS GFX · REEL',
          title: params.intro_title || params.cover_title || params.title || primaryMeta.title,
          subtitle: params.intro_subtitle || params.cover_subtitle || '',
          chips: params.intro_chips,
          footer: params.intro_footer || '',
        },
        scratchDir
      );
      introInputIdx = nextInputIdx++;
      ffInputs.push('-loop', '1', '-t', (introDur + 0.2).toFixed(3), '-i', introPng);
    }
    if (useOutro) {
      const outroPng = path.join(scratchDir, 'outro_card.png');
      await renderCardPng(
        'outro',
        outroPng,
        W,
        H,
        {
          eyebrow: params.outro_eyebrow || 'EMACS GFX · REEL STUDIO',
          headline: params.outro_headline || params.title || 'Thanks for Watching',
          cmd: params.outro_cmd || 'M-x reel',
          cta: params.outro_cta || params.cover_subtitle || '',
        },
        scratchDir
      );
      outroInputIdx = nextInputIdx++;
      ffInputs.push('-loop', '1', '-t', (outroDur + 0.2).toFixed(3), '-i', outroPng);
    }

    // 2. Backdrop PNG & Rounded Alpha Mask PNG
    const backdropPng = path.join(scratchDir, 'backdrop.png');
    const maskPng = path.join(scratchDir, 'mask.png');
    const useStageWrap = padDp > 0 || effRadius > 0 || windowBar;
    let backdropIdx = -1;
    let maskIdx = -1;

    if (useStageWrap) {
      renderStageBackdropPng(backdropPng, W, H, geom, {
        wallpaper_id: params.wallpaper_id || 'obsidian',
        wallpaper_c1: params.wallpaper_c1,
        wallpaper_c2: params.wallpaper_c2,
        radius: effRadius,
        shadow: params.shadow || 'floating',
        window_bar: windowBar,
      });
      renderRoundedMaskPng(maskPng, geom.vw, geom.vh, windowBar ? 0 : effRadius, effRadius);
      backdropIdx = nextInputIdx++;
      ffInputs.push('-loop', '1', '-t', (mainStageDur + 0.3).toFixed(3), '-i', backdropPng);
      maskIdx = nextInputIdx++;
      ffInputs.push('-loop', '1', '-t', (mainStageDur + 0.3).toFixed(3), '-i', maskPng);
    }

    // 3. Annotations (`spotlight`, `callout`, `redact`), Chapter Pills, HUD & Subtitles
    const rawAnns = (Array.isArray(params.annotations) ? params.annotations : []).filter(
      (a) => a && Number(a.end) > Number(a.start) + 0.05
    );
    const redactAnns = rawAnns.filter((a) => a.kind === 'redact');
    const graphicAnns = rawAnns.filter((a) => a.kind !== 'redact');
    const annOverlays = [];
    const overlaySpecs = [];

    graphicAnns.forEach((ann, idx) => {
      const boxPng = path.join(scratchDir, `ann_box_${idx}.png`);
      renderAnnotationOverlayPng(boxPng, geom.vw, geom.vh, ann);
      const bIdx = nextInputIdx++;
      ffInputs.push('-loop', '1', '-t', (mainStageDur + 0.3).toFixed(3), '-i', boxPng);
      annOverlays.push({
        inputIdx: bIdx,
        x: 0,
        y: 0,
        start: Math.max(0, Number(ann.start)),
        end: Math.min(mainStageDur + 0.2, Number(ann.end)),
      });
      const lbl = String(ann.label || '').trim();
      if (lbl) {
        const lblPng = path.join(scratchDir, `ann_lbl_${idx}.png`);
        const lw = Math.max(180, Math.round(geom.vw * 0.34));
        const lh = Math.max(34, Math.round(geom.vh * 0.062));
        overlaySpecs.push({
          out: lblPng,
          kind: 'pill',
          width: lw,
          height: lh,
          primary: lbl,
        });
        const lIdx = nextInputIdx++;
        ffInputs.push('-loop', '1', '-t', (mainStageDur + 0.3).toFixed(3), '-i', lblPng);
        const ax = Math.round(Math.max(0, Math.min(0.85, Number(ann.x ?? 0.25))) * geom.vw);
        const ay = Math.max(6, Math.round(Number(ann.y ?? 0.25) * geom.vh) - lh - 6);
        annOverlays.push({
          inputIdx: lIdx,
          x: Math.min(Math.max(4, ax), Math.max(4, geom.vw - lw - 4)),
          y: ay,
          start: Math.max(0, Number(ann.start)),
          end: Math.min(mainStageDur + 0.2, Number(ann.end)),
        });
      }
    });

    const activeOverlays = [];
    const captionStyle = String(params.caption_style || 'glass');
    const captions = (Array.isArray(params.captions) ? params.captions : []).filter(
      (c) => c && String(c.primary || c.text || '').trim() && Number(c.end) > Number(c.start) + 0.05
    );
    const keysHud = (Array.isArray(params.keys_hud) ? params.keys_hud : []).filter(
      (k) => k && String(k.keys || k.label || '').trim() && Number(k.end) > Number(k.start) + 0.05
    );
    const markers = (Array.isArray(params.markers) ? params.markers : [])
      .filter((m) => m && String(m.label || '').trim())
      .sort((a, b) => Number(a.sec ?? a.start ?? 0) - Number(b.sec ?? b.start ?? 0));

    const minDim = Math.min(W, H);
    const capH = Math.max(56, Math.round(minDim * 0.104));
    captions.forEach((c, idx) => {
      const png = path.join(scratchDir, `cap_${idx}.png`);
      overlaySpecs.push({
        out: png,
        kind: 'caption',
        style: captionStyle,
        width: W,
        height: capH,
        primary: String(c.primary || c.text || ''),
        secondary: params.bilingual === false ? '' : String(c.secondary || c.subtext || ''),
      });
      const oIdx = nextInputIdx++;
      ffInputs.push('-loop', '1', '-t', (mainStageDur + 0.3).toFixed(3), '-i', png);
      activeOverlays.push({
        inputIdx: oIdx,
        x: 0,
        y: H - capH - Math.round(H * 0.032),
        start: Math.max(0, Number(c.start)),
        end: Math.min(mainStageDur + 0.5, Number(c.end)),
      });
    });

    const hudW = Math.max(220, Math.round(Math.max(W * 0.34, minDim * 0.38)));
    const hudH = Math.max(40, Math.round(minDim * 0.058));
    keysHud.forEach((k, idx) => {
      const png = path.join(scratchDir, `hud_${idx}.png`);
      overlaySpecs.push({
        out: png,
        kind: 'hud',
        width: hudW,
        height: hudH,
        primary: String(k.keys || k.label || ''),
      });
      const oIdx = nextInputIdx++;
      ffInputs.push('-loop', '1', '-t', (mainStageDur + 0.3).toFixed(3), '-i', png);
      activeOverlays.push({
        inputIdx: oIdx,
        x: Math.max(14, geom.vx + 12),
        y: Math.max(14, geom.vy + 10),
        start: Math.max(0, Number(k.start)),
        end: Math.min(mainStageDur + 0.5, Number(k.end)),
      });
    });

    if (params.chapter_pill_enabled !== false && markers.length > 0) {
      const pillW = Math.max(240, Math.round(Math.max(W * 0.28, minDim * 0.34)));
      const pillH = Math.max(32, Math.round(minDim * 0.042));
      markers.forEach((mk, idx) => {
        const ms = Math.max(0, Number(mk.sec ?? mk.start ?? 0));
        const me = idx + 1 < markers.length
          ? Math.max(ms + 0.2, Number(markers[idx + 1].sec ?? markers[idx + 1].start ?? mainStageDur))
          : mainStageDur;
        if (me <= ms + 0.1) return;
        const png = path.join(scratchDir, `chpill_${idx}.png`);
        overlaySpecs.push({
          out: png,
          kind: 'pill',
          width: pillW,
          height: pillH,
          primary: `${String(idx + 1).padStart(2, '0')} · ${mk.label}`,
        });
        const oIdx = nextInputIdx++;
        ffInputs.push('-loop', '1', '-t', (mainStageDur + 0.3).toFixed(3), '-i', png);
        activeOverlays.push({
          inputIdx: oIdx,
          x: Math.max(16, W - pillW - Math.round(W * 0.022)),
          y: Math.max(14, Math.round(H * 0.022)),
          start: ms,
          end: me,
        });
      });
    }

    await renderTextOverlays(overlaySpecs, scratchDir);

    // Optional Click-Ripple Vector Pulse Overlays (from cursor telemetry)
    const rawClicks = (Array.isArray(params.clicks) ? params.clicks : [])
      .filter((ck) => ck && typeof ck.sec === 'number' && ck.sec >= 0 && ck.sec <= mainStageDur)
      .slice(0, 14);
    let clickRingInputIdx = -1;
    const clickRingSize = Math.max(36, Math.round(52 * geom.scaleRef));
    if (rawClicks.length > 0) {
      const ringPng = path.join(scratchDir, 'click_ring.png');
      renderClickRipplePng(ringPng, clickRingSize);
      clickRingInputIdx = nextInputIdx++;
      ffInputs.push('-loop', '1', '-t', (mainStageDur + 0.3).toFixed(3), '-i', ringPng);
    }

    // Optional BGM inputs (looped with acrossfade if video exceeds BGM duration)
    let bgmStartIdx = -1;
    let bgmPasses = 0;
    let bgmPassLen = 16.0;
    if (includeAudio && bgmFile) {
      const bgmInfo = await probeAudioFile(bgmFile);
      bgmPassLen = Math.max(4.0, bgmInfo.duration - 0.5);
      const xfadeBgm = Math.min(3.0, bgmPassLen * 0.25);
      bgmPasses = 1;
      while (bgmPassLen + (bgmPasses - 1) * (bgmPassLen - xfadeBgm) < totalFullDur + 2.0 && bgmPasses < 16) {
        bgmPasses++;
      }
      bgmStartIdx = nextInputIdx;
      for (let b = 0; b < bgmPasses; b++) {
        nextInputIdx++;
        ffInputs.push('-i', bgmFile);
      }
    }

    // 4. Construct FFmpeg filter_complex graph
    const filters = [];

    // 4a. Per-clip trim, speed, freeze-tail, normalize size/fps/SAR, and audio/anullsrc
    const clipW = geom.preW;
    const clipH = geom.preH;
    const vClipLbls = [];
    const aClipLbls = [];
    normClips.forEach((c, idx) => {
      const vl = `vc${idx}`;
      const vParts = [
        `trim=start=${c.s.toFixed(3)}:end=${c.e.toFixed(3)}`,
        `setpts=(PTS-STARTPTS)/${c.spd.toFixed(4)}`,
        `scale=${clipW}:${clipH}:force_original_aspect_ratio=decrease:flags=lanczos`,
        `pad=${clipW}:${clipH}:(ow-iw)/2:(oh-ih)/2:color=#0d1117`,
        'setsar=1',
        `fps=${fps}`,
      ];
      if (c.freeze > 0.02) {
        vParts.push(`tpad=stop_mode=clone:stop_duration=${c.freeze.toFixed(3)}`);
      }
      vParts.push(`trim=duration=${c.outLen.toFixed(3)}`, 'setpts=PTS-STARTPTS');
      if (c.fadeIn > 0.02) vParts.push(`fade=t=in:st=0:d=${c.fadeIn.toFixed(3)}`);
      if (c.fadeOut > 0.02) {
        vParts.push(`fade=t=out:st=${Math.max(0, c.outLen - c.fadeOut).toFixed(3)}:d=${c.fadeOut.toFixed(3)}`);
      }
      // Normalize fps + timebase AFTER tpad/trim/setpts so xfade never sees 1/1000000 vs 1/fps mismatch
      vParts.push(`fps=${fps}`, `settb=1/${fps}`, 'format=yuv420p');
      filters.push(`[${c.inputIdx}:v]${vParts.join(',')}[${vl}]`);
      vClipLbls.push(vl);

      if (includeAudio) {
        const al = `ac${idx}`;
        if (c.hasAudio && c.vol > 0.001) {
          const atempo = buildAtempoChain(c.spd);
          const aParts = [
            `atrim=start=${c.s.toFixed(3)}:end=${c.e.toFixed(3)}`,
            'asetpts=PTS-STARTPTS',
          ];
          if (atempo) aParts.push(atempo);
          if (Math.abs(c.vol - 1.0) > 0.01) aParts.push(`volume=${c.vol.toFixed(3)}`);
          aParts.push(
            'aresample=48000',
            'aformat=sample_fmts=fltp:channel_layouts=stereo',
            'apad',
            `atrim=duration=${c.outLen.toFixed(3)}`,
            'asetpts=PTS-STARTPTS'
          );
          if (c.fadeIn > 0.02) aParts.push(`afade=t=in:st=0:d=${c.fadeIn.toFixed(3)}`);
          if (c.fadeOut > 0.02) {
            aParts.push(`afade=t=out:st=${Math.max(0, c.outLen - c.fadeOut).toFixed(3)}:d=${c.fadeOut.toFixed(3)}`);
          }
          filters.push(`[${c.inputIdx}:a]${aParts.join(',')}[${al}]`);
        } else {
          filters.push(
            `aevalsrc=0:c=stereo:s=48000:d=${c.outLen.toFixed(3)},aformat=sample_fmts=fltp:channel_layouts=stereo[${al}]`
          );
        }
        aClipLbls.push(al);
      }
    });

    // 4b. Chain clips via `xfade` / `acrossfade` (or fast `concat` when no xfade transitions)
    const hasAnyXfade = normClips.some((c, i) => i > 0 && c.effTrDur > 0.01);
    let curV = 'vcat';
    let curA = 'acat';

    if (normClips.length === 1) {
      curV = vClipLbls[0];
      curA = aClipLbls[0];
    } else if (!hasAnyXfade) {
      if (includeAudio) {
        const pairs = normClips.map((_, i) => `[${vClipLbls[i]}][${aClipLbls[i]}]`).join('');
        filters.push(`${pairs}concat=n=${normClips.length}:v=1:a=1[${curV}][${curA}]`);
      } else {
        const vOnly = vClipLbls.map((l) => `[${l}]`).join('');
        filters.push(`${vOnly}concat=n=${normClips.length}:v=1:a=0[${curV}]`);
      }
    } else {
      let runV = vClipLbls[0];
      let runA = aClipLbls[0];
      let accDur = normClips[0].outLen;
      for (let i = 1; i < normClips.length; i++) {
        const nextV = `vxf${i}`;
        const nextA = `axf${i}`;
        const td = normClips[i].effTrDur;
        if (td > 0.01) {
          const offset = Math.max(0.02, accDur - td);
          filters.push(
            `[${runV}][${vClipLbls[i]}]xfade=transition=${normClips[i].tr}:duration=${td.toFixed(3)}:offset=${offset.toFixed(3)}[${nextV}]`
          );
          if (includeAudio) {
            filters.push(
              `[${runA}][${aClipLbls[i]}]acrossfade=d=${td.toFixed(3)}:c1=tri:c2=tri[${nextA}]`
            );
          }
          accDur += normClips[i].outLen - td;
        } else {
          const catV = `${nextV}c`;
          if (includeAudio) {
            filters.push(`[${runV}][${runA}][${vClipLbls[i]}][${aClipLbls[i]}]concat=n=2:v=1:a=1[${catV}][${nextA}]`);
          } else {
            filters.push(`[${runV}][${vClipLbls[i]}]concat=n=2:v=1:a=0[${catV}]`);
          }
          // `concat` outputs AV_TIME_BASE (1/1000000); re-lock 1/fps before subsequent `xfade` links
          filters.push(`[${catV}]fps=${fps},settb=1/${fps}[${nextV}]`);
          accDur += normClips[i].outLen;
        }
        runV = nextV;
        runA = nextA;
      }
      curV = runV;
      curA = runA;
    }

    // 4c. Privacy Blur/Mosaic Redactions (applied in unzoomed clip coordinate space so Auto-Zoom & Smart-Reframe track them!)
    redactAnns.forEach((ann, idx) => {
      const rx = Math.max(0, Math.min(clipW - 16, Math.round(Number(ann.x ?? 0.3) * clipW)));
      const ry = Math.max(0, Math.min(clipH - 16, Math.round(Number(ann.y ?? 0.3) * clipH)));
      const rw = Math.max(16, Math.min(clipW - rx, Math.round(Number(ann.w ?? 0.25) * clipW)));
      const rh = Math.max(16, Math.min(clipH - ry, Math.round(Number(ann.h ?? 0.14) * clipH)));
      const s = Math.max(0, Number(ann.start)).toFixed(3);
      const e = Math.min(mainStageDur + 0.2, Number(ann.end)).toFixed(3);
      const baseLbl = `vrbase${idx}`;
      const cropLbl = `vrcrop${idx}`;
      const blurLbl = `vrblur${idx}`;
      const outLbl = `vrred${idx}`;
      const downW = Math.max(6, Math.round(rw / 14));
      const downH = Math.max(4, Math.round(rh / 14));
      filters.push(`[${curV}]split=2[${baseLbl}][${cropLbl}]`);
      filters.push(
        `[${cropLbl}]crop=${rw}:${rh}:${rx}:${ry},scale=${downW}:${downH}:flags=bilinear,scale=${rw}:${rh}:flags=neighbor[${blurLbl}]`
      );
      filters.push(
        `[${baseLbl}][${blurLbl}]overlay=${rx}:${ry}:enable='between(t,${s},${e})'[${outLbl}]`
      );
      curV = outLbl;
    });

    // 4c2. Cursor Click-Ripple Rings (tracked in clip space before Auto-Zoom & Smart-Reframe!)
    if (clickRingInputIdx >= 0 && rawClicks.length > 0) {
      rawClicks.forEach((ck, idx) => {
        const cx = Math.max(0, Math.min(clipW - clickRingSize, Math.round(Number(ck.x ?? 0.5) * clipW - clickRingSize * 0.5)));
        const cy = Math.max(0, Math.min(clipH - clickRingSize, Math.round(Number(ck.y ?? 0.5) * clipH - clickRingSize * 0.5)));
        const cs = Math.max(0, Number(ck.sec)).toFixed(3);
        const ce = (Math.max(0, Number(ck.sec)) + 0.42).toFixed(3);
        const nextLbl = `vclk${idx}`;
        filters.push(
          `[${curV}][${clickRingInputIdx}:v]overlay=x=${cx}:y=${cy}:enable='between(t,${cs},${ce})':shortest=1:format=auto[${nextLbl}]`
        );
        curV = nextLbl;
      });
    }

    // 4d. Graphic Spotlight & Callout overlays on inner video frame (when not smart-cropping)
    if (!geom.useSmartCrop) {
      annOverlays.forEach((ov, idx) => {
        const nextLbl = `vann${idx}`;
        filters.push(
          `[${curV}][${ov.inputIdx}:v]overlay=x=${ov.x}:y=${ov.y}:enable='between(t,${ov.start.toFixed(3)},${ov.end.toFixed(3)})':shortest=1:format=auto[${nextLbl}]`
        );
        curV = nextLbl;
      });
    }

    // 4e. Non-destructive `.cube` 3D LUT + Color Grading (`lut3d`, `eq`, `colorbalance`, `unsharp`)
    const lutFile = params.lut_file && fs.existsSync(path.resolve(params.lut_file))
      ? path.resolve(params.lut_file)
      : '';
    const gradeParts = [];
    if (lutFile) {
      gradeParts.push(`lut3d=file='${escapeFilterPath(lutFile)}'`);
    }
    const gradeChain = buildColorGradeFilter(params.color_grade || {});
    if (gradeChain) gradeParts.push(gradeChain);
    if (gradeParts.length > 0) {
      filters.push(`[${curV}]${gradeParts.join(',')}[vgraded]`);
      curV = 'vgraded';
    }

    // 4f. Smooth 2x-supersampled Auto-Zoom & Smart Subject-Tracking Vertical/Square Reframe
    const zoomSpec = buildZoomExpressions(params.zooms);
    if (geom.useSmartCrop) {
      const zExpr = zoomSpec ? zoomSpec.zExpr : '1.0';
      const fxExpr = zoomSpec ? zoomSpec.fxExpr : '0.5';
      const fyExpr = zoomSpec ? zoomSpec.fyExpr : '0.5';
      const mult = isProxy ? 1.2 : 1.5;
      let sw = Math.round(clipW * mult);
      let sh = Math.round(clipH * mult);
      let tw = Math.round(geom.vw * mult);
      let th = Math.round(geom.vh * mult);
      if (sw % 2 !== 0) sw++;
      if (sh % 2 !== 0) sh++;
      if (tw % 2 !== 0) tw++;
      if (th % 2 !== 0) th++;
      filters.push(`[${curV}]scale=${sw}:${sh}:flags=lanczos[vsup]`);
      filters.push(
        `[vsup]crop=w='${tw}/(${zExpr})':h='${th}/(${zExpr})':x='clip(${sw}*(${fxExpr})-out_w/2,0,${sw}-out_w)':y='clip(${sh}*(${fyExpr})-out_h/2,0,${sh}-out_h)'[vcrop]`
      );
      filters.push(`[vcrop]scale=${geom.vw}:${geom.vh}:flags=bilinear[vinner]`);
      curV = 'vinner';
    } else if (zoomSpec) {
      const sw = isProxy ? Math.round(geom.vw * 1.4) : geom.vw * 2;
      const sh = isProxy ? Math.round(geom.vh * 1.4) : geom.vh * 2;
      const swEven = sw % 2 === 0 ? sw : sw + 1;
      const shEven = sh % 2 === 0 ? sh : sh + 1;
      const { zExpr, fxExpr, fyExpr } = zoomSpec;
      filters.push(`[${curV}]scale=${swEven}:${shEven}:flags=lanczos[vsup]`);
      filters.push(
        `[vsup]crop=w='${swEven}/(${zExpr})':h='${shEven}/(${zExpr})':x='clip(${swEven}*(${fxExpr})-out_w/2,0,${swEven}-out_w)':y='clip(${shEven}*(${fyExpr})-out_h/2,0,${shEven}-out_h)'[vcrop]`
      );
      filters.push(`[vcrop]scale=${geom.vw}:${geom.vh}:flags=bilinear[vinner]`);
      curV = 'vinner';
    }

    // 4g. Rounded corners + Stage Backdrop compositing
    if (useStageWrap) {
      filters.push(`[${curV}]format=rgb24[vrgb]`);
      filters.push(`[${maskIdx}:v]format=gray[vmask]`);
      filters.push(`[vrgb][vmask]alphamerge[vround]`);
      filters.push(
        `[${backdropIdx}:v][vround]overlay=x=${geom.vx}:y=${geom.vy}:shortest=1:format=auto[vstage]`
      );
      curV = 'vstage';
    }

    // 4h. Timed Keystroke HUD, Chapter Pill & Bilingual Caption overlays
    activeOverlays.forEach((ov, idx) => {
      const nextLbl = `vov${idx}`;
      filters.push(
        `[${curV}][${ov.inputIdx}:v]overlay=x=${ov.x}:y=${ov.y}:enable='between(t,${ov.start.toFixed(3)},${ov.end.toFixed(3)})':shortest=1:format=auto[${nextLbl}]`
      );
      curV = nextLbl;
    });

    // 4i. Optional Intro & Outro Motion Cards concatenation
    if (useIntro || useOutro) {
      const vSeq = [];
      const aSeq = [];
      filters.push(`[${curV}]fps=${fps},setsar=1,format=yuv420p[vmain_norm]`);
      if (useIntro) {
        filters.push(
          `[${introInputIdx}:v]scale=${W}:${H}:flags=lanczos,setsar=1,fps=${fps},trim=duration=${introDur.toFixed(3)},setpts=PTS-STARTPTS,fade=t=in:st=0:d=0.35,fade=t=out:st=${Math.max(0, introDur - 0.35).toFixed(3)}:d=0.35,format=yuv420p[vintro]`
        );
        vSeq.push('[vintro]');
        if (includeAudio) {
          filters.push(
            `aevalsrc=0:c=stereo:s=48000:d=${introDur.toFixed(3)},aformat=sample_fmts=fltp:channel_layouts=stereo[aintro]`
          );
          aSeq.push('[aintro]');
        }
      }
      vSeq.push('[vmain_norm]');
      if (includeAudio) aSeq.push(`[${curA}]`);
      if (useOutro) {
        filters.push(
          `[${outroInputIdx}:v]scale=${W}:${H}:flags=lanczos,setsar=1,fps=${fps},trim=duration=${outroDur.toFixed(3)},setpts=PTS-STARTPTS,fade=t=in:st=0:d=0.35,fade=t=out:st=${Math.max(0, outroDur - 0.55).toFixed(3)}:d=0.55,format=yuv420p[voutro]`
        );
        vSeq.push('[voutro]');
        if (includeAudio) {
          filters.push(
            `aevalsrc=0:c=stereo:s=48000:d=${outroDur.toFixed(3)},aformat=sample_fmts=fltp:channel_layouts=stereo[aoutro]`
          );
          aSeq.push('[aoutro]');
        }
      }
      if (includeAudio) {
        const pairs = vSeq.map((v, i) => `${v}${aSeq[i]}`).join('');
        filters.push(`${pairs}concat=n=${vSeq.length}:v=1:a=1[vfull][afull]`);
        curV = 'vfull';
        curA = 'afull';
      } else {
        filters.push(`${vSeq.join('')}concat=n=${vSeq.length}:v=1:a=0[vfull]`);
        curV = 'vfull';
      }
    }

    // 4j. Broadcast Audio Mastering: Vocal Presence + EBU R128 `-16 LUFS` + BGM Sidechain Ducking
    let finalAudioLbl = '';
    if (includeAudio) {
      const voiceChain = ['highpass=f=75'];
      if (params.voice_boost) {
        voiceChain.push('acompressor=threshold=-20dB:ratio=2.4:attack=15:release=180:makeup=2');
      }
      if (params.loudnorm !== false && anySourceHasAudio && !isProxy) {
        voiceChain.push('loudnorm=I=-16:TP=-1.5:LRA=9');
      }
      voiceChain.push('aresample=48000', 'aformat=sample_fmts=fltp:channel_layouts=stereo');

      if (!bgmFile || bgmPasses <= 0) {
        filters.push(`[${curA}]${voiceChain.join(',')},alimiter=limit=0.96[amaster]`);
        finalAudioLbl = 'amaster';
      } else {
        const xfadeBgm = Math.min(3.0, bgmPassLen * 0.25);
        for (let b = 0; b < bgmPasses; b++) {
          filters.push(
            `[${bgmStartIdx + b}:a]atrim=0:${bgmPassLen.toFixed(3)},asetpts=PTS-STARTPTS,aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo[bgmp${b}]`
          );
        }
        let prevBgm = 'bgmp0';
        for (let b = 1; b < bgmPasses; b++) {
          const nextBgm = `bgmm${b}`;
          filters.push(`[${prevBgm}][bgmp${b}]acrossfade=d=${xfadeBgm.toFixed(2)}:c1=tri:c2=tri[${nextBgm}]`);
          prevBgm = nextBgm;
        }
        const bgmVol = Math.max(0.02, Math.min(1.0, Number(params.bgm_volume ?? 0.22)));
        const fadeOutSt = Math.max(0, totalFullDur - 2.4);
        filters.push(
          `[${prevBgm}]atrim=0:${totalFullDur.toFixed(3)},asetpts=PTS-STARTPTS,volume=${bgmVol.toFixed(3)},afade=t=in:st=0:d=1.4,afade=t=out:st=${fadeOutSt.toFixed(3)}:d=2.4[bgmbed]`
        );

        if (anySourceHasAudio && params.bgm_ducking !== false) {
          filters.push(`[${curA}]${voiceChain.join(',')},asplit=2[vmain][vside]`);
          filters.push(
            `[bgmbed][vside]sidechaincompress=threshold=0.018:ratio=4.2:attack=80:release=520:makeup=1[bgmduck]`
          );
          filters.push(
            `[vmain][bgmduck]amix=inputs=2:duration=first:normalize=0:dropout_transition=0,alimiter=limit=0.96[amaster]`
          );
        } else if (anySourceHasAudio) {
          filters.push(`[${curA}]${voiceChain.join(',')}[vmain]`);
          filters.push(
            `[vmain][bgmbed]amix=inputs=2:duration=first:normalize=0:dropout_transition=0,alimiter=limit=0.96[amaster]`
          );
        } else {
          filters.push(`[bgmbed]alimiter=limit=0.96[amaster]`);
        }
        finalAudioLbl = 'amaster';
      }
    }

    // Optional In..Out sub-range trim
    let exportDur = totalFullDur;
    if (hasSubRange && effMode !== 'snapshot') {
      const rIn = hasIn ? Math.max(0, Number(rawIn)) : 0;
      const rOut = hasOut ? Math.min(totalFullDur, Math.max(rIn + 0.25, Number(rawOut))) : totalFullDur;
      exportDur = rOut - rIn;
      filters.push(`[${curV}]trim=start=${rIn.toFixed(3)}:end=${rOut.toFixed(3)},setpts=PTS-STARTPTS[vsub]`);
      curV = 'vsub';
      if (finalAudioLbl) {
        filters.push(`[${finalAudioLbl}]atrim=start=${rIn.toFixed(3)}:end=${rOut.toFixed(3)},asetpts=PTS-STARTPTS[asub]`);
        finalAudioLbl = 'asub';
      }
    }

    const stamp = new Date()
      .toISOString()
      .replace(/[-:]/g, '')
      .replace(/\..+/, '')
      .replace('T', '-');
    const baseTitle = (params.title || primaryMeta.title || 'reel-export').replace(/[^\w\u4e00-\u9fa5.-]+/g, '-');

    // 5. Execute output target (`snapshot`, `gif`, `proxy`, or `mp4`)
    if (effMode === 'snapshot') {
      const snapSec = Math.max(0, Math.min(Math.max(0, mainStageDur - 0.04), Number(params.at_sec || 0)));
      const outFile = params.out_path
        ? path.resolve(params.out_path)
        : path.join(exportDir, `${baseTitle}-snapshot-${stamp}.png`);
      const res = await runProc(FFMPEG, [
        '-y', '-hide_banner', '-loglevel', 'error',
        ...ffInputs,
        '-filter_complex', filters.join(';'),
        '-map', `[${curV}]`,
        '-ss', snapSec.toFixed(3),
        '-frames:v', '1',
        outFile,
      ]);
      if (res.code !== 0) {
        throw new Error(`Snapshot render failed: ${res.stderr.slice(0, 320)}`);
      }
      const copied = params.copy_clipboard !== false ? copyFileToClipboard(outFile) : false;
      emitEvent('export_progress', { percent: 100, stage: 'done', file: outFile });
      return { file: outFile, width: W, height: H, copied };
    }

    if (effMode === 'gif') {
      const maxBytes = Number(params.gif_max_bytes ?? 12_000_000);
      let gifW = Math.min(W, Number(params.gif_width || 880));
      let gifFps = Math.min(fps, Number(params.gif_fps || 15));
      const outFile = params.out_path
        ? path.resolve(params.out_path)
        : path.join(exportDir, `${baseTitle}-${stamp}.gif`);

      for (let attempt = 0; attempt < 3; attempt++) {
        emitEvent('export_progress', { percent: 30 + attempt * 20, stage: 'encoding_gif' });
        const gifFilters = [
          ...filters,
          `[${curV}]trim=duration=${exportDur.toFixed(3)},setpts=PTS-STARTPTS,fps=${gifFps},scale=${gifW}:-2:flags=lanczos,split[g0][g1];[g0]palettegen=stats_mode=diff:max_colors=256[pal];[g1][pal]paletteuse=dither=bayer:bayer_scale=3:diff_mode=rectangle[gifout]`,
        ];
        const res = await runProc(FFMPEG, [
          '-y', '-hide_banner', '-loglevel', 'error',
          ...ffInputs,
          '-filter_complex', gifFilters.join(';'),
          '-map', '[gifout]',
          '-t', exportDur.toFixed(3),
          outFile,
        ]);
        if (res.code !== 0) {
          throw new Error(`GIF export failed: ${res.stderr.slice(0, 320)}`);
        }
        const bytes = fs.statSync(outFile).size;
        if (maxBytes <= 0 || bytes <= maxBytes || gifW <= 560) break;
        gifW = Math.max(560, Math.round((gifW * 0.78) / 2) * 2);
        gifFps = Math.max(10, gifFps - 3);
      }

      const copied = params.copy_clipboard !== false ? copyFileToClipboard(outFile) : false;
      const szMb = Math.round((fs.statSync(outFile).size / (1024 * 1024)) * 100) / 100;
      emitEvent('export_progress', { percent: 100, stage: 'done', file: outFile });
      return { file: outFile, width: gifW, fps: gifFps, size_mb: szMb, duration: Math.round(exportDur * 100) / 100, copied };
    }

    // MP4 / Proxy Master Render + Embedded FFMETADATA Chapters + Sidecar `.srt` & `chapters.txt`
    filters.push(`[${curV}]format=yuv420p[vfinal]`);
    const suffix = isProxy ? `-proxy-${stamp}.mp4` : `-${stamp}.mp4`;
    const outFile = params.out_path
      ? path.resolve(params.out_path)
      : path.join(exportDir, `${baseTitle}${suffix}`);

    // Build FFMETADATA1 chapters file
    const chapterEntries = [];
    if (useIntro) {
      chapterEntries.push({ start: 0, title: `Intro · ${params.title || primaryMeta.title}` });
    }
    for (const mk of markers) {
      const ms = introDur + Math.max(0, Number(mk.sec ?? mk.start ?? 0));
      if (ms < totalFullDur - 0.1) {
        chapterEntries.push({ start: ms, title: String(mk.label) });
      }
    }
    if (useOutro) {
      chapterEntries.push({ start: introDur + mainStageDur, title: 'Outro' });
    }
    chapterEntries.sort((a, b) => a.start - b.start);

    let metaInputIdx = -1;
    let chaptersTxtFile = '';
    if (chapterEntries.length > 0 && !isProxy) {
      const metaFile = path.join(scratchDir, 'ffmetadata.txt');
      const mLines = [';FFMETADATA1\n', `title=${params.title || primaryMeta.title}\n`];
      const cLines = [];
      for (let i = 0; i < chapterEntries.length; i++) {
        const cs = chapterEntries[i].start;
        const ce = i + 1 < chapterEntries.length ? chapterEntries[i + 1].start : exportDur;
        if (ce <= cs + 0.05) continue;
        mLines.push(
          `[CHAPTER]\nTIMEBASE=1/1000\nSTART=${Math.round(cs * 1000)}\nEND=${Math.round(ce * 1000)}\ntitle=${chapterEntries[i].title}\n`
        );
        cLines.push(`${formatMmSs(cs)} ${chapterEntries[i].title}\n`);
      }
      fs.writeFileSync(metaFile, mLines.join(''), 'utf8');
      metaInputIdx = nextInputIdx++;
      ffInputs.push('-i', metaFile);
      chaptersTxtFile = outFile.replace(/\.mp4$/i, '.chapters.txt');
      fs.writeFileSync(chaptersTxtFile, cLines.join(''), 'utf8');
    }

    let srtFile = '';
    if (captions.length > 0 && !isProxy) {
      srtFile = outFile.replace(/\.mp4$/i, '.srt');
      const shiftedCaps = captions.map((c) => ({
        start: introDur + Number(c.start || 0),
        end: introDur + Number(c.end || 0),
        primary: c.primary,
        secondary: params.bilingual === false ? '' : c.secondary,
      }));
      writeSubtitleFile({ file: srtFile, captions: shiftedCaps });
    }

    const useHevc = params.codec === 'hevc' && probeEncoders().hevc_vt && !isProxy;
    const vCodecArgs = isProxy
      ? hasVideoToolbox()
        ? ['-c:v', 'h264_videotoolbox', '-b:v', '2400k']
        : ['-c:v', 'libx264', '-preset', 'ultrafast', '-crf', '25']
      : useHevc
        ? ['-c:v', 'hevc_videotoolbox', '-tag:v', 'hvc1', '-b:v', resTier === '4k' ? '16000k' : '7500k']
        : hasVideoToolbox()
          ? ['-c:v', 'h264_videotoolbox', '-b:v', resTier === '4k' ? '20000k' : resTier === '1440p' ? '12000k' : '8500k']
          : ['-c:v', 'libx264', '-preset', 'fast', '-crf', '18', '-x264-params', 'deblock=-1,-1:aq-mode=2'];

    const mapArgs = ['-map', '[vfinal]'];
    if (finalAudioLbl) {
      mapArgs.push('-map', `[${finalAudioLbl}]`, '-c:a', 'aac', '-b:a', '192k', '-ar', '48000', '-ac', '2');
    }
    if (metaInputIdx >= 0) {
      mapArgs.push('-map_metadata', String(metaInputIdx), '-map_chapters', String(metaInputIdx));
    }

    await new Promise((resolve, reject) => {
      const child = spawn(
        FFMPEG,
        [
          '-y', '-hide_banner', '-loglevel', 'error',
          '-progress', 'pipe:1', '-nostats',
          ...ffInputs,
          '-filter_complex', filters.join(';'),
          ...mapArgs,
          ...vCodecArgs,
          '-colorspace', 'bt709', '-color_primaries', 'bt709', '-color_trc', 'bt709',
          '-movflags', '+faststart',
          '-t', exportDur.toFixed(3),
          outFile,
        ],
        { env: CHILD_ENV, stdio: ['ignore', 'pipe', 'pipe'] }
      );
      let errBuf = '';
      let lastPct = 10;
      child.stderr.on('data', (c) => { errBuf += c.toString('utf8'); });
      child.stdout.on('data', (c) => {
        const txt = c.toString('utf8');
        const m = txt.match(/out_time_us=(\d+)/);
        if (m) {
          const sec = Number(m[1]) / 1e6;
          const pct = Math.min(98, Math.max(12, Math.round((sec / Math.max(0.2, exportDur)) * 100)));
          if (pct >= lastPct + 3) {
            lastPct = pct;
            emitEvent('export_progress', { percent: pct, stage: isProxy ? 'encoding_proxy' : 'encoding_mp4' });
          }
        }
      });
      child.on('error', reject);
      child.on('close', (code) => {
        if (code === 0 && fs.existsSync(outFile)) resolve();
        else reject(new Error(`MP4 export failed (${code}): ${errBuf.slice(0, 420)}`));
      });
    });

    const copied = Boolean(params.copy_clipboard) && !isProxy ? copyFileToClipboard(outFile) : false;
    const szMb = Math.round((fs.statSync(outFile).size / (1024 * 1024)) * 100) / 100;
    emitEvent('export_progress', { percent: 100, stage: 'done', file: outFile });
    return {
      file: outFile,
      srt_file: srtFile || null,
      chapters_file: chaptersTxtFile || null,
      proxy: isProxy,
      width: W,
      height: H,
      fps,
      duration: Math.round(exportDur * 100) / 100,
      size_mb: szMb,
      has_audio: Boolean(finalAudioLbl),
      copied,
    };
  } finally {
    try {
      fs.rmSync(scratchDir, { recursive: true, force: true });
    } catch { /* ignore */ }
  }
}

async function exportDualCovers(params = {}) {
  const srcFile = path.resolve(params.source_file || '');
  if (!fs.existsSync(srcFile)) {
    throw new Error(`Source media missing: ${srcFile}`);
  }
  const meta = await analyzeAndExtract(srcFile);
  const atSec = Math.max(0, Math.min(Math.max(0, meta.duration - 0.05), Number(params.at_sec || 0)));
  const coverStyle = String(params.cover_style || 'editorial');
  const exportDir = ensureDir(
    params.export_dir ? path.resolve(params.export_dir) : path.join(HOME, 'Movies', 'Reel')
  );
  const scratchDir = fs.mkdtempSync(path.join(os.tmpdir(), 'reel-cover-'));
  const stamp = new Date()
    .toISOString()
    .replace(/[-:]/g, '')
    .replace(/\..+/, '')
    .replace('T', '-');
  const baseTitle = (params.title || meta.title || 'reel-cover').replace(/[^\w\u4e00-\u9fa5.-]+/g, '-');

  try {
    const rawFrame = path.join(scratchDir, 'hero_frame.png');
    const fr = await runProc(FFMPEG, [
      '-y', '-hide_banner', '-loglevel', 'error',
      '-ss', atSec.toFixed(3),
      '-i', srcFile,
      '-frames:v', '1',
      rawFrame,
    ]);
    if (fr.code !== 0) {
      throw new Error(`Cover frame extraction failed: ${fr.stderr.slice(0, 240)}`);
    }

    const specs = [
      { ratio: '16x9', W: 1920, H: 1080, out: path.join(exportDir, `${baseTitle}-cover-16x9-${stamp}.png`) },
      { ratio: '4x3', W: 1440, H: 1080, out: path.join(exportDir, `${baseTitle}-cover-4x3-${stamp}.png`) },
    ];
    const outputs = [];

    for (const sp of specs) {
      if (coverStyle === 'editorial' && RSVG) {
        const svg = makeEditorialCoverSvg(sp.ratio, rawFrame, {
          badge: params.cover_badge || 'EMACS GFX · REEL',
          title: params.cover_title || params.title || meta.title,
          subtitle: params.cover_subtitle || '产品级录屏包装与多轨剪辑工作台',
          foot: params.cover_foot || 'github.com/emacs-gfx/emacs-gfx',
        });
        const ok = await renderSvgToPng(svg, sp.out, sp.W, sp.H);
        if (ok) {
          outputs.push({ ratio: sp.ratio, style: 'editorial', file: sp.out, width: sp.W, height: sp.H });
          continue;
        }
      }

      const topInset = Math.round(sp.H * 0.30);
      const padX = Math.round(sp.W * 0.065);
      const padBot = Math.round(sp.H * 0.055);
      const barH = 30;
      const availW = sp.W - padX * 2;
      const availH = sp.H - topInset - padBot - barH;
      const srcRatio = meta.width / Math.max(1, meta.height);
      let vw = availW;
      let vh = Math.round(vw / srcRatio);
      if (vh > availH) {
        vh = availH;
        vw = Math.round(vh * srcRatio);
      }
      if (vw % 2 !== 0) vw -= 1;
      if (vh % 2 !== 0) vh -= 1;
      const fx = Math.round((sp.W - vw) * 0.5);
      const fy = topInset;

      const bgPng = path.join(scratchDir, `bg_${sp.ratio}.png`);
      const maskPng = path.join(scratchDir, `mask_${sp.ratio}.png`);
      const textPng = path.join(scratchDir, `txt_${sp.ratio}.png`);

      renderStageBackdropPng(
        bgPng,
        sp.W,
        sp.H,
        { x: fx, y: fy, w: vw, h: vh + barH, barH },
        {
          wallpaper_id: params.wallpaper_id || 'obsidian',
          radius: 18,
          shadow: 'cinema',
          window_bar: true,
        }
      );
      renderRoundedMaskPng(maskPng, vw, vh, 0, 18);
      await renderTextOverlays(
        [
          {
            out: textPng,
            kind: 'cover',
            width: sp.W,
            height: sp.H,
            primary: String(params.cover_title || params.title || meta.title || 'Reel Product Showcase'),
            secondary: String(params.cover_subtitle || '60 FPS GPU Screen Recording & Motion Packaging'),
            badge: String(params.cover_badge || 'EMACS GFX · REEL'),
          },
        ],
        scratchDir
      );

      const fc = [
        `[1:v]scale=${vw}:${vh}:flags=lanczos,format=rgb24[fv]`,
        `[2:v]format=gray[fm]`,
        `[fv][fm]alphamerge[fr]`,
        `[0:v][fr]overlay=x=${fx}:y=${fy + barH}:format=auto[s1]`,
        `[s1][3:v]overlay=x=0:y=0:format=auto[cout]`,
      ].join(';');

      const cr = await runProc(FFMPEG, [
        '-y', '-hide_banner', '-loglevel', 'error',
        '-i', bgPng, '-i', rawFrame, '-i', maskPng, '-i', textPng,
        '-filter_complex', fc,
        '-map', '[cout]', '-frames:v', '1',
        sp.out,
      ]);
      if (cr.code !== 0) {
        throw new Error(`Cover ${sp.ratio} render failed: ${cr.stderr.slice(0, 260)}`);
      }
      outputs.push({ ratio: sp.ratio, style: 'cinema', file: sp.out, width: sp.W, height: sp.H });
    }

    const copied = params.copy_clipboard !== false && outputs[0]
      ? copyFileToClipboard(outputs[0].file)
      : false;
    return { covers: outputs, copied };
  } finally {
    try {
      fs.rmSync(scratchDir, { recursive: true, force: true });
    } catch { /* ignore */ }
  }
}

/** Storyboard 3x3 Contact QA Sheet (Adapted from `product-video.py` `generate_raw_qa_sheet`). */
async function exportQaSheet(params = {}) {
  const targetFile = path.resolve(params.video_file || params.source_file || '');
  if (!fs.existsSync(targetFile)) {
    throw new Error(`Video missing for QA contact sheet: ${targetFile}`);
  }
  const pr = await runProc(FFPROBE, [
    '-v', 'quiet', '-print_format', 'json', '-show_format', '-show_streams', targetFile,
  ]);
  if (pr.code !== 0) throw new Error('ffprobe failed on QA target');
  const info = JSON.parse(pr.stdout.toString('utf8') || '{}');
  const vs = (info.streams || []).find((s) => s.codec_type === 'video') || {};
  const as = (info.streams || []).find((s) => s.codec_type === 'audio');
  const dur = Math.max(0.5, Number(info.format?.duration || vs.duration || 10.0));

  const exportDir = ensureDir(
    params.export_dir ? path.resolve(params.export_dir) : path.join(HOME, 'Movies', 'Reel')
  );
  const stamp = new Date().toISOString().replace(/[-:]/g, '').replace(/\..+/, '').replace('T', '-');
  const baseName = path.basename(targetFile, path.extname(targetFile));
  const outPng = params.out_path
    ? path.resolve(params.out_path)
    : path.join(exportDir, `${baseName}-qa-sheet-${stamp}.png`);
  const scratchDir = fs.mkdtempSync(path.join(os.tmpdir(), 'reel-qa-'));

  try {
    const cols = 3;
    const rows = 3;
    const count = cols * rows;
    const cellW = 580;
    const cellH = 326;
    const thumbs = [];

    for (let i = 0; i < count; i++) {
      const t = Math.min(dur - 0.05, Math.max(0.05, ((i + 0.5) / count) * dur));
      const p = path.join(scratchDir, `t_${i}.png`);
      await runProc(FFMPEG, [
        '-y', '-hide_banner', '-loglevel', 'error',
        '-ss', t.toFixed(3), '-i', targetFile,
        '-vf', `scale=${cellW}:${cellH}:force_original_aspect_ratio=decrease,pad=${cellW}:${cellH}:(ow-iw)/2:(oh-ih)/2:color=#0f172a`,
        '-frames:v', '1',
        p,
      ]);
      thumbs.push({ t, file: p });
    }

    if (RSVG) {
      const W = 1920;
      const H = 1220;
      const gapX = 44;
      const gapY = 48;
      const x0 = Math.round((W - (cols * cellW + (cols - 1) * gapX)) * 0.5);
      const y0 = 124;
      const cellsSvg = thumbs
        .map((th, idx) => {
          if (!fs.existsSync(th.file)) return '';
          const r = Math.floor(idx / cols);
          const c = idx % cols;
          const cx = x0 + c * (cellW + gapX);
          const cy = y0 + r * (cellH + gapY);
          const b64 = fs.readFileSync(th.file).toString('base64');
          return `<rect x="${cx - 1}" y="${cy - 1}" width="${cellW + 2}" height="${cellH + 2}" rx="6" fill="#0f172a" stroke="#334155" stroke-width="1.5"/>`
            + `<image href="data:image/png;base64,${b64}" x="${cx}" y="${cy}" width="${cellW}" height="${cellH}"/>`
            + `<rect x="${cx + 8}" y="${cy + 8}" width="92" height="24" rx="5" fill="#090d16" fill-opacity="0.82"/>`
            + `<text x="${cx + 54}" y="${cy + 25}" text-anchor="middle" font-family="PragmataPro, Menlo, monospace" font-size="13" font-weight="600" fill="#e2e8f0">#${idx + 1} · ${formatMmSs(th.t, true)}</text>`;
        })
        .join('');
      const metaLine = `${path.basename(targetFile)}   ·   ${vs.width || '?'}x${vs.height || '?'} (${vs.codec_name || 'h264'})   ·   ${dur.toFixed(2)}s   ·   Audio: ${as ? `${as.codec_name} ${as.sample_rate}Hz` : 'none'}`;
      const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${W}" height="${H}" viewBox="0 0 ${W} ${H}">
  <rect width="${W}" height="${H}" fill="#090d16"/>
  <text x="48" y="54" font-family="PragmataPro, LXGW WenKai, PingFang SC, sans-serif" font-size="24" font-weight="700" fill="#f8fafc">Reel Storyboard &amp; Master QA Sheet</text>
  <text x="48" y="86" font-family="PragmataPro, Menlo, monospace" font-size="15" fill="#94a3b8">${escapeXml(metaLine)}</text>
  ${cellsSvg}
</svg>`;
      if (await renderSvgToPng(svg, outPng, W, H)) {
        return { file: outPng, frames: count, duration: dur };
      }
    }

    // Pure FFmpeg xstack fallback when rsvg-convert is absent
    const valid = thumbs.filter((t) => fs.existsSync(t.file));
    const ins = valid.flatMap((t) => ['-i', t.file]);
    const layout = valid
      .map((_, i) => `${(i % cols) * (cellW + 12)}_${Math.floor(i / cols) * (cellH + 12)}`)
      .join('|');
    const lbls = valid.map((_, i) => `[${i}:v]`).join('');
    await runProc(FFMPEG, [
      '-y', '-hide_banner', '-loglevel', 'error',
      ...ins,
      '-filter_complex', `${lbls}xstack=inputs=${valid.length}:layout=${layout}:fill=#090d16[v]`,
      '-map', '[v]', '-frames:v', '1',
      outPng,
    ]);
    return { file: outPng, frames: valid.length, duration: dur };
  } finally {
    try { fs.rmSync(scratchDir, { recursive: true, force: true }); } catch { /* ignore */ }
  }
}

async function runBatchExportQueue(params = {}) {
  const jobs = Array.isArray(params.jobs) ? params.jobs : [];
  const basePayload = params.base || params;
  if (!jobs.length) {
    throw new Error('Batch render queue has no selected targets');
  }
  const completed = [];
  let lastMasterMp4 = basePayload.video_file || '';

  for (let i = 0; i < jobs.length; i++) {
    const job = jobs[i];
    const kind = String(job.kind || 'mp4');
    const jid = String(job.id || `${kind}-${i + 1}`);
    const label = String(job.label || kind.toUpperCase());
    emitEvent('queue_progress', {
      job_index: i,
      job_count: jobs.length,
      job_id: jid,
      label,
      status: 'running',
      percent: Math.round((i / jobs.length) * 100),
    });

    const merged = {
      ...basePayload,
      copy_clipboard: false,
      ...(job.overrides || {}),
    };
    if (kind === 'qa-sheet' && lastMasterMp4) {
      merged.video_file = lastMasterMp4;
    }

    let res;
    if (kind === 'cover') {
      res = await exportDualCovers(merged);
    } else if (kind === 'qa-sheet') {
      res = await exportQaSheet(merged);
    } else if (kind === 'proxy') {
      res = await composeAndExport(merged, 'proxy');
    } else if (kind === 'gif') {
      res = await composeAndExport(merged, 'gif');
    } else if (kind === 'snapshot') {
      res = await composeAndExport(merged, 'snapshot');
    } else {
      res = await composeAndExport(merged, 'mp4');
      if (res?.file && merged.aspect !== '9:16') {
        lastMasterMp4 = res.file;
      } else if (res?.file && !lastMasterMp4) {
        lastMasterMp4 = res.file;
      }
    }

    const primaryFile = res?.file || res?.covers?.[0]?.file || '';
    completed.push({
      job_id: jid,
      kind,
      label,
      file: primaryFile,
      data: res,
    });

    emitEvent('queue_progress', {
      job_index: i + 1,
      job_count: jobs.length,
      job_id: jid,
      label,
      status: 'done',
      file: primaryFile,
      percent: Math.round(((i + 1) / jobs.length) * 100),
    });
  }

  return { count: completed.length, items: completed };
}

// ---------------------------------------------------------------------------
// NDJSON RPC Dispatcher
// ---------------------------------------------------------------------------

async function dispatch(op, params = {}) {
  switch (op) {
    case 'ping':
      return { pong: true, ts: Date.now() };
    case 'env_check':
      return {
        ffmpeg: FFMPEG,
        ffprobe: FFPROBE,
        mpv: MPV_BIN,
        rsvg: RSVG,
        screencast: SCREENCAST,
        swiftc: SWIFTC,
        whisper: WHISPER_CLI,
        has_whisper: whisperEngine.available(),
        whisper_model: whisperEngine.modelPath() || '',
        hw_videotoolbox: hasVideoToolbox(),
        hevc_videotoolbox: probeEncoders().hevc_vt,
        cache_dir: cacheRoot,
        state_dir: stateDir,
      };
    case 'ensure_demo':
      return ensureDemoMedia();
    case 'ensure_demo_bgm':
      return ensureDemoBgm();
    case 'probe_import':
      return analyzeAndExtract(params.file, params);
    case 'probe_audio':
      return probeAudioFile(params.file);
    case 'extract_frame':
      return extractExactFrame(params);
    case 'parse_subtitles':
      return parseSubtitleFile(params);
    case 'write_subtitles':
      return writeSubtitleFile(params);
    case 'auto_captions':
      return autoGenerateCaptions(params);
    case 'transcribe_timeline':
      return whisperEngine.transcribeTimeline(params);
    case 'synthesize_telemetry':
      return telemetryEngine.synthesizeFromTelemetry(params);
    case 'analyze_scopes':
      return scopesEngine.analyzeScopes(params);
    case 'list_luts':
      return { luts: scopesEngine.ensureStudioLuts() };
    case 'save_project':
      return saveProjectSnapshot(params);
    case 'load_project':
      return loadProjectSnapshot(params);
    case 'list_projects':
      return listProjectSnapshots();
    case 'player_sync':
      return syncMonitorPlayer(params);
    case 'player_quit':
      return quitMonitorPlayer();
    case 'list_targets':
      return listCaptureTargets();
    case 'record_start':
      return startRecording(params);
    case 'record_stop':
      return stopRecording();
    case 'export_video':
      return composeAndExport(params, 'mp4');
    case 'export_proxy':
      return composeAndExport(params, 'proxy');
    case 'export_gif':
      return composeAndExport(params, 'gif');
    case 'export_snapshot':
      return composeAndExport(params, 'snapshot');
    case 'export_cover':
      return exportDualCovers(params);
    case 'export_qa_sheet':
      return exportQaSheet(params);
    case 'batch_export':
      return runBatchExportQueue(params);
    default:
      throw new Error(`Unknown reel-worker operation: ${op}`);
  }
}

process.on('exit', () => {
  frameEngine.stop();
  const sockPath = resolveMpvSock();
  if (process.platform !== 'win32' && fs.existsSync(sockPath)) {
    try {
      const sock = net.createConnection(sockPath);
      sock.on('connect', () => {
        sock.end(JSON.stringify({ command: ['quit'] }) + '\n');
      });
      sock.on('error', () => {});
    } catch { /* ignore */ }
  }
});

const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', async (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  let req;
  try {
    req = JSON.parse(trimmed);
  } catch {
    return;
  }
  const id = req.id;
  try {
    const data = await dispatch(req.op, req.params || {});
    sendLine({ id, ok: true, data });
  } catch (err) {
    sendLine({ id, ok: false, error: err?.message || String(err) });
  }
});
