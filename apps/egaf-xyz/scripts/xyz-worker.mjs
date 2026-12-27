#!/usr/bin/env node
// Self-contained Keep-Alive NDJSON worker for `egaf-xyz' (zero npm dependencies).
// Handles Xiaoyuzhou FM official Web QR OAuth login, macOS App container credential
// import, token auto-refresh, guest `__NEXT_DATA__' fallback, discovery/charts/inbox/
// subscriptions/search/comments/highlights/transcripts/cloud-queue/progress sync,
// `mpv' daemon & IPC podcast playback (variable speed + resume seek), and resumable
// local episode downloads using only Node.js >= 18 standard library modules.

import crypto from 'node:crypto';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { execFile, spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import zlib from 'node:zlib';

const API_BASE = process.env.XYZ_API_BASE_URL || 'https://api.xiaoyuzhoufm.com';
const WEB_API_BASE = process.env.XYZ_WEB_API_BASE_URL || 'https://web-api.xiaoyuzhoufm.com';
const WEB_SITE_BASE = process.env.XYZ_WEB_SITE_BASE_URL || 'https://www.xiaoyuzhoufm.com';
const APP_UA = 'Xiaoyuzhou/2.99.1(android 28)';
const BROWSER_UA =
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';
const QR_MIDWAY_APP_ID = 'v6worU4NnWyL';
const CN_OFFSET_MS = 8 * 3600 * 1000;

// CLI args: node xyz-worker.mjs [--quit-mpv] [--state-dir DIR] [--mpv-sock PATH] [--mpv-bin BIN]
let defaultStateDir = path.join(os.homedir(), '.emacs.d', 'egaf-xyz');
let defaultMpvSock = '';
let mpvBinary = 'mpv';
let cliQuitMpv = false;
for (let i = 2; i < process.argv.length; i++) {
  const a = process.argv[i];
  if (a === '--quit-mpv') cliQuitMpv = true;
  else if (a === '--state-dir' && process.argv[i + 1]) defaultStateDir = process.argv[++i];
  else if (a === '--mpv-sock' && process.argv[i + 1]) defaultMpvSock = process.argv[++i];
  else if (a === '--mpv-bin' && process.argv[i + 1]) mpvBinary = process.argv[++i];
}

function resolveMpvSock(stateDir) {
  if (defaultMpvSock) return defaultMpvSock;
  if (process.platform === 'win32') {
    const user = (os.userInfo().username || 'user').replace(/[^a-zA-Z0-9_-]/g, '_');
    return `\\\\.\\pipe\\egaf-xyz-mpv-${user}`;
  }
  const cand = path.join(stateDir, 'mpv.sock');
  if (Buffer.byteLength(cand, 'utf8') < 96) return cand;
  const uid = typeof process.getuid === 'function' ? process.getuid() : 'u';
  const shortDir = path.join(os.tmpdir(), `egaf-xyz-${uid}`);
  fs.mkdirSync(shortDir, { recursive: true, mode: 0o700 });
  return path.join(shortDir, 'mpv.sock');
}

function ensureStateDir(stateDir) {
  fs.mkdirSync(stateDir, { recursive: true, mode: 0o700 });
}

function readJsonSafe(file, fallback = null) {
  try {
    if (!fs.existsSync(file)) return fallback;
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    return fallback;
  }
}

function writeJsonAtomic(file, obj, mode = 0o600) {
  const dir = path.dirname(file);
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const tmp = `${file}.tmp.${process.pid}.${Date.now()}.${Math.random().toString(16).slice(2, 8)}`;
  try {
    fs.writeFileSync(tmp, JSON.stringify(obj, null, 2), { encoding: 'utf8', mode });
    if (process.platform !== 'win32') {
      try { fs.chmodSync(tmp, mode); } catch { /* ignore */ }
    }
    fs.renameSync(tmp, file);
  } catch (err) {
    try { if (fs.existsSync(tmp)) fs.unlinkSync(tmp); } catch { /* ignore */ }
    throw err;
  }
}

function configPath(stateDir) {
  return path.join(stateDir, 'config.json');
}

function readConfig(stateDir) {
  const raw = readJsonSafe(configPath(stateDir), {}) || {};
  let changed = false;
  if (!raw.deviceId || typeof raw.deviceId !== 'string') {
    raw.deviceId = crypto.randomUUID();
    changed = true;
  }
  if (changed) {
    try { writeJsonAtomic(configPath(stateDir), raw, 0o600); } catch { /* ignore */ }
  }
  return raw;
}

function updateConfig(stateDir, patch) {
  const cur = readConfig(stateDir);
  const next = { ...cur, ...patch };
  if (!next.deviceId) next.deviceId = crypto.randomUUID();
  writeJsonAtomic(configPath(stateDir), next, 0o600);
  return next;
}

function resolveDownloadDir(stateDir, explicitDir) {
  const expandHome = (raw) => {
    const d = String(raw).trim();
    return d.startsWith('~/') || d.startsWith('~\\')
      ? path.join(os.homedir(), d.slice(2))
      : path.resolve(d);
  };
  if (explicitDir && String(explicitDir).trim()) {
    return expandHome(explicitDir);
  }
  const cfg = readConfig(stateDir);
  if (cfg.downloadDir && String(cfg.downloadDir).trim()) {
    return expandHome(cfg.downloadDir);
  }
  return path.join(os.homedir(), 'Music', '小宇宙');
}

function downloadsIndexPath(stateDir) {
  return path.join(stateDir, 'downloads.json');
}

function readDownloadsMap(stateDir) {
  const raw = readJsonSafe(downloadsIndexPath(stateDir), { items: {} });
  return raw && typeof raw.items === 'object' && raw.items ? raw.items : {};
}

function writeDownloadsMap(stateDir, items) {
  writeJsonAtomic(downloadsIndexPath(stateDir), { items }, 0o600);
}

function localFileForEid(stateDir, eid) {
  if (!eid) return '';
  const items = readDownloadsMap(stateDir);
  const rec = items[eid];
  if (rec && rec.file) {
    try {
      if (fs.statSync(rec.file).size > 0) return rec.file;
    } catch {
      /* missing on disk */
    }
  }
  return '';
}

function cnLocalTimeString() {
  const cn = new Date(Date.now() + CN_OFFSET_MS);
  const pad = (n, w = 2) => String(n).padStart(w, '0');
  const y = cn.getUTCFullYear();
  const m = pad(cn.getUTCMonth() + 1);
  const d = pad(cn.getUTCDate());
  const hh = pad(cn.getUTCHours());
  const mm = pad(cn.getUTCMinutes());
  const ss = pad(cn.getUTCSeconds());
  const ms = pad(cn.getUTCMilliseconds(), 3);
  return `${y}-${m}-${d}T${hh}:${mm}:${ss}.${ms}+0800`;
}

function toCnDate(isoStr) {
  if (!isoStr || typeof isoStr !== 'string') return '';
  const ts = Date.parse(isoStr);
  if (!Number.isFinite(ts)) return isoStr.slice(0, 10);
  const cn = new Date(ts + CN_OFFSET_MS);
  const pad = (n) => String(n).padStart(2, '0');
  return `${cn.getUTCFullYear()}-${pad(cn.getUTCMonth() + 1)}-${pad(cn.getUTCDate())}`;
}

function stripHtmlPreview(rawHtml, maxLen = 140) {
  if (!rawHtml || typeof rawHtml !== 'string') return '';
  const text = rawHtml
    .replace(/<style[\s\S]*?<\/style>/gi, ' ')
    .replace(/<script[\s\S]*?<\/script>/gi, ' ')
    .replace(/<[^>]+>/g, ' ')
    .replace(/&nbsp;/gi, ' ')
    .replace(/&amp;/gi, '&')
    .replace(/&lt;/gi, '<')
    .replace(/&gt;/gi, '>')
    .replace(/&quot;/gi, '"')
    .replace(/&#39;/gi, "'")
    .replace(/\s+/g, ' ')
    .trim();
  return text.length > maxLen ? `${text.slice(0, maxLen)}…` : text;
}

function encodeCursor(raw) {
  if (raw === null || raw === undefined || raw === false || raw === '') return null;
  return JSON.stringify(raw);
}

function decodeCursor(token) {
  if (token === null || token === undefined || token === false || token === '') return null;
  if (typeof token !== 'string') return token;
  try {
    return JSON.parse(token);
  } catch {
    return token;
  }
}

function normalizeClapWaveform(rawClapRes, durationSec, binCount = 40) {
  const inner = rawClapRes?.data?.data || rawClapRes?.data || rawClapRes || {};
  const epClaps = Array.isArray(inner?.episodeClaps) ? inner.episodeClaps : null;
  const dur = Math.max(1, Number(durationSec || 1));
  if (epClaps && epClaps.length > 0) {
    const counts = epClaps.map((x) => Math.max(0, Number(x?.count ?? x ?? 0)));
    const bins = [];
    for (let i = 0; i < binCount; i++) {
      const start = Math.floor((i * counts.length) / binCount);
      const end = Math.max(start + 1, Math.floor(((i + 1) * counts.length) / binCount));
      let sum = 0;
      for (let j = start; j < end && j < counts.length; j++) sum += counts[j];
      bins.push(Math.round(sum / Math.max(1, end - start)));
    }
    const maxBin = Math.max(0, ...bins);
    const sorted = [...bins].sort((a, b) => a - b);
    const median = sorted[Math.floor(sorted.length / 2)] || 1;
    const claps = [];
    if (maxBin >= 3) {
      for (let i = 0; i < bins.length; i++) {
        if (bins[i] >= Math.max(3, median * 1.65)) {
          claps.push({
            sec: Math.round(((i + 0.5) / binCount) * dur),
            score: bins[i],
          });
        }
      }
    }
    return { clapBins: bins, claps: claps.slice(0, 8) };
  }
  const list = Array.isArray(inner) ? inner : extractItemsArray(rawClapRes);
  const claps = list
    .map((c) => ({
      sec: Math.max(0, Math.round(Number(c?.timestamp ?? c?.time ?? c?.second ?? 0))),
      score: Number(c?.count ?? c?.score ?? c?.weight ?? 1),
    }))
    .filter((c) => Number.isFinite(c.sec) && c.score > 0)
    .sort((a, b) => a.sec - b.sec);
  const bins = new Array(binCount).fill(1);
  for (const c of claps) {
    const idx = Math.min(binCount - 1, Math.max(0, Math.floor((c.sec / dur) * binCount)));
    bins[idx] += c.score;
  }
  return { clapBins: bins, claps };
}

// ---------------------------------------------------------------------------
// Zero-Dependency QR Code (Versions 1..10, EC Level L, Byte Mode) -> PNG Writer
// ---------------------------------------------------------------------------

const QR_V_SPECS = [
  null,
  [1, 19, 7, 1, 19, 0, 0, []],
  [2, 34, 10, 1, 34, 0, 0, [6, 18]],
  [3, 55, 15, 1, 55, 0, 0, [6, 22]],
  [4, 80, 20, 1, 80, 0, 0, [6, 26]],
  [5, 108, 26, 1, 108, 0, 0, [6, 30]],
  [6, 136, 18, 2, 68, 0, 0, [6, 34]],
  [7, 156, 20, 2, 78, 0, 0, [6, 22, 38]],
  [8, 194, 24, 2, 97, 0, 0, [6, 24, 42]],
  [9, 232, 30, 2, 116, 0, 0, [6, 26, 46]],
  [10, 274, 18, 2, 68, 2, 69, [6, 28, 50]],
];

const GF_EXP = new Uint8Array(512);
const GF_LOG = new Uint8Array(256);
(() => {
  let x = 1;
  for (let i = 0; i < 255; i++) {
    GF_EXP[i] = x;
    GF_LOG[x] = i;
    x <<= 1;
    if (x & 0x100) x ^= 0x11d;
  }
  for (let i = 255; i < 512; i++) GF_EXP[i] = GF_EXP[i - 255];
})();

function gfMul(a, b) {
  return a === 0 || b === 0 ? 0 : GF_EXP[GF_LOG[a] + GF_LOG[b]];
}

function rsGeneratorPoly(degree) {
  let poly = [1];
  for (let i = 0; i < degree; i++) {
    const next = new Array(poly.length + 1).fill(0);
    const root = GF_EXP[i];
    for (let j = 0; j < poly.length; j++) {
      next[j] ^= poly[j];
      next[j + 1] ^= gfMul(poly[j], root);
    }
    poly = next;
  }
  return poly;
}

function rsRemainder(data, degree) {
  const gen = rsGeneratorPoly(degree);
  const rem = new Uint8Array(degree);
  for (const byte of data) {
    const factor = byte ^ rem[0];
    rem.copyWithin(0, 1);
    rem[degree - 1] = 0;
    for (let i = 0; i < degree; i++) {
      rem[i] ^= gfMul(gen[i + 1], factor);
    }
  }
  return rem;
}

function qrFormatBits(ecBits, mask) {
  const data = (ecBits << 3) | mask;
  let rem = data << 10;
  for (let i = 14; i >= 10; i--) {
    if ((rem >> i) & 1) rem ^= 0x537 << (i - 10);
  }
  return ((data << 10) | rem) ^ 0x5412;
}

function qrVersionBits(ver) {
  let rem = ver << 12;
  for (let i = 17; i >= 12; i--) {
    if ((rem >> i) & 1) rem ^= 0x1f25 << (i - 12);
  }
  return (ver << 12) | rem;
}

function encodeQrMatrix(text) {
  const payload = Buffer.from(text, 'utf8');
  let spec = null;
  for (let v = 1; v <= 10; v++) {
    const s = QR_V_SPECS[v];
    const lenBits = v <= 9 ? 8 : 16;
    const availBytes = Math.floor((s[1] * 8 - 4 - lenBits) / 8);
    if (payload.length <= availBytes) {
      spec = s;
      break;
    }
  }
  if (!spec) throw new Error('QR payload exceeds capacity');
  const [ver, totalData, ecLen, b1, d1, b2, d2, aligns] = spec;
  const bits = [];
  const pushBits = (val, n) => {
    for (let i = n - 1; i >= 0; i--) bits.push((val >> i) & 1);
  };
  pushBits(0b0100, 4);
  pushBits(payload.length, ver <= 9 ? 8 : 16);
  for (const b of payload) pushBits(b, 8);
  const maxBits = totalData * 8;
  pushBits(0, Math.min(4, maxBits - bits.length));
  while (bits.length % 8 !== 0) bits.push(0);
  const dataBytes = new Uint8Array(totalData);
  for (let i = 0; i < bits.length / 8; i++) {
    let v = 0;
    for (let j = 0; j < 8; j++) v = (v << 1) | bits[i * 8 + j];
    dataBytes[i] = v;
  }
  let padIdx = 0;
  for (let i = bits.length / 8; i < totalData; i++) {
    dataBytes[i] = padIdx++ % 2 === 0 ? 0xec : 0x11;
  }

  const blocks = [];
  const ecBlocks = [];
  let offset = 0;
  for (let i = 0; i < b1; i++) {
    const blk = dataBytes.slice(offset, offset + d1);
    offset += d1;
    blocks.push(blk);
    ecBlocks.push(rsRemainder(blk, ecLen));
  }
  for (let i = 0; i < b2; i++) {
    const blk = dataBytes.slice(offset, offset + d2);
    offset += d2;
    blocks.push(blk);
    ecBlocks.push(rsRemainder(blk, ecLen));
  }
  const codewords = [];
  const maxD = Math.max(d1, d2);
  for (let i = 0; i < maxD; i++) {
    for (const blk of blocks) if (i < blk.length) codewords.push(blk[i]);
  }
  for (let i = 0; i < ecLen; i++) {
    for (const ec of ecBlocks) codewords.push(ec[i]);
  }

  const size = ver * 4 + 17;
  const grid = Array.from({ length: size }, () => new Uint8Array(size));
  const isFunc = Array.from({ length: size }, () => new Uint8Array(size));
  const setFn = (r, c, dark) => {
    if (r >= 0 && r < size && c >= 0 && c < size) {
      grid[r][c] = dark ? 1 : 0;
      isFunc[r][c] = 1;
    }
  };
  const placeFinder = (top, left) => {
    for (let dr = -1; dr <= 7; dr++) {
      for (let dc = -1; dc <= 7; dc++) {
        const inOuter = dr >= 0 && dr <= 6 && dc >= 0 && dc <= 6;
        const onRing = dr === 0 || dr === 6 || dc === 0 || dc === 6;
        const inCore = dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4;
        setFn(top + dr, left + dc, inOuter && (onRing || inCore));
      }
    }
  };
  placeFinder(0, 0);
  placeFinder(0, size - 7);
  placeFinder(size - 7, 0);
  for (let i = 8; i < size - 8; i++) {
    setFn(6, i, i % 2 === 0);
    setFn(i, 6, i % 2 === 0);
  }
  for (const r of aligns) {
    for (const c of aligns) {
      if ((r === 6 && c === 6) || (r === 6 && c === size - 7) || (r === size - 7 && c === 6)) continue;
      for (let dr = -2; dr <= 2; dr++) {
        for (let dc = -2; dc <= 2; dc++) {
          const d = Math.max(Math.abs(dr), Math.abs(dc));
          setFn(r + dr, c + dc, d !== 1);
        }
      }
    }
  }
  for (let i = 0; i <= 8; i++) {
    if (i !== 6) {
      setFn(8, i, false);
      setFn(i, 8, false);
    }
    if (i < 8) {
      setFn(8, size - 1 - i, false);
      setFn(size - 1 - i, 8, false);
    }
  }
  setFn(size - 8, 8, true);
  if (ver >= 7) {
    const vbits = qrVersionBits(ver);
    for (let i = 0; i < 18; i++) {
      const bit = ((vbits >> i) & 1) === 1;
      const a = size - 11 + (i % 3);
      const b = Math.floor(i / 3);
      setFn(b, a, bit);
      setFn(a, b, bit);
    }
  }

  let bitIdx = 0;
  const totalBits = codewords.length * 8;
  let upward = true;
  for (let right = size - 1; right >= 1; right -= 2) {
    if (right === 6) right = 5;
    for (let step = 0; step < size; step++) {
      const r = upward ? size - 1 - step : step;
      for (let dc = 0; dc < 2; dc++) {
        const c = right - dc;
        if (!isFunc[r][c]) {
          let dark = false;
          if (bitIdx < totalBits) {
            dark = ((codewords[bitIdx >> 3] >> (7 - (bitIdx & 7))) & 1) === 1;
            bitIdx++;
          }
          grid[r][c] = dark ? 1 : 0;
        }
      }
    }
    upward = !upward;
  }

  const maskFn = [
    (r, c) => (r + c) % 2 === 0,
    (r, _c) => r % 2 === 0,
    (_r, c) => c % 3 === 0,
    (r, c) => (r + c) % 3 === 0,
    (r, c) => (Math.floor(r / 2) + Math.floor(c / 3)) % 2 === 0,
    (r, c) => ((r * c) % 2) + ((r * c) % 3) === 0,
    (r, c) => (((r * c) % 2) + ((r * c) % 3)) % 2 === 0,
    (r, c) => (((r + c) % 2) + ((r * c) % 3)) % 2 === 0,
  ];
  const writeFormat = (mGrid, mask) => {
    const fbits = qrFormatBits(0b01, mask);
    for (let i = 0; i <= 5; i++) mGrid[8][i] = (fbits >> (14 - i)) & 1;
    mGrid[8][7] = (fbits >> 8) & 1;
    mGrid[8][8] = (fbits >> 7) & 1;
    mGrid[7][8] = (fbits >> 6) & 1;
    for (let i = 0; i < 6; i++) mGrid[5 - i][8] = (fbits >> (5 - i)) & 1;
    for (let i = 0; i < 7; i++) mGrid[size - 1 - i][8] = (fbits >> (14 - i)) & 1;
    for (let i = 0; i < 8; i++) mGrid[8][size - 8 + i] = (fbits >> (7 - i)) & 1;
  };
  const penalty = (g) => {
    let p = 0;
    for (let r = 0; r < size; r++) {
      let runC = 1;
      let runR = 1;
      for (let c = 1; c < size; c++) {
        if (g[r][c] === g[r][c - 1]) {
          if (++runC === 5) p += 3;
          else if (runC > 5) p += 1;
        } else runC = 1;
        if (g[c][r] === g[c - 1][r]) {
          if (++runR === 5) p += 3;
          else if (runR > 5) p += 1;
        } else runR = 1;
      }
    }
    for (let r = 0; r < size - 1; r++) {
      for (let c = 0; c < size - 1; c++) {
        const v = g[r][c];
        if (v === g[r][c + 1] && v === g[r + 1][c] && v === g[r + 1][c + 1]) p += 3;
      }
    }
    return p;
  };

  let bestGrid = null;
  let bestScore = Infinity;
  for (let m = 0; m < 8; m++) {
    const cand = grid.map((row) => Uint8Array.from(row));
    for (let r = 0; r < size; r++) {
      for (let c = 0; c < size; c++) {
        if (!isFunc[r][c] && maskFn[m](r, c)) cand[r][c] ^= 1;
      }
    }
    writeFormat(cand, m);
    const sc = penalty(cand);
    if (sc < bestScore) {
      bestScore = sc;
      bestGrid = cand;
    }
  }
  return bestGrid;
}

const CRC_TABLE = new Uint32Array(256);
for (let n = 0; n < 256; n++) {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  CRC_TABLE[n] = c >>> 0;
}

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type, data) {
  const t = Buffer.from(type, 'ascii');
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length, 0);
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(Buffer.concat([t, data])), 0);
  return Buffer.concat([len, t, data, crc]);
}

function renderQrPngBuffer(text, scale = 8, margin = 2) {
  const matrix = encodeQrMatrix(text);
  const n = matrix.length;
  const dim = (n + margin * 2) * scale;
  const rowStride = 1 + dim * 3;
  const raw = Buffer.alloc(dim * rowStride, 255);
  for (let y = 0; y < dim; y++) {
    const rowOff = y * rowStride;
    raw[rowOff] = 0;
    const mr = Math.floor(y / scale) - margin;
    if (mr < 0 || mr >= n) continue;
    for (let x = 0; x < dim; x++) {
      const mc = Math.floor(x / scale) - margin;
      if (mc >= 0 && mc < n && matrix[mr][mc]) {
        const px = rowOff + 1 + x * 3;
        raw[px] = 15;
        raw[px + 1] = 23;
        raw[px + 2] = 42;
      }
    }
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(dim, 0);
  ihdr.writeUInt32BE(dim, 4);
  ihdr[8] = 8;
  ihdr[9] = 2;
  const sig = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
  const idat = zlib.deflateSync(raw, { level: 6 });
  return Buffer.concat([
    sig,
    pngChunk('IHDR', ihdr),
    pngChunk('IDAT', idat),
    pngChunk('IEND', Buffer.alloc(0)),
  ]);
}

// ---------------------------------------------------------------------------
// Xiaoyuzhou FM Auth & Self-Healing HTTP Client
// ---------------------------------------------------------------------------

function appHeaders(cfg, extra = {}) {
  const headers = {
    Host: 'api.xiaoyuzhoufm.com',
    'User-Agent': APP_UA,
    applicationid: 'app.podcast.cosmos',
    'app-version': '2.99.1',
    'app-buildno': '1362',
    os: 'android',
    'os-version': '28',
    manufacturer: 'Xiaomi',
    model: 'MI 6',
    resolution: '1080x1920',
    market: 'xiaomi',
    webviewversion: '138.0.7204.179',
    'app-permissions': '100100',
    wificonnected: 'true',
    timezone: 'Asia/Shanghai',
    'local-time': cnLocalTimeString(),
    'content-type': 'application/json;charset=utf-8',
    'accept-encoding': 'gzip',
  };
  if (cfg.deviceId) headers['x-jike-device-id'] = cfg.deviceId;
  if (cfg.accessToken) headers['x-jike-access-token'] = cfg.accessToken;
  return { ...headers, ...extra };
}

function qrHeaders() {
  return {
    Origin: 'https://accounts.xiaoyuzhoufm.com',
    Referer: 'https://accounts.xiaoyuzhoufm.com/',
    'User-Agent': BROWSER_UA,
    'Content-Type': 'application/json',
    'x-midway-app-id': QR_MIDWAY_APP_ID,
  };
}

let refreshInFlight = null;

async function refreshToken(stateDir) {
  if (refreshInFlight) return refreshInFlight;
  refreshInFlight = (async () => {
    const cfg = readConfig(stateDir);
    if (!cfg.refreshToken) return { ok: false, definitive: true };
    try {
      // Xiaoyuzhou requires BOTH x-jike-access-token (if present) and x-jike-refresh-token
      const res = await fetch(`${API_BASE}/app_auth_tokens.refresh`, {
        method: 'POST',
        headers: appHeaders(cfg, { 'x-jike-refresh-token': cfg.refreshToken }),
        signal: AbortSignal.timeout(15000),
      });
      let body = null;
      try { body = await res.json(); } catch { body = {}; }
      const nextAccess = res.headers.get('x-jike-access-token') || body?.['x-jike-access-token'] || '';
      const nextRefresh = res.headers.get('x-jike-refresh-token') || body?.['x-jike-refresh-token'] || '';
      if (res.ok && nextAccess) {
        updateConfig(stateDir, {
          accessToken: nextAccess,
          refreshToken: nextRefresh || cfg.refreshToken,
        });
        return { ok: true, definitive: false };
      }
      if (res.status === 401 || res.status === 403) {
        return { ok: false, definitive: true };
      }
      return { ok: false, definitive: false };
    } catch {
      return { ok: false, definitive: false };
    } finally {
      refreshInFlight = null;
    }
  })();
  return refreshInFlight;
}

async function apiRequest(stateDir, pathname, opts = {}) {
  const { method = 'POST', body, extraHeaders = {}, timeoutMs = 15000 } = opts;
  let cfg = readConfig(stateDir);
  if (!cfg.accessToken && !cfg.refreshToken) {
    const err = new Error('尚未登录小宇宙，请点击右上角登录（支持手机扫码或一键导入本机小宇宙 App）');
    err.code = 'NOT_LOGGED_IN';
    throw err;
  }
  if (!cfg.accessToken && cfg.refreshToken) {
    await refreshToken(stateDir);
    cfg = readConfig(stateDir);
  }
  const doFetch = (c) =>
    fetch(`${API_BASE}${pathname}`, {
      method,
      headers: appHeaders(c, extraHeaders),
      body: method.toUpperCase() === 'GET' || body === undefined ? undefined : JSON.stringify(body),
      signal: AbortSignal.timeout(timeoutMs),
    });

  let res = await doFetch(cfg);
  if (res.status === 401) {
    const rr = await refreshToken(stateDir);
    if (rr.ok) {
      cfg = readConfig(stateDir);
      res = await doFetch(cfg);
    } else if (rr.definitive) {
      updateConfig(stateDir, { accessToken: '', refreshToken: '', profile: null });
      const err = new Error('小宇宙登录态已过期，请重新扫码或导入本机小宇宙 App 登录态');
      err.code = 'AUTH_EXPIRED';
      throw err;
    }
  }
  const text = await res.text();
  let data = null;
  try { data = text ? JSON.parse(text) : {}; } catch { data = null; }
  if (!res.ok) {
    const msg = data?.toast || data?.message || data?.msg || data?.error || `HTTP ${res.status}`;
    const err = new Error(msg);
    err.status = res.status;
    throw err;
  }
  return data ?? {};
}

// ---------------------------------------------------------------------------
// QR Login, macOS Container Import & Manual Token Login
// ---------------------------------------------------------------------------

function macAppPlistCandidates(home = os.homedir()) {
  const prefDir = path.join(
    home,
    'Library',
    'Group Containers',
    'group.app.podcast.cosmos',
    'Library',
    'Preferences'
  );
  const exact = path.join(prefDir, 'group.app.podcast.cosmos.plist');
  const out = [];
  if (fs.existsSync(exact)) out.push(exact);
  try {
    if (fs.existsSync(prefDir)) {
      for (const f of fs.readdirSync(prefDir)) {
        if (f.endsWith('.plist')) {
          const full = path.join(prefDir, f);
          if (!out.includes(full)) out.push(full);
        }
      }
    }
  } catch {
    /* ignore */
  }
  return out;
}

function hasMacAppContainer() {
  // Never probe `~/Library/Group Containers/...` during startup or status checks:
  // macOS Sequoia/Tahoe TCC prompts `"Emacs" would like to access data from other apps`
  // on any background stat/readdir inside another app's Group Container.
  return process.platform === 'darwin';
}

function execFileText(cmd, args, timeoutMs = 6000) {
  return new Promise((resolve, reject) => {
    execFile(cmd, args, { timeout: timeoutMs, maxBuffer: 16 * 1024 * 1024 }, (err, stdout) => {
      if (err) reject(err);
      else resolve(String(stdout || ''));
    });
  });
}

function decodeXmlEntities(str) {
  return String(str || '')
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&amp;/g, '&');
}

function extractCredsFromObject(obj, bucket) {
  if (!obj || typeof obj !== 'object') return;
  if (Array.isArray(obj)) {
    for (const item of obj) extractCredsFromObject(item, bucket);
    return;
  }
  for (const [rawKey, rawVal] of Object.entries(obj)) {
    const k = rawKey.toLowerCase();
    if (typeof rawVal === 'string') {
      const val = rawVal.trim();
      if (!val) continue;
      if ((val.startsWith('{') && val.endsWith('}')) || (val.startsWith('[') && val.endsWith(']'))) {
        try {
          extractCredsFromObject(JSON.parse(val), bucket);
          continue;
        } catch {
          /* plain string */
        }
      }
      if (k.includes('refresh') && k.includes('token') && val.length >= 20) {
        bucket.refreshToken = bucket.refreshToken || val;
      } else if ((k === 'x-jike-access-token' || (k.includes('access') && k.includes('token'))) && val.length >= 20) {
        bucket.accessToken = bucket.accessToken || val;
      } else if ((k === 'deviceid' || k === 'device_id' || k === 'x-jike-device-id') && val.length >= 8) {
        bucket.deviceId = bucket.deviceId || val;
      }
    } else if (rawVal && typeof rawVal === 'object') {
      extractCredsFromObject(rawVal, bucket);
    }
  }
}

function extractCredsFromPlistXml(xmlText) {
  const bucket = { accessToken: '', refreshToken: '', deviceId: '' };
  const kvRe = /<key>([\s\S]*?)<\/key>\s*<string>([\s\S]*?)<\/string>/gi;
  const pairs = {};
  let m;
  while ((m = kvRe.exec(xmlText)) !== null) {
    const key = decodeXmlEntities(m[1]).trim();
    const val = decodeXmlEntities(m[2]).trim();
    if (key && val) pairs[key] = val;
  }
  extractCredsFromObject(pairs, bucket);
  if (!bucket.accessToken || !bucket.refreshToken) {
    const strRe = /<string>([\s\S]*?)<\/string>/gi;
    const jwts = [];
    while ((m = strRe.exec(xmlText)) !== null) {
      const v = decodeXmlEntities(m[1]).trim();
      if (v.startsWith('{') && v.endsWith('}')) {
        try { extractCredsFromObject(JSON.parse(v), bucket); } catch { /* ignore */ }
      } else if (/^eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(v)) {
        if (!jwts.includes(v)) jwts.push(v);
      }
    }
    if (!bucket.accessToken && jwts.length >= 1) bucket.accessToken = jwts[0];
    if (!bucket.refreshToken && jwts.length >= 2) bucket.refreshToken = jwts[1];
  }
  return bucket;
}

function normalizeUserProfile(raw) {
  const u = raw?.data?.user || raw?.data || raw?.user || raw;
  if (!u || typeof u !== 'object' || (!u.uid && !u.nickname)) return null;
  const avatar =
    u.avatar?.picture?.picUrl ||
    u.avatar?.picture?.middlePicUrl ||
    u.avatar?.picUrl ||
    (typeof u.avatar === 'string' ? u.avatar : '') ||
    '';
  return {
    uid: String(u.uid || ''),
    nickname: String(u.nickname || '小宇宙听友'),
    bio: String(u.bio || ''),
    avatar: ensureHttps(avatar),
    ipLoc: String(u.ipLoc || ''),
  };
}

async function fetchAndSaveProfile(stateDir) {
  const res = await apiRequest(stateDir, '/v1/profile/get', { method: 'GET' });
  const prof = normalizeUserProfile(res);
  if (prof) {
    updateConfig(stateDir, { profile: prof });
  }
  return prof;
}

async function qrCreate(stateDir) {
  ensureStateDir(stateDir);
  const res = await fetch(`${WEB_API_BASE}/v1/auth/qrcode/create`, {
    method: 'POST',
    headers: qrHeaders(),
    body: JSON.stringify({ clientId: 'xyz-web' }),
    signal: AbortSignal.timeout(15000),
  });
  if (!res.ok) {
    throw new Error(`生成登录二维码失败（HTTP ${res.status}）`);
  }
  const raw = await res.json();
  const data = raw?.data && typeof raw.data === 'object' ? raw.data : raw;
  const id = String(data?.id || data?.sessionId || '').trim();
  if (!id) throw new Error('二维码接口未返回有效的会话 ID');
  const url = String(data?.url || data?.qrUrl || `https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=${encodeURIComponent(id)}`);

  // Cleanup older qr-*.png files so stateDir stays tidy
  try {
    for (const f of fs.readdirSync(stateDir)) {
      if (f.startsWith('qr-') && f.endsWith('.png')) {
        try { fs.unlinkSync(path.join(stateDir, f)); } catch { /* ignore */ }
      }
    }
  } catch { /* ignore */ }

  const pngPath = path.join(stateDir, `qr-${Date.now()}.png`);
  fs.writeFileSync(pngPath, renderQrPngBuffer(url, 7, 2), { mode: 0o600 });
  return {
    id,
    url,
    pngPath,
    expiresIn: Number(data?.expiresInSeconds || data?.expiresIn || 120),
  };
}

async function qrPoll(stateDir, qrId) {
  if (!qrId) throw new Error('缺少二维码会话 ID');
  const res = await fetch(`${WEB_API_BASE}/v1/auth/qrcode/login`, {
    method: 'POST',
    headers: qrHeaders(),
    body: JSON.stringify({ id: qrId }),
    signal: AbortSignal.timeout(12000),
  });
  if (res.status === 400 || res.status === 401) {
    return { status: 'expired' };
  }
  if (!res.ok) {
    throw new Error(`轮询扫码状态失败（HTTP ${res.status}）`);
  }
  const raw = await res.json();
  const data = raw?.data && typeof raw.data === 'object' ? raw.data : raw;
  const st = String(data?.status || '').trim().toUpperCase();
  if (st === 'WAITING' || st === 'WAITTING') return { status: 'waiting' };
  if (st === 'SCANNED') return { status: 'scanned' };
  if (st === 'EXPIRED') return { status: 'expired' };
  if (st === 'CANCELLED' || st === 'CANCELED') return { status: 'cancelled' };
  if (st === 'CONFIRMED' || st === 'USED') {
    const access =
      res.headers.get('x-jike-access-token') ||
      raw?.['x-jike-access-token'] ||
      data?.['x-jike-access-token'] ||
      '';
    const refresh =
      res.headers.get('x-jike-refresh-token') ||
      raw?.['x-jike-refresh-token'] ||
      data?.['x-jike-refresh-token'] ||
      '';
    if (!access) {
      return st === 'USED' ? { status: 'expired' } : { status: 'waiting' };
    }
    updateConfig(stateDir, {
      accessToken: access,
      refreshToken: refresh || readConfig(stateDir).refreshToken || '',
      explicitLogout: false,
    });
    let account = null;
    try { account = await fetchAndSaveProfile(stateDir); } catch { /* ignore */ }
    return { status: 'confirmed', account };
  }
  return { status: 'waiting' };
}

async function importMacAppLogin(stateDir) {
  const candidates = macAppPlistCandidates();
  if (!candidates.length) {
    throw new Error('未在本机检测到小宇宙桌面端登录容器，请改用手机扫码登录');
  }
  let found = null;
  for (const file of candidates) {
    let xml = '';
    try {
      xml = await execFileText('/usr/bin/plutil', ['-convert', 'xml1', '-o', '-', file]);
    } catch {
      try { xml = fs.readFileSync(file, 'utf8'); } catch { xml = ''; }
    }
    if (!xml.includes('<plist')) continue;
    const creds = extractCredsFromPlistXml(xml);
    if (creds.refreshToken || creds.accessToken) {
      found = creds;
      break;
    }
  }
  if (!found) {
    throw new Error('本机小宇宙 App 容器内尚未登录，请先在小宇宙 App 登录或直接用手机扫码');
  }
  const cur = readConfig(stateDir);
  updateConfig(stateDir, {
    accessToken: found.accessToken || '',
    refreshToken: found.refreshToken || '',
    deviceId: found.deviceId || cur.deviceId,
    explicitLogout: false,
  });
  let account = null;
  try {
    account = await fetchAndSaveProfile(stateDir);
  } catch (err) {
    updateConfig(stateDir, { accessToken: '', refreshToken: '', profile: null });
    throw new Error(`本机小宇宙 App 登录态已失效（${err?.message || '401'}），请改用手机扫码登录`);
  }
  return { ok: true, account };
}

function parsePastedTokens(rawText) {
  const text = String(rawText || '').trim();
  if (!text) return { accessToken: '', refreshToken: '' };
  const bucket = { accessToken: '', refreshToken: '', deviceId: '' };
  if (text.startsWith('{')) {
    try {
      extractCredsFromObject(JSON.parse(text), bucket);
      if (bucket.accessToken || bucket.refreshToken) return bucket;
    } catch { /* fall through */ }
  }
  const accMatch = /x-jike-access-token\s*[:=]\s*["']?([^\s,;"'}]+)/i.exec(text);
  const refMatch = /x-jike-refresh-token\s*[:=]\s*["']?([^\s,;"'}]+)/i.exec(text);
  if (accMatch) bucket.accessToken = accMatch[1];
  if (refMatch) bucket.refreshToken = refMatch[1];
  if (bucket.accessToken || bucket.refreshToken) return bucket;
  const clean = text.replace(/^bearer\s+/i, '').replace(/^["']|["']$/g, '').trim();
  return { accessToken: clean, refreshToken: clean, deviceId: '' };
}

async function loginWithToken(stateDir, rawText) {
  const parsed = parsePastedTokens(rawText);
  if (!parsed.accessToken && !parsed.refreshToken) {
    throw new Error('请粘贴有效的 x-jike-refresh-token 或 x-jike-access-token');
  }
  const prev = readConfig(stateDir);
  updateConfig(stateDir, {
    accessToken: parsed.accessToken || '',
    refreshToken: parsed.refreshToken || '',
    deviceId: parsed.deviceId || prev.deviceId,
    explicitLogout: false,
  });
  try {
    if (parsed.refreshToken && !parsed.accessToken) {
      await refreshToken(stateDir);
    }
    const account = await fetchAndSaveProfile(stateDir);
    return { ok: true, account };
  } catch (err) {
    updateConfig(stateDir, {
      accessToken: prev.accessToken || '',
      refreshToken: prev.refreshToken || '',
      profile: prev.profile || null,
    });
    throw new Error(`Token 验证失败：${err?.message || '无效或已过期'}`);
  }
}

// ---------------------------------------------------------------------------
// Data Normalizers & Guest `__NEXT_DATA__` Fallback
// ---------------------------------------------------------------------------

function ensureHttps(url) {
  if (!url || typeof url !== 'string') return '';
  return url.startsWith('http://') ? `https://${url.slice(7)}` : url;
}

function normalizePodcast(raw) {
  if (!raw || typeof raw !== 'object') return null;
  const p = raw.podcast && !raw.pid ? raw.podcast : raw;
  const pid = String(p.pid || '');
  if (!pid) return null;
  const cover =
    p.image?.middlePicUrl ||
    p.image?.smallPicUrl ||
    p.image?.picUrl ||
    p.image?.thumbnailUrl ||
    '';
  const latestIso = String(p.latestEpisodePubDate || '');
  const lastSeenIso = String(p.readTrackInfo?.lastSeenAt || '');
  const brief = String(p.recommendation || p.brief || '');
  return {
    pid,
    title: String(p.title || '未命名播客'),
    author: String(p.author || (Array.isArray(p.podcasters) ? p.podcasters.map((x) => x?.nickname).filter(Boolean).join(' / ') : '') || ''),
    brief,
    description: String(p.description || p.brief || ''),
    cover: ensureHttps(cover),
    episodeCount: Number(p.episodeCount || 0),
    subscriptionCount: Number(p.subscriptionCount || 0),
    subscribed: p.subscriptionStatus === 'ON' || Boolean(p.isSubscribed),
    starred: Boolean(p.subscriptionStar),
    hasUnread: Boolean(latestIso && lastSeenIso && latestIso > lastSeenIso),
    latestPubDate: toCnDate(latestIso),
    color: String(p.color?.original || p.color?.dark || ''),
  };
}

function normalizeEpisode(raw, stateDir, fallbackPodcast = null) {
  if (!raw || typeof raw !== 'object') return null;
  const ep = raw.episode && !raw.eid ? raw.episode : raw;
  const eid = String(ep.eid || '');
  if (!eid) return null;
  const pod = ep.podcast || fallbackPodcast || {};
  const pid = String(ep.pid || pod.pid || '');
  const cover =
    ep.image?.middlePicUrl ||
    ep.image?.smallPicUrl ||
    ep.image?.picUrl ||
    pod.image?.middlePicUrl ||
    pod.image?.smallPicUrl ||
    pod.image?.picUrl ||
    pod.cover ||
    '';
  const audioUrl = ensureHttps(ep.media?.source?.url || ep.enclosure?.url || '');
  const mediaId = String(
    ep.transcriptMediaId ||
    ep.transcript?.mediaId ||
    ep.media?.id ||
    ''
  );
  const payType = String(ep.payType || 'FREE');
  const isPrivate = Boolean(ep.isPrivateMedia) || (payType !== '' && payType !== 'FREE' && !audioUrl);
  const shownotes =
    typeof ep.shownotes === 'string' && ep.shownotes.trim()
      ? ep.shownotes
      : typeof ep.description === 'string'
        ? ep.description
        : '';
  const localFile = stateDir ? localFileForEid(stateDir, eid) : '';
  return {
    eid,
    pid,
    title: String(ep.title || '未命名单集'),
    podcastTitle: String(pod.title || ep.podcastTitle || ''),
    author: String(pod.author || ''),
    duration: Math.max(0, Math.round(Number(ep.duration || 0))),
    pubDate: toCnDate(ep.pubDate || ''),
    pubIso: String(ep.pubDate || ''),
    cover: ensureHttps(cover),
    audioUrl,
    mediaId,
    isPrivate,
    payType,
    playCount: Number(ep.playCount || 0),
    commentCount: Number(ep.commentCount || 0),
    favoriteCount: Number(ep.favoriteCount || 0),
    clapCount: Number(ep.clapCount || 0),
    favorited: Boolean(ep.isFavorited || ep.favorited),
    isFinished: Boolean(ep.isFinished),
    isPlayed: Boolean(ep.isPlayed),
    progressSec: Math.max(0, Math.round(Number(ep.progress || ep.progressSec || 0))),
    summary: stripHtmlPreview(shownotes, 140),
    shownotes,
    podcastColor: String(pod.color?.original || pod.color?.dark || ''),
    hasTranscript: Boolean(ep.transcriptMediaId || ep.transcript?.mediaId || ep.hasTranscript),
    localFile,
  };
}

function normalizeComment(c) {
  if (!c || typeof c !== 'object') return null;
  const author = c.author || {};
  const avatar =
    author.avatar?.picture?.smallPicUrl ||
    author.avatar?.picture?.picUrl ||
    author.avatar?.picUrl ||
    '';
  const badges = Array.isArray(c.badges)
    ? c.badges.map((b) => b?.tip || b?.text || '').filter(Boolean)
    : [];
  const replies = Array.isArray(c.replies)
    ? c.replies.map(normalizeComment).filter(Boolean)
    : [];
  return {
    id: String(c.id || ''),
    text: String(c.text || ''),
    author: String(author.nickname || '听友'),
    uid: String(author.uid || ''),
    avatar: ensureHttps(avatar),
    ipLoc: String(c.ipLoc || author.ipLoc || ''),
    createdAt: toCnDate(c.createdAt || ''),
    likeCount: Number(c.likeCount || 0),
    liked: Boolean(c.liked),
    replyCount: Number(c.replyCount || 0),
    pinned: Boolean(c.pinned),
    badges,
    replies,
  };
}

function parseNextDataHtml(html) {
  const m = String(html || '').match(/<script id="__NEXT_DATA__"[^>]*>([\s\S]*?)<\/script>/);
  if (!m) return null;
  try { return JSON.parse(m[1]); } catch { return null; }
}

async function fetchPublicEpisode(eid, stateDir) {
  const cleanId = extractHexId(eid);
  if (!cleanId) throw new Error('无效的小宇宙单集 ID 或链接');
  const res = await fetch(`${WEB_SITE_BASE}/episode/${cleanId}`, {
    headers: { 'User-Agent': BROWSER_UA, 'Accept-Language': 'zh-CN,zh;q=0.9' },
    signal: AbortSignal.timeout(15000),
  });
  if (!res.ok) throw new Error(`获取公开单集页面失败（HTTP ${res.status}）`);
  const nd = parseNextDataHtml(await res.text());
  const rawEp = nd?.props?.pageProps?.episode;
  if (!rawEp) throw new Error('公开页面未包含单集数据');
  return {
    episode: normalizeEpisode(rawEp, stateDir),
    podcast: normalizePodcast(rawEp.podcast),
    claps: [],
    guest: true,
  };
}

async function fetchPublicPodcast(pid, stateDir) {
  const cleanId = extractHexId(pid);
  if (!cleanId) throw new Error('无效的小宇宙播客 ID 或链接');
  const res = await fetch(`${WEB_SITE_BASE}/podcast/${cleanId}`, {
    headers: { 'User-Agent': BROWSER_UA, 'Accept-Language': 'zh-CN,zh;q=0.9' },
    signal: AbortSignal.timeout(15000),
  });
  if (!res.ok) throw new Error(`获取公开播客页面失败（HTTP ${res.status}）`);
  const nd = parseNextDataHtml(await res.text());
  const rawPod = nd?.props?.pageProps?.podcast;
  if (!rawPod) throw new Error('公开页面未包含播客数据');
  const podcast = normalizePodcast(rawPod);
  const episodes = Array.isArray(rawPod.episodes)
    ? rawPod.episodes.map((e) => normalizeEpisode(e, stateDir, rawPod)).filter(Boolean)
    : [];
  return {
    podcast,
    episodes,
    related: [],
    loadMoreKey: null,
    guest: true,
  };
}

function extractHexId(input) {
  const s = String(input || '').trim();
  if (/^[0-9a-f]{24}$/i.test(s)) return s.toLowerCase();
  const m = s.match(/xiaoyuzhoufm\.com\/(?:episode|podcast)\/([0-9a-f]{24})/i);
  return m ? m[1].toLowerCase() : '';
}

async function mergeProgressIntoEpisodes(stateDir, episodes) {
  if (!Array.isArray(episodes) || !episodes.length) return episodes;
  const cfg = readConfig(stateDir);
  if (!cfg.accessToken && !cfg.refreshToken) return episodes;
  const eids = [...new Set(episodes.map((e) => e?.eid).filter(Boolean))];
  const progMap = new Map();
  for (let i = 0; i < eids.length; i += 20) {
    const batch = eids.slice(i, i + 20);
    try {
      const res = await apiRequest(stateDir, '/v1/playback-progress/list', {
        method: 'POST',
        body: { eids: batch },
      });
      const rows = Array.isArray(res?.data)
        ? res.data
        : Array.isArray(res?.data?.data)
          ? res.data.data
          : [];
      for (const r of rows) {
        if (r?.eid && Number.isFinite(Number(r.progress))) {
          progMap.set(String(r.eid), Math.max(0, Math.round(Number(r.progress))));
        }
      }
    } catch {
      break;
    }
  }
  if (!progMap.size) return episodes;
  for (const ep of episodes) {
    if (ep && progMap.has(ep.eid)) {
      ep.progressSec = progMap.get(ep.eid);
    }
  }
  return episodes;
}

// ---------------------------------------------------------------------------
// High-Level Xiaoyuzhou Domain Endpoints
// ---------------------------------------------------------------------------

function extractItemsArray(res) {
  if (Array.isArray(res)) return res;
  if (Array.isArray(res?.data)) return res.data;
  if (Array.isArray(res?.data?.data)) return res.data.data;
  if (Array.isArray(res?.data?.list)) return res.data.list;
  return [];
}

async function fetchTopList(stateDir, category = 'HOT_EPISODES_IN_24_HOURS') {
  const res = await apiRequest(
    stateDir,
    `/v1/top-list/get?category=${encodeURIComponent(category)}`,
    { method: 'GET' }
  );
  const rawList =
    res?.data?.itemList ||
    res?.data?.items ||
    res?.data?.episodes ||
    extractItemsArray(res);
  const episodes = [];
  for (const item of rawList) {
    const cand = item?.item || item?.episode || item;
    const norm = normalizeEpisode(cand, stateDir);
    if (norm) episodes.push(norm);
  }
  return mergeProgressIntoEpisodes(stateDir, episodes);
}

async function fetchInbox(stateDir, loadMoreKey = null) {
  const cursor = decodeCursor(loadMoreKey);
  const payload = { limit: 25 };
  if (cursor !== null) payload.loadMoreKey = cursor;
  let res;
  try {
    res = await apiRequest(stateDir, '/v2/inbox/list', { method: 'POST', body: payload });
  } catch {
    res = await apiRequest(stateDir, '/v1/inbox/list', { method: 'POST', body: payload });
  }
  const episodes = extractItemsArray(res)
    .map((x) => normalizeEpisode(x?.episode || x, stateDir))
    .filter(Boolean);
  await mergeProgressIntoEpisodes(stateDir, episodes);
  return {
    episodes,
    loadMoreKey: encodeCursor(res?.loadMoreKey ?? res?.data?.loadMoreKey),
  };
}

function collectDiscoveryFeedBlocks(blocks, stateDir, buckets) {
  const { recommendedEpisodes, recommendedPodcasts, editorPicks, listenerPicks } = buckets;
  for (const block of Array.isArray(blocks) ? blocks : []) {
    if (!block || typeof block !== 'object') continue;
    const btype = String(block.type || '');
    const bdata = block.data;

    if (btype === 'DISCOVERY_EPISODE_RECOMMEND') {
      const targets = Array.isArray(bdata?.target) ? bdata.target : [];
      for (const t of targets) {
        const ep = normalizeEpisode(t?.episode || t, stateDir);
        if (ep) {
          if (t?.recommendation) ep.pickComment = String(t.recommendation);
          recommendedEpisodes.push(ep);
        }
      }
      continue;
    }

    if (btype === 'EDITOR_PICK') {
      const picks = Array.isArray(bdata?.picks) ? bdata.picks : [];
      for (const pk of picks) {
        const ep = normalizeEpisode(pk?.episode || pk, stateDir);
        if (ep) {
          ep.pickComment = String(pk?.comment?.text || pk?.recommendText || '');
          editorPicks.push(ep);
        }
      }
      continue;
    }

    if (btype === 'DISCOVERY_COLLECTION' && Array.isArray(bdata)) {
      for (const col of bdata) {
        const colTitle = String(col?.title || '');
        const targets = Array.isArray(col?.target) ? col.target : [];
        for (const t of targets) {
          if (t?.podcast || col?.targetType === 'PODCAST') {
            const pod = normalizePodcast(t?.podcast || t);
            if (pod) {
              if (t?.recommendation) pod.brief = String(t.recommendation);
              recommendedPodcasts.push(pod);
            }
          } else if (t?.episode || col?.targetType === 'EPISODE') {
            const ep = normalizeEpisode(t?.episode || t, stateDir);
            if (ep) {
              const reason = String(t?.recommendation || colTitle || '');
              if (reason && !ep.pickComment) ep.pickComment = reason;
              recommendedEpisodes.push(ep);
            }
          }
        }
      }
      continue;
    }

    if (btype === 'NEW_POWER') {
      const items = Array.isArray(bdata?.items) ? bdata.items : [];
      for (const item of items) {
        const pod = normalizePodcast(item?.podcast || item);
        if (pod) recommendedPodcasts.push(pod);
      }
      continue;
    }

    if (btype === 'DISCOVERY_PICK' && Array.isArray(bdata)) {
      for (const item of bdata) {
        const pk = item?.pick || item;
        const ep = normalizeEpisode(pk?.episode || pk, stateDir);
        if (ep) {
          const story = String(pk?.story?.text || item?.recommendation || '');
          const userNick = String(pk?.user?.nickname || pk?.story?.user?.nickname || '');
          ep.pickComment = userNick && story ? `${userNick}：${story}` : story;
          listenerPicks.push(ep);
        }
      }
      continue;
    }

    if (btype === 'PILOT') {
      const targets = Array.isArray(bdata?.target) ? bdata.target : [];
      for (const t of targets) {
        const rawEp = t?.episode || null;
        if (rawEp) {
          const ep = normalizeEpisode(rawEp, stateDir);
          if (ep) {
            if (t?.recommendation) ep.pickComment = String(t.recommendation);
            recommendedEpisodes.push(ep);
          }
          if (rawEp.podcast) {
            const pod = normalizePodcast(rawEp.podcast);
            if (pod) {
              if (t?.recommendation && !pod.brief) pod.brief = String(t.recommendation);
              recommendedPodcasts.push(pod);
            }
          }
        } else if (t?.podcast) {
          const pod = normalizePodcast(t.podcast);
          if (pod) recommendedPodcasts.push(pod);
        }
      }
      continue;
    }

    // Generic fallback for any future discovery block types
    if (block?.eid || block?.episode) {
      const ep = normalizeEpisode(block.episode || block, stateDir);
      if (ep) recommendedEpisodes.push(ep);
    } else if (block?.pid || block?.podcast) {
      const pod = normalizePodcast(block.podcast || block);
      if (pod) recommendedPodcasts.push(pod);
    }
    const subItems = Array.isArray(bdata)
      ? bdata
      : Array.isArray(bdata?.target)
        ? bdata.target
        : Array.isArray(bdata?.items)
          ? bdata.items
          : null;
    if (subItems) {
      for (const sub of subItems) {
        const t = sub?.item || sub?.target || sub?.episode || sub?.podcast || sub;
        if (t?.eid || t?.type === 'EPISODE') {
          const ep = normalizeEpisode(t, stateDir);
          if (ep) recommendedEpisodes.push(ep);
        } else if (t?.pid || t?.type === 'PODCAST') {
          const pod = normalizePodcast(t);
          if (pod) recommendedPodcasts.push(pod);
        }
      }
    }
  }
}

async function fetchDiscover(stateDir, prependedEpisodes = []) {
  // Fetch all 4 discovery feed pages (`P1`, `topList`, `discoveryTopic`, `pick`)
  // and `/v1/editor-pick/list-history` in parallel!
  const [p1R, p3R, p4R, pickRes] = await Promise.allSettled([
    apiRequest(stateDir, '/v1/discovery-feed/list', {
      method: 'POST',
      body: { returnAll: 'false' },
    }),
    apiRequest(stateDir, '/v1/discovery-feed/list', {
      method: 'POST',
      body: { returnAll: 'false', loadMoreKey: 'discoveryTopic' },
    }),
    apiRequest(stateDir, '/v1/discovery-feed/list', {
      method: 'POST',
      body: { returnAll: 'false', loadMoreKey: 'pick' },
    }),
    apiRequest(stateDir, '/v1/editor-pick/list-history', {
      method: 'POST',
      body: {},
    }),
  ]);

  const buckets = {
    recommendedEpisodes: [...prependedEpisodes],
    recommendedPodcasts: [],
    editorPicks: [],
    listenerPicks: [],
  };

  for (const r of [p1R, p3R, p4R]) {
    if (r.status === 'fulfilled') {
      collectDiscoveryFeedBlocks(extractItemsArray(r.value), stateDir, buckets);
    }
  }

  if (pickRes.status === 'fulfilled') {
    for (const day of extractItemsArray(pickRes.value)) {
      const picks = Array.isArray(day?.picks) ? day.picks : [day];
      for (const pk of picks) {
        const ep = normalizeEpisode(pk?.episode || pk, stateDir);
        if (ep) {
          ep.pickComment = String(pk?.comment?.text || pk?.recommendText || '');
          buckets.editorPicks.push(ep);
        }
      }
    }
  }

  const dedupeBy = (arr, key) => {
    const seen = new Set();
    return arr.filter((x) => {
      const v = x?.[key];
      if (!v || seen.has(v)) return false;
      seen.add(v);
      return true;
    });
  };

  const uniqueEps = dedupeBy(buckets.recommendedEpisodes, 'eid');
  const uniquePicks = dedupeBy(buckets.editorPicks, 'eid');
  const uniqueListener = dedupeBy(buckets.listenerPicks, 'eid');
  const uniquePods = dedupeBy(buckets.recommendedPodcasts, 'pid');

  const [mergedEps, mergedPicks, mergedListener] = await Promise.all([
    mergeProgressIntoEpisodes(stateDir, uniqueEps),
    mergeProgressIntoEpisodes(stateDir, uniquePicks),
    mergeProgressIntoEpisodes(stateDir, uniqueListener),
  ]);

  return {
    episodes: mergedEps,
    podcasts: uniquePods,
    editorPicks: mergedPicks,
    listenerPicks: mergedListener,
  };
}

async function refreshRecommend(stateDir) {
  const cfg = readConfig(stateDir);
  if (!cfg.accessToken && !cfg.refreshToken) {
    const pub = await fetchGuestDiscoverFallback(stateDir);
    return {
      episodes: pub.episodes.slice().reverse(),
      podcasts: pub.podcasts,
      editorPicks: pub.editorPicks,
      listenerPicks: [],
    };
  }
  const refRes = await apiRequest(
    stateDir,
    '/v1/discovery-collection/refresh-episode-recommend',
    { method: 'POST', body: {} }
  );
  const rawTargets =
    refRes?.data?.target ||
    refRes?.data?.data?.target ||
    extractItemsArray(refRes);
  const fresh = [];
  for (const t of Array.isArray(rawTargets) ? rawTargets : []) {
    const ep = normalizeEpisode(t?.episode || t, stateDir);
    if (ep) {
      if (t?.recommendation) ep.pickComment = String(t.recommendation);
      fresh.push(ep);
    }
  }
  return fetchDiscover(stateDir, fresh);
}

async function fetchCategoryContent(stateDir, categoryId, tab = 'HOT', loadMoreKey = null) {
  const cid = String(categoryId || '').trim();
  if (!cid || cid === 'all') {
    const disc = await fetchDiscover(stateDir);
    return {
      categoryId: 'all',
      tab,
      podcasts: disc.podcasts,
      episodes: disc.episodes,
      loadMoreKey: null,
    };
  }
  const normTab = ['HOT', 'RECOMMEND', 'ALL'].includes(String(tab).toUpperCase())
    ? String(tab).toUpperCase()
    : 'HOT';
  const cfg = readConfig(stateDir);
  if (!cfg.accessToken && !cfg.refreshToken) {
    const pub = await fetchGuestDiscoverFallback(stateDir);
    return {
      categoryId: cid,
      tab: normTab,
      podcasts: pub.podcasts,
      episodes: pub.episodes,
      loadMoreKey: null,
      guest: true,
    };
  }
  const cursor = decodeCursor(loadMoreKey);
  const res = await apiRequest(stateDir, '/v1/category/podcast/list-by-tab', {
    method: 'POST',
    body: {
      categoryId: cid,
      tab: normTab,
      omitSubscribed: false,
      ...(cursor !== null ? { loadMoreKey: cursor } : {}),
    },
  });
  const rows = extractItemsArray(res);
  const podSeen = new Set();
  const podcasts = [];
  const episodes = [];
  const epSeen = new Set();
  for (const row of rows) {
    const rawPod = row?.podcast || (row?.pid ? row : null);
    const pod = normalizePodcast(rawPod);
    if (pod && !podSeen.has(pod.pid)) {
      podSeen.add(pod.pid);
      podcasts.push(pod);
    }
    if (row?.episode) {
      const ep = normalizeEpisode(row.episode, stateDir, rawPod);
      if (ep && !epSeen.has(ep.eid)) {
        epSeen.add(ep.eid);
        episodes.push(ep);
      }
    }
  }
  await mergeProgressIntoEpisodes(stateDir, episodes);
  return {
    categoryId: cid,
    tab: normTab,
    podcasts,
    episodes,
    loadMoreKey: encodeCursor(res?.loadMoreKey ?? res?.data?.loadMoreKey),
  };
}

async function fetchMileageList(stateDir, rank = 'TOTAL', loadMoreKey = null) {
  const normRank = ['TOTAL', 'LAST_THIRTY_DAYS', 'LAST_SEVEN_DAYS'].includes(
    String(rank).toUpperCase()
  )
    ? String(rank).toUpperCase()
    : 'TOTAL';
  const cursor = decodeCursor(loadMoreKey);
  const res = await apiRequest(stateDir, '/v1/mileage/list', {
    method: 'POST',
    body: {
      rank: normRank,
      ...(cursor !== null ? { loadMoreKey: cursor } : {}),
    },
  });
  const items = [];
  for (const row of extractItemsArray(res)) {
    const pod = normalizePodcast(row?.podcast || row);
    const playedSeconds = Math.max(0, Math.round(Number(row?.playedSeconds || 0)));
    if (pod && playedSeconds > 0) {
      items.push({
        ...pod,
        playedSeconds,
      });
    }
  }
  return {
    rank: normRank,
    items,
    loadMoreKey: encodeCursor(res?.loadMoreKey ?? res?.data?.loadMoreKey),
  };
}

async function fetchAllStickers(stateDir, uid) {
  if (!uid) return { stickers: [], total: 0 };
  const stickers = [];
  const seen = new Set();
  let curMore = null;
  let total = 0;
  for (let page = 0; page < 20; page++) {
    const res = await apiRequest(stateDir, '/v1/sticker/list', {
      method: 'POST',
      body: {
        uid,
        ...(curMore !== null ? { loadMoreKey: curMore } : {}),
      },
    });
    if (page === 0 && Number.isFinite(Number(res?.total))) {
      total = Number(res.total);
    }
    const batch = extractItemsArray(res);
    if (!batch.length) break;
    let added = 0;
    for (const s of batch) {
      const st = s?.sticker || s;
      const id = String(st?.id || s?.id || st?.name || '');
      const name = String(st?.name || '').trim();
      if (!name || (id && seen.has(id))) continue;
      if (id) seen.add(id);
      stickers.push({
        id: id || name,
        name,
        description: String(st?.description || ''),
        issuer: String(st?.issuer || '小宇宙'),
        image: ensureHttps(
          st?.image?.smallPicUrl ||
          st?.image?.middlePicUrl ||
          st?.image?.picUrl ||
          st?.picUrl ||
          ''
        ),
        ownedAt: toCnDate(s?.ownedAt || st?.ownedAt || ''),
      });
      added++;
    }
    const nextMore = res?.loadMoreKey ?? res?.data?.loadMoreKey;
    if (!nextMore || added === 0) break;
    curMore = nextMore;
  }
  return { stickers, total: Math.max(total, stickers.length) };
}

async function fetchSubscriptions(stateDir, sortBy = 'latestEpisodePubDate') {
  const apiSortBy = sortBy === 'subscribedAt' ? 'subscribedAt' : 'latestEpisodePubDate';
  const starP = (async () => {
    const set = new Set();
    let curMore = null;
    for (let page = 0; page < 10; page++) {
      const res = await apiRequest(stateDir, '/v1/subscription-star/list', {
        method: 'POST',
        body: curMore !== null ? { loadMoreKey: curMore } : {},
      });
      const rows = extractItemsArray(res);
      if (!rows.length) break;
      let added = 0;
      for (const item of rows) {
        const pid = item?.pid || item?.podcast?.pid;
        if (pid && !set.has(String(pid))) {
          set.add(String(pid));
          added++;
        }
      }
      const nextMore = res?.loadMoreKey ?? res?.data?.loadMoreKey;
      if (!nextMore || added === 0) break;
      curMore = nextMore;
    }
    return set;
  })();

  const subsP = (async () => {
    const allRaw = [];
    const seen = new Set();
    let curMore = null;
    for (let page = 0; page < 60; page++) {
      const res = await apiRequest(stateDir, '/v1/subscription/list', {
        method: 'POST',
        body: {
          limit: 30,
          sortOrder: 'desc',
          sortBy: apiSortBy,
          ...(curMore !== null ? { loadMoreKey: curMore } : {}),
        },
      });
      const batch = extractItemsArray(res);
      if (!batch.length) break;
      let added = 0;
      for (const p of batch) {
        const norm = normalizePodcast(p);
        if (norm && !seen.has(norm.pid)) {
          seen.add(norm.pid);
          norm.subscribed = true;
          allRaw.push(norm);
          added++;
        }
      }
      const nextMore = res?.loadMoreKey ?? res?.data?.loadMoreKey;
      if (!nextMore || added === 0) break;
      curMore = nextMore;
    }
    return allRaw;
  })();

  const [starRes, subsRes] = await Promise.allSettled([starP, subsP]);
  const starSet = starRes.status === 'fulfilled' ? starRes.value : new Set();
  const rawList = subsRes.status === 'fulfilled' ? subsRes.value : [];
  for (const pod of rawList) {
    if (starSet.has(pod.pid)) pod.starred = true;
  }
  const starred = rawList.filter((p) => p.starred);
  const podcasts =
    sortBy === 'starred'
      ? [...starred, ...rawList.filter((p) => !p.starred)]
      : rawList;
  return { podcasts, total: podcasts.length, starredCount: starred.length, sortBy };
}

async function fetchCloudQueue(stateDir) {
  const res = await apiRequest(stateDir, '/v1/playlist/pull', {
    method: 'POST',
    body: {},
  });
  const data = res?.data || res || {};
  const sha = String(data?.sha || '');
  const rawList = Array.isArray(data?.list) ? data.list : [];
  const eids = [];
  const inlineMap = new Map();
  for (const item of rawList) {
    if (typeof item === 'string' && item.trim()) {
      eids.push(item.trim());
    } else if (item && typeof item === 'object') {
      const eid = String(item.eid || item.id || item.item || '').trim();
      if (eid) {
        eids.push(eid);
        if (item.title) {
          const norm = normalizeEpisode(item, stateDir);
          if (norm) inlineMap.set(eid, norm);
        }
      }
    }
  }
  const uniqueEids = [...new Set(eids)].slice(0, 40);
  const episodes = [];
  // Fetch missing episode details in polite bounded batches of 4
  for (let i = 0; i < uniqueEids.length; i += 4) {
    const chunk = uniqueEids.slice(i, i + 4);
    const settled = await Promise.allSettled(
      chunk.map(async (eid) => {
        if (inlineMap.has(eid)) return inlineMap.get(eid);
        const epRes = await apiRequest(
          stateDir,
          `/v1/episode/get?eid=${encodeURIComponent(eid)}`,
          { method: 'GET' }
        );
        return normalizeEpisode(epRes?.data || epRes, stateDir);
      })
    );
    for (const r of settled) {
      if (r.status === 'fulfilled' && r.value) episodes.push(r.value);
    }
  }
  await mergeProgressIntoEpisodes(stateDir, episodes);
  return { sha, episodes };
}

async function syncCloudQueue(stateDir, targetEids) {
  const cfg = readConfig(stateDir);
  if (!cfg.accessToken && !cfg.refreshToken) return { ok: false, skipped: true };
  const cleanTarget = [...new Set((Array.isArray(targetEids) ? targetEids : []).map(String).filter(Boolean))];
  for (let attempt = 0; attempt < 2; attempt++) {
    const pullRes = await apiRequest(stateDir, '/v1/playlist/pull', {
      method: 'POST',
      body: {},
    });
    const data = pullRes?.data || pullRes || {};
    const sha = String(data?.sha || '');
    const current = (Array.isArray(data?.list) ? data.list : [])
      .map((x) => (typeof x === 'string' ? x : String(x?.eid || x?.id || x?.item || '')))
      .filter(Boolean);
    if (!sha || JSON.stringify(current) === JSON.stringify(cleanTarget)) {
      return { ok: true, sha };
    }
    const ops = [];
    // Remove items in reverse index order, then insert target items in order
    for (let i = current.length - 1; i >= 0; i--) {
      ops.push({ action: 'rem', item: current[i], pos: i });
    }
    for (let i = 0; i < cleanTarget.length; i++) {
      ops.push({ action: 'add', item: cleanTarget[i], pos: i });
    }
    try {
      const patchRes = await apiRequest(stateDir, '/v1/playlist/patch', {
        method: 'POST',
        extraHeaders: { 'x-jike-device-name': 'egaf-xyz' },
        body: { base: sha, ops },
      });
      return { ok: true, sha: String(patchRes?.data?.sha || sha) };
    } catch (err) {
      if (err?.status === 409 && attempt === 0) continue;
      throw err;
    }
  }
  return { ok: false };
}

const GUEST_SEED_PIDS = [
  '5e284e0c418a84a0462693e4', // 内核恐慌
  '5e5c52c9418a84a04625e6cc', // 硅谷101
  '60de7c003dd577b40d5a40f3', // 声动早咖啡
  '611719d3cb0b82e1df0ad29e', // 无人知晓
  '6013f9f58e2f7ee375cf4216', // 知行小酒馆
  '6021f949a789fca4eff4492c', // 翻滚吧！播浪！
];

async function fetchGuestDiscoverFallback(stateDir) {
  const settled = await Promise.allSettled(
    GUEST_SEED_PIDS.map((pid) => fetchPublicPodcast(pid, stateDir))
  );
  const podcasts = [];
  const latestEps = [];
  const moreEps = [];
  for (const r of settled) {
    if (r.status === 'fulfilled' && r.value?.podcast) {
      podcasts.push(r.value.podcast);
      const eps = Array.isArray(r.value.episodes) ? r.value.episodes : [];
      if (eps[0]) {
        latestEps.push({
          ...eps[0],
          pickComment: eps[0].summary ? eps[0].summary.slice(0, 72) : r.value.podcast.brief,
        });
      }
      if (eps[1]) moreEps.push(eps[1]);
    }
  }
  const allEps = [...latestEps, ...moreEps];
  return {
    podcasts,
    editorPicks: latestEps.slice(0, 3),
    episodes: allEps,
    hot: allEps,
    trending: [...moreEps, ...latestEps],
    newStar: latestEps.slice().reverse(),
  };
}

async function fetchHomeBundle(stateDir, subSortBy = 'latestEpisodePubDate') {
  const cfg = readConfig(stateDir);
  const hasMac = hasMacAppContainer();
  if (!cfg.accessToken && !cfg.refreshToken) {
    const pub = await fetchGuestDiscoverFallback(stateDir);
    return {
      loggedIn: false,
      hasMacContainer: hasMac,
      account: null,
      stats: null,
      stickers: [],
      categories: [
        { id: 'all', name: '全部' },
        { id: 'tech', name: '科技' },
        { id: 'biz', name: '商业' },
        { id: 'culture', name: '人文' },
        { id: 'life', name: '生活' },
      ],
      inbox: pub.episodes.slice(0, 6),
      discover: {
        episodes: pub.episodes,
        podcasts: pub.podcasts,
        editorPicks: pub.editorPicks,
      },
      charts: {
        hot: pub.hot,
        trending: pub.trending,
        newStar: pub.newStar,
      },
      subscriptions: pub.podcasts.slice(0, 6),
      cloudQueue: { sha: '', episodes: pub.episodes.slice(0, 4) },
      downloads: listDownloads(stateDir),
    };
  }

  let account = cfg.profile || null;
  try {
    account = await fetchAndSaveProfile(stateDir);
  } catch (err) {
    if (err?.code === 'AUTH_EXPIRED' || err?.code === 'NOT_LOGGED_IN') {
      return {
        loggedIn: false,
        hasMacContainer: hasMac,
        account: null,
        authError: err.message,
        downloads: listDownloads(stateDir),
      };
    }
  }

  const [
    statsR,
    mileageR,
    mTotalR,
    m30R,
    m7R,
    stickersR,
    catsR,
    inboxR,
    discR,
    hotR,
    trendR,
    starR,
    subsR,
    queueR,
    favR,
    histR,
  ] = await Promise.allSettled([
    account?.uid
      ? apiRequest(stateDir, `/v1/user-stats/get?uid=${encodeURIComponent(account.uid)}`, { method: 'GET' })
      : Promise.resolve(null),
    apiRequest(stateDir, '/v1/mileage/get', { method: 'GET' }),
    fetchMileageList(stateDir, 'TOTAL'),
    fetchMileageList(stateDir, 'LAST_THIRTY_DAYS'),
    fetchMileageList(stateDir, 'LAST_SEVEN_DAYS'),
    account?.uid ? fetchAllStickers(stateDir, account.uid) : Promise.resolve({ stickers: [], total: 0 }),
    apiRequest(stateDir, '/v1/category/list-all', { method: 'POST', body: {} }),
    fetchInbox(stateDir),
    fetchDiscover(stateDir),
    fetchTopList(stateDir, 'HOT_EPISODES_IN_24_HOURS'),
    fetchTopList(stateDir, 'SKYROCKET_EPISODES'),
    fetchTopList(stateDir, 'NEW_STAR_EPISODES'),
    fetchSubscriptions(stateDir, subSortBy),
    fetchCloudQueue(stateDir),
    fetchFavorites(stateDir),
    fetchHistory(stateDir),
  ]);

  const rawStats = statsR.status === 'fulfilled' ? statsR.value?.data || statsR.value : null;
  const rawMileage =
    mileageR.status === 'fulfilled'
      ? mileageR.value?.data?.data || mileageR.value?.data || mileageR.value
      : null;
  const totalSec = Number(
    rawMileage?.totalPlayedSeconds || rawStats?.totalPlayedSeconds || rawStats?.time || 0
  );
  const subsList = subsR.status === 'fulfilled' ? subsR.value.podcasts : [];
  const stats = {
    totalPlayedSeconds: totalSec,
    lastSevenDaySeconds: Number(rawMileage?.lastSevenDayPlayedSeconds || 0),
    lastThirtyDaySeconds: Number(rawMileage?.lastThirtyDayPlayedSeconds || 0),
    tagline: String(rawMileage?.tagline || '').trim(),
    subscriptionCount: Number(rawStats?.subscriptionCount || subsList.length || 0),
    followingCount: Number(rawStats?.followingCount || 0),
    followerCount: Number(rawStats?.followerCount || 0),
  };

  const stickers = stickersR.status === 'fulfilled' ? stickersR.value.stickers : [];
  const stickersTotal =
    stickersR.status === 'fulfilled' ? Number(stickersR.value.total || stickers.length) : 0;

  const categories =
    catsR.status === 'fulfilled' && catsR.value
      ? extractItemsArray(catsR.value)
          .map((c) => ({
            id: String(c?.id || ''),
            name: String(c?.name || ''),
          }))
          .filter((c) => c.id && c.name)
      : [];

  return {
    loggedIn: true,
    hasMacContainer: hasMac,
    account,
    stats,
    mileage: {
      total: mTotalR.status === 'fulfilled' ? mTotalR.value.items : [],
      totalMore: mTotalR.status === 'fulfilled' ? mTotalR.value.loadMoreKey : null,
      thirtyDays: m30R.status === 'fulfilled' ? m30R.value.items : [],
      sevenDays: m7R.status === 'fulfilled' ? m7R.value.items : [],
    },
    stickers,
    stickersTotal,
    categories,
    inbox: inboxR.status === 'fulfilled' ? inboxR.value.episodes : [],
    inboxMore: inboxR.status === 'fulfilled' ? inboxR.value.loadMoreKey : null,
    discover:
      discR.status === 'fulfilled'
        ? discR.value
        : { episodes: [], podcasts: [], editorPicks: [], listenerPicks: [] },
    charts: {
      hot: hotR.status === 'fulfilled' ? hotR.value : [],
      trending: trendR.status === 'fulfilled' ? trendR.value : [],
      newStar: starR.status === 'fulfilled' ? starR.value : [],
    },
    subscriptions: subsList,
    favorites: favR.status === 'fulfilled' ? favR.value.episodes : [],
    favoritesMore: favR.status === 'fulfilled' ? favR.value.loadMoreKey : null,
    history: histR.status === 'fulfilled' ? histR.value.episodes : [],
    historyMore: histR.status === 'fulfilled' ? histR.value.loadMoreKey : null,
    cloudQueue: queueR.status === 'fulfilled' ? queueR.value : { sha: '', episodes: [] },
    downloads: listDownloads(stateDir),
  };
}

async function fetchPodcastDetail(stateDir, pidInput, order = 'desc', loadMoreKey = null) {
  const pid = extractHexId(pidInput) || String(pidInput || '').trim();
  if (!pid) throw new Error('缺少播客 ID');
  const cfg = readConfig(stateDir);
  if (!cfg.accessToken && !cfg.refreshToken) {
    return fetchPublicPodcast(pid, stateDir);
  }
  const cursor = decodeCursor(loadMoreKey);
  const [podR, epR, relR] = await Promise.allSettled([
    apiRequest(stateDir, `/v1/podcast/get?pid=${encodeURIComponent(pid)}`, { method: 'GET' }),
    apiRequest(stateDir, '/v1/episode/list', {
      method: 'POST',
      body: {
        pid,
        limit: '25',
        order: order === 'asc' ? 'asc' : 'desc',
        ...(cursor !== null ? { loadMoreKey: cursor } : {}),
      },
    }),
    cursor !== null
      ? Promise.resolve(null)
      : apiRequest(stateDir, '/v1/related-podcast/list', {
          method: 'POST',
          body: { pid, position: 'BOTTOM' },
        }),
  ]);
  if (podR.status === 'rejected' && epR.status === 'rejected') {
    return fetchPublicPodcast(pid, stateDir);
  }
  const rawPod = podR.status === 'fulfilled' ? podR.value?.data || podR.value : null;
  const podcast = normalizePodcast(rawPod);
  const episodes =
    epR.status === 'fulfilled'
      ? extractItemsArray(epR.value)
          .map((e) => normalizeEpisode(e, stateDir, rawPod))
          .filter(Boolean)
      : [];
  await mergeProgressIntoEpisodes(stateDir, episodes);
  const related =
    relR.status === 'fulfilled' && relR.value
      ? extractItemsArray(relR.value).map(normalizePodcast).filter(Boolean).slice(0, 9)
      : [];
  return {
    podcast,
    episodes,
    related,
    loadMoreKey:
      epR.status === 'fulfilled'
        ? encodeCursor(epR.value?.loadMoreKey ?? epR.value?.data?.loadMoreKey)
        : null,
    guest: false,
  };
}

async function fetchEpisodeDetail(stateDir, eidInput) {
  const eid = extractHexId(eidInput) || String(eidInput || '').trim();
  if (!eid) throw new Error('缺少单集 ID');
  const cfg = readConfig(stateDir);
  if (!cfg.accessToken && !cfg.refreshToken) {
    return fetchPublicEpisode(eid, stateDir);
  }
  let epRes;
  try {
    epRes = await apiRequest(stateDir, `/v1/episode/get?eid=${encodeURIComponent(eid)}`, {
      method: 'GET',
    });
  } catch {
    return fetchPublicEpisode(eid, stateDir);
  }
  const rawEp = epRes?.data || epRes;
  const episode = normalizeEpisode(rawEp, stateDir);
  if (!episode) throw new Error('未找到该单集');
  await mergeProgressIntoEpisodes(stateDir, [episode]);
  let claps = [];
  let clapBins = [];
  if (episode.duration > 0) {
    try {
      const clapRes = await apiRequest(stateDir, '/v1/clap/list', {
        method: 'POST',
        body: { eid: episode.eid, duration: episode.duration },
      });
      const wf = normalizeClapWaveform(clapRes, episode.duration, 40);
      claps = wf.claps;
      clapBins = wf.clapBins;
    } catch {
      claps = [];
      clapBins = [];
    }
  }
  return {
    episode,
    podcast: normalizePodcast(rawEp?.podcast),
    claps,
    clapBins,
    guest: false,
  };
}

async function resolvePlayableAudioUrl(stateDir, eid, fallbackAudioUrl = '') {
  const local = localFileForEid(stateDir, eid);
  if (local) return { target: local, isLocal: true };
  if (fallbackAudioUrl && /^https?:\/\//i.test(fallbackAudioUrl)) {
    return { target: ensureHttps(fallbackAudioUrl), isLocal: false };
  }
  const cfg = readConfig(stateDir);
  if (cfg.accessToken || cfg.refreshToken) {
    try {
      const epRes = await apiRequest(
        stateDir,
        `/v1/episode/get?eid=${encodeURIComponent(eid)}`,
        { method: 'GET' }
      );
      const rawEp = epRes?.data || epRes;
      const direct = rawEp?.media?.source?.url || rawEp?.enclosure?.url || '';
      if (direct && !rawEp?.isPrivateMedia) {
        return { target: ensureHttps(direct), isLocal: false };
      }
      const privRes = await apiRequest(
        stateDir,
        `/v1/private-media/get?dubbing=false&eid=${encodeURIComponent(eid)}`,
        { method: 'GET' }
      );
      const privUrl =
        privRes?.data?.url ||
        privRes?.data?.mediaUrl ||
        privRes?.data?.source?.url ||
        direct;
      if (privUrl) return { target: ensureHttps(privUrl), isLocal: false };
    } catch {
      /* fall through to public */
    }
  }
  const pub = await fetchPublicEpisode(eid, stateDir);
  if (pub?.episode?.audioUrl && !pub.episode.isPrivate) {
    return { target: pub.episode.audioUrl, isLocal: false };
  }
  throw new Error('无法获取该单集的音频地址（可能是未购买的付费节目或需要登录）');
}

async function fetchTranscript(stateDir, eid, mediaIdHint = '') {
  let mediaId = String(mediaIdHint || '').trim();
  if (!mediaId) {
    const det = await fetchEpisodeDetail(stateDir, eid);
    mediaId = det?.episode?.mediaId || '';
  }
  if (!mediaId) {
    return { status: 'unavailable', segments: [] };
  }
  const res = await apiRequest(stateDir, '/v1/episode-transcript/get', {
    method: 'POST',
    body: { eid, mediaId },
  });
  let inner = res?.data || {};
  if (inner?.data && typeof inner.data === 'object') inner = inner.data;
  const url = String(inner?.transcriptUrl || '').trim();
  if (!url) {
    return { status: 'unavailable', segments: [] };
  }
  const cdnRes = await fetch(ensureHttps(url), {
    headers: { 'User-Agent': APP_UA },
    signal: AbortSignal.timeout(25000),
  });
  if (!cdnRes.ok) {
    throw new Error(`拉取官方逐字稿失败（CDN HTTP ${cdnRes.status}）`);
  }
  const buf = await cdnRes.arrayBuffer();
  if (buf.byteLength > 10 * 1024 * 1024) {
    throw new Error('逐字稿体积超出 10 MiB 安全上限');
  }
  const arr = JSON.parse(Buffer.from(buf).toString('utf8'));
  if (!Array.isArray(arr)) return { status: 'unavailable', segments: [] };
  const segments = [];
  for (const seg of arr) {
    const text = String(seg?.text || '').trim();
    if (!text) continue;
    const sec = Math.max(0, Number(seg?.startMs || 0) / 1000);
    segments.push({ sec: Math.round(sec * 10) / 10, text });
  }
  return {
    status: segments.length ? 'available' : 'unavailable',
    segments,
  };
}

async function fetchComments(stateDir, eid, order = 'HOT', loadMoreKey = null) {
  const cursor = decodeCursor(loadMoreKey);
  const payload = {
    order: order === 'TIME' ? 'TIME' : 'HOT',
    owner: { id: eid, type: 'EPISODE' },
    ...(cursor !== null ? { loadMoreKey: cursor } : {}),
  };
  const res = await apiRequest(stateDir, '/v1/comment/list-primary', {
    method: 'POST',
    body: payload,
  });
  const comments = extractItemsArray(res).map(normalizeComment).filter(Boolean);
  return {
    comments,
    totalCount: Number(res?.totalCount || res?.data?.totalCount || comments.length),
    loadMoreKey: encodeCursor(res?.loadMoreKey ?? res?.data?.loadMoreKey),
  };
}

async function fetchCommentThread(stateDir, primaryCommentId) {
  const res = await apiRequest(stateDir, '/v1/comment/list-thread', {
    method: 'POST',
    body: { order: 'SMART', primaryCommentId },
  });
  const raw = res?.data?.replies || extractItemsArray(res);
  return { replies: raw.map(normalizeComment).filter(Boolean) };
}

async function createComment(stateDir, eid, text, replyToCommentId = '') {
  const clean = String(text || '').trim();
  if (!clean) throw new Error('评论内容不能为空');
  const body = {
    owner: { id: eid, type: 'EPISODE' },
    text: clean,
    ...(replyToCommentId ? { replyToCommentId } : {}),
  };
  const res = await apiRequest(stateDir, '/v1/comment/create', {
    method: 'POST',
    body,
  });
  return {
    comment: normalizeComment(res?.data?.data || res?.data || res),
    toast: String(res?.data?.toast || res?.toast || '评论已发布'),
  };
}

async function toggleCommentLike(stateDir, commentId, liked) {
  await apiRequest(stateDir, '/v1/comment/like-update', {
    method: 'POST',
    body: { id: commentId, liked: Boolean(liked), type: 'COMMENT' },
  });
  return { ok: true, id: commentId, liked: Boolean(liked) };
}

async function searchAll(stateDir, keyword, limit = 20) {
  const kw = String(keyword || '').trim();
  if (!kw) return { podcasts: [], episodes: [] };
  const cfg = readConfig(stateDir);
  if (!cfg.accessToken && !cfg.refreshToken) {
    const settled = await Promise.allSettled(
      GUEST_SEED_PIDS.map((pid) => fetchPublicPodcast(pid, stateDir))
    );
    const lkw = kw.toLowerCase();
    const matchText = (...fields) =>
      fields.some((f) => typeof f === 'string' && f.toLowerCase().includes(lkw));
    const podcasts = [];
    const episodes = [];
    for (const r of settled) {
      if (r.status !== 'fulfilled' || !r.value?.podcast) continue;
      const pod = r.value.podcast;
      if (matchText(pod.title, pod.author, pod.brief, pod.description)) {
        podcasts.push(pod);
      }
      for (const ep of Array.isArray(r.value.episodes) ? r.value.episodes : []) {
        if (matchText(ep.title, ep.podcastTitle, ep.author, ep.summary)) {
          episodes.push(ep);
        }
      }
    }
    if (podcasts.length > 0 || episodes.length > 0) {
      return {
        podcasts: podcasts.slice(0, limit),
        episodes: episodes.slice(0, limit),
        guest: true,
      };
    }
    throw new Error('全量搜索需先登录小宇宙（点击右上角手机扫码即可，零滑块验证码）');
  }
  const [podR, epR] = await Promise.allSettled([
    apiRequest(stateDir, '/v1/search/create', {
      method: 'POST',
      body: {
        keyword: kw,
        type: 'PODCAST',
        limit: String(limit),
        sourcePageName: '4',
        currentPageName: '4',
      },
    }),
    apiRequest(stateDir, '/v1/search/create', {
      method: 'POST',
      body: {
        keyword: kw,
        type: 'EPISODE',
        limit: String(limit),
        sourcePageName: '4',
        currentPageName: '4',
      },
    }),
  ]);
  if (podR.status === 'rejected' && epR.status === 'rejected') {
    throw podR.reason || epR.reason || new Error('小宇宙搜索请求失败');
  }
  const podcasts =
    podR.status === 'fulfilled'
      ? extractItemsArray(podR.value).map(normalizePodcast).filter(Boolean)
      : [];
  const episodes =
    epR.status === 'fulfilled'
      ? extractItemsArray(epR.value)
          .map((e) => normalizeEpisode(e, stateDir))
          .filter(Boolean)
      : [];
  await mergeProgressIntoEpisodes(stateDir, episodes);
  return { podcasts, episodes };
}

async function fetchFavorites(stateDir, loadMoreKey = null) {
  const cursor = decodeCursor(loadMoreKey);
  const res = await apiRequest(stateDir, '/v1/favorite/list', {
    method: 'POST',
    body: cursor !== null ? { loadMoreKey: cursor } : {},
  });
  const episodes = extractItemsArray(res)
    .map((e) => {
      const norm = normalizeEpisode(e, stateDir);
      if (norm) norm.favorited = true;
      return norm;
    })
    .filter(Boolean);
  await mergeProgressIntoEpisodes(stateDir, episodes);
  return {
    episodes,
    loadMoreKey: encodeCursor(res?.loadMoreKey ?? res?.data?.loadMoreKey),
  };
}

async function toggleFavorite(stateDir, eid, favorited) {
  await apiRequest(stateDir, '/v1/favorite/update', {
    method: 'POST',
    body: { eid, favorited: Boolean(favorited), sourcePageName: 8 },
  });
  return { ok: true, eid, favorited: Boolean(favorited) };
}

async function toggleSubscription(stateDir, pid, subscribe) {
  const res = await apiRequest(stateDir, '/v1/subscription/update', {
    method: 'POST',
    body: { pid, mode: subscribe ? 'ON' : 'OFF' },
  });
  return {
    ok: true,
    pid,
    subscribed: Boolean(subscribe),
    podcast: normalizePodcast(res?.data?.data || res?.data),
  };
}

async function toggleSubscriptionStar(stateDir, pid, starred) {
  const res = await apiRequest(stateDir, '/v1/subscription-star/update', {
    method: 'POST',
    body: { pid, withStar: Boolean(starred) },
  });
  return {
    ok: true,
    pid,
    starred: Boolean(starred),
    podcast: normalizePodcast(res?.data?.data || res?.data),
  };
}

async function createClap(stateDir, eid, timestampSec, durationSec) {
  await apiRequest(stateDir, '/v1/clap/create', {
    method: 'POST',
    body: {
      eid,
      timestamp: Math.max(0, Math.round(Number(timestampSec || 0))),
      duration: Math.max(1, Math.round(Number(durationSec || 1))),
    },
  });
  return { ok: true };
}

async function fetchHistory(stateDir, loadMoreKey = null) {
  const cursor = decodeCursor(loadMoreKey);
  const res = await apiRequest(stateDir, '/v1/episode-played/list-history', {
    method: 'POST',
    body: cursor !== null ? { loadMoreKey: cursor } : {},
  });
  const episodes = extractItemsArray(res)
    .map((h) => normalizeEpisode(h?.episode || h, stateDir))
    .filter(Boolean);
  await mergeProgressIntoEpisodes(stateDir, episodes);
  return {
    episodes,
    loadMoreKey: encodeCursor(res?.loadMoreKey ?? res?.data?.loadMoreKey),
  };
}

async function updateProgress(stateDir, eid, pid, progressSec, markPlayed = false) {
  const cfg = readConfig(stateDir);
  if (!cfg.accessToken && !cfg.refreshToken) return { ok: false, skipped: true };
  if (!eid || !pid) return { ok: false, skipped: true };
  const tasks = [
    apiRequest(stateDir, '/v1/playback-progress/update', {
      method: 'POST',
      body: {
        data: [
          {
            eid,
            pid,
            progress: Math.max(0, Math.round(Number(progressSec || 0))),
            playedAt: new Date().toISOString(),
          },
        ],
      },
    }),
  ];
  if (markPlayed) {
    tasks.push(
      apiRequest(stateDir, '/v1/episode-played/create', {
        method: 'POST',
        body: { eid },
      })
    );
  }
  await Promise.allSettled(tasks);
  return { ok: true };
}

// ---------------------------------------------------------------------------
// Resumable Local Episode Downloads
// ---------------------------------------------------------------------------

function sanitizeSegment(raw, fallback) {
  let s = String(raw || '')
    .replace(/[\x00-\x1f\\/:*?"<>|]+/g, '_')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, 96)
    .replace(/[. ]+$/g, '');
  if (/^(con|prn|aux|nul|com[1-9]|lpt[1-9])$/i.test(s)) s = `_${s}`;
  return s || fallback;
}

function listDownloads(stateDir) {
  const map = readDownloadsMap(stateDir);
  const out = [];
  let dirty = false;
  for (const [eid, rec] of Object.entries(map)) {
    try {
      const st = fs.statSync(rec.file);
      if (st.size > 0) {
        out.push({ ...rec, bytes: st.size, localFile: rec.file });
      } else {
        delete map[eid];
        dirty = true;
      }
    } catch {
      delete map[eid];
      dirty = true;
    }
  }
  if (dirty) {
    try { writeDownloadsMap(stateDir, map); } catch { /* ignore */ }
  }
  out.sort((a, b) => (b.downloadedAt || 0) - (a.downloadedAt || 0));
  return out;
}

async function downloadEpisode(stateDir, downloadDir, epMeta) {
  const eid = String(epMeta?.eid || '').trim();
  if (!eid) throw new Error('缺少单集 ID');
  const existing = localFileForEid(stateDir, eid);
  if (existing) {
    return { ok: true, eid, file: existing, cached: true };
  }
  let ep = epMeta;
  if (!ep?.title || (!ep?.audioUrl && !ep?.isPrivate)) {
    const det = await fetchEpisodeDetail(stateDir, eid);
    ep = det.episode;
  }
  const { target: audioUrl } = await resolvePlayableAudioUrl(stateDir, eid, ep.audioUrl);
  const urlPath = (() => {
    try { return new URL(audioUrl).pathname; } catch { return ''; }
  })();
  const extMatch = urlPath.match(/\.(m4a|mp3|aac|ogg|opus|wav)$/i);
  const ext = extMatch ? extMatch[1].toLowerCase() : 'm4a';
  const podFolder = sanitizeSegment(ep.podcastTitle, '小宇宙播客');
  const datePrefix = ep.pubDate ? `${ep.pubDate}_` : '';
  const baseName = `${datePrefix}${sanitizeSegment(ep.title, eid)}.${ext}`;
  const outDir = path.join(resolveDownloadDir(stateDir, downloadDir), podFolder);
  await fsp.mkdir(outDir, { recursive: true });
  const finalPath = path.join(outDir, baseName);
  const partPath = `${finalPath}.part`;

  let offset = 0;
  try { offset = fs.statSync(partPath).size; } catch { offset = 0; }
  const headers = { 'User-Agent': BROWSER_UA };
  if (offset > 0) headers.Range = `bytes=${offset}-`;

  const res = await fetch(audioUrl, {
    headers,
    signal: AbortSignal.timeout(20 * 60 * 1000),
  });
  if (!res.ok && res.status !== 206) {
    throw new Error(`下载音频失败（HTTP ${res.status}）`);
  }
  const appendMode = res.status === 206 && offset > 0;
  const ws = fs.createWriteStream(partPath, { flags: appendMode ? 'a' : 'w' });
  const reader = res.body.getReader();
  let bytes = appendMode ? offset : 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      bytes += value.byteLength;
      if (!ws.write(Buffer.from(value))) {
        await new Promise((r) => ws.once('drain', r));
      }
    }
  } finally {
    ws.end();
  }
  await new Promise((resolve, reject) => ws.on('finish', resolve).on('error', reject));
  await fsp.rename(partPath, finalPath);

  const map = readDownloadsMap(stateDir);
  map[eid] = {
    eid,
    pid: ep.pid || '',
    title: ep.title || '',
    podcastTitle: ep.podcastTitle || '',
    duration: Number(ep.duration || 0),
    pubDate: ep.pubDate || '',
    cover: ep.cover || '',
    file: finalPath,
    bytes,
    downloadedAt: Date.now(),
  };
  writeDownloadsMap(stateDir, map);
  return { ok: true, eid, file: finalPath, bytes };
}

async function deleteDownloadedEpisode(stateDir, eid) {
  const map = readDownloadsMap(stateDir);
  const rec = map[eid];
  if (rec?.file) {
    try { await fsp.rm(rec.file, { force: true }); } catch { /* ignore */ }
  }
  delete map[eid];
  writeDownloadsMap(stateDir, map);
  return { ok: true, eid };
}

// ---------------------------------------------------------------------------
// Background `mpv` Daemon & IPC Podcast Controller
// ---------------------------------------------------------------------------

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function cleanEnvForMpv() {
  const env = { ...process.env };
  for (const k of ['HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy']) {
    delete env[k];
  }
  const bypass = 'xiaoyuzhoufm.com,.xiaoyuzhoufm.com,.xyzcdn.net,localhost,127.0.0.1';
  env.NO_PROXY = env.NO_PROXY ? `${bypass},${env.NO_PROXY}` : bypass;
  env.no_proxy = env.NO_PROXY;
  return env;
}

function connectMpv(sockPath, timeoutMs = 600) {
  return new Promise((resolve) => {
    const s = net.connect(sockPath);
    let done = false;
    const onConnect = () => {
      if (done) return;
      done = true;
      clearTimeout(t);
      s.removeListener('error', onError);
      resolve(s);
    };
    const onError = () => {
      if (done) return;
      done = true;
      clearTimeout(t);
      s.removeListener('connect', onConnect);
      s.destroy();
      resolve(null);
    };
    const t = setTimeout(() => {
      if (done) return;
      done = true;
      s.removeListener('connect', onConnect);
      s.removeListener('error', onError);
      s.destroy();
      resolve(null);
    }, timeoutMs);
    s.once('connect', onConnect);
    s.once('error', onError);
  });
}

function makeMpvClient(sock) {
  let buf = '';
  let seq = 0;
  let closed = false;
  const pending = new Map();
  sock.setEncoding('utf8');
  const failAll = (reason) => {
    if (closed) return;
    closed = true;
    for (const [, finish] of pending) finish({ __error: reason });
    pending.clear();
  };
  sock.on('error', (err) => failAll(err?.message || 'socket error'));
  sock.on('close', () => failAll('closed'));
  sock.on('data', (d) => {
    buf += d;
    let nl;
    while ((nl = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, nl);
      buf = buf.slice(nl + 1);
      let msg;
      try { msg = JSON.parse(line); } catch { continue; }
      if (msg.request_id && pending.has(msg.request_id)) {
        const resolve = pending.get(msg.request_id);
        pending.delete(msg.request_id);
        resolve(
          msg.error === 'success' || msg.error === undefined
            ? msg.data
            : { __error: msg.error }
        );
      }
    }
  });
  const send = (command, timeoutMs = 4000) =>
    new Promise((resolve) => {
      if (closed || sock.destroyed) {
        resolve({ __error: 'closed' });
        return;
      }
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
  const waitClosed = (timeoutMs = 1500) => {
    if (closed || sock.destroyed) return Promise.resolve(true);
    return new Promise((resolve) => {
      const done = (v) => {
        clearTimeout(tm);
        sock.off('close', onClose);
        resolve(v);
      };
      const onClose = () => done(true);
      const tm = setTimeout(() => done(false), timeoutMs);
      if (typeof tm.unref === 'function') tm.unref();
      sock.once('close', onClose);
    });
  };
  return {
    send,
    waitClosed,
    close: () => {
      failAll('closed');
      try { sock.destroy(); } catch { /* ignore */ }
    },
  };
}

function acquireLockDir(lockDir) {
  for (let retry = 0; retry < 2; retry++) {
    try {
      fs.mkdirSync(lockDir);
      return true;
    } catch (err) {
      if (err.code !== 'EEXIST') return false;
      try {
        if (Date.now() - fs.statSync(lockDir).mtimeMs > 15000) {
          fs.rmSync(lockDir, { recursive: true, force: true });
          continue;
        }
      } catch {
        continue;
      }
      return false;
    }
  }
  return false;
}

async function ensureMpv(stateDir, sockPath) {
  ensureStateDir(stateDir);
  let sock = await connectMpv(sockPath, 300);
  if (sock) return makeMpvClient(sock);

  const lockDir = path.join(stateDir, 'mpv.start.lock');
  const logFile = path.join(stateDir, 'mpv.log');
  const deadline = Date.now() + 9000;

  if (!acquireLockDir(lockDir)) {
    while (Date.now() < deadline) {
      await sleep(200);
      sock = await connectMpv(sockPath, 300);
      if (sock) return makeMpvClient(sock);
    }
    throw new Error('等待 mpv 播放器启动超时');
  }

  try {
    sock = await connectMpv(sockPath, 250);
    if (sock) return makeMpvClient(sock);
    if (process.platform !== 'win32' && fs.existsSync(sockPath)) {
      try { fs.unlinkSync(sockPath); } catch { /* ignore */ }
    }
    const outFd = fs.openSync(logFile, 'a');
    let spawnErr = null;
    let exitedCode = null;
    try {
      const child = spawn(
        mpvBinary,
        [
          '--idle=yes',
          '--no-video',
          '--force-window=no',
          '--audio-display=no',
          '--no-terminal',
          '--keep-open=no',
          `--input-ipc-server=${sockPath}`,
          '--volume=75',
        ],
        {
          detached: true,
          windowsHide: true,
          stdio: ['ignore', outFd, outFd],
          env: cleanEnvForMpv(),
        }
      );
      child.on('error', (e) => { spawnErr = e; });
      child.on('exit', (code) => { exitedCode = code ?? 1; });
      child.unref();
    } finally {
      try { fs.closeSync(outFd); } catch { /* ignore */ }
    }

    while (Date.now() < deadline) {
      if (spawnErr || exitedCode !== null) break;
      await sleep(220);
      sock = await connectMpv(sockPath, 300);
      if (sock) return makeMpvClient(sock);
    }
    if (spawnErr && spawnErr.code === 'ENOENT') {
      const hint =
        process.platform === 'darwin'
          ? 'macOS: brew install mpv'
          : process.platform === 'win32'
            ? 'Windows: winget install mpv 或 scoop install mpv'
            : 'Linux: sudo apt install mpv';
      throw new Error(`未检测到 mpv 播放器，请先安装 mpv（${hint}）`);
    }
  } finally {
    try { fs.rmSync(lockDir, { recursive: true, force: true }); } catch { /* ignore */ }
  }
  throw new Error('mpv 播放器未能启动，请确认本机已安装 mpv');
}

async function quitMpv(stateDir, sockPath, waitMs = 1500) {
  const sock = await connectMpv(sockPath, 300);
  if (!sock) return { ok: true, quit: true, running: false };
  const client = makeMpvClient(sock);
  const closed = client.waitClosed(waitMs);
  try {
    await client.send(['quit'], waitMs);
    await closed;
  } finally {
    client.close();
  }
  if (process.platform !== 'win32' && fs.existsSync(sockPath)) {
    try { fs.unlinkSync(sockPath); } catch { /* ignore */ }
  }
  return { ok: true, quit: true, running: false };
}

async function withMpv(stateDir, sockPath, onlyIfRunning, fn) {
  let client;
  if (onlyIfRunning) {
    const sock = await connectMpv(sockPath, 250);
    if (!sock) return null;
    client = makeMpvClient(sock);
  } else {
    client = await ensureMpv(stateDir, sockPath);
  }
  try {
    return await fn(client);
  } finally {
    client.close();
  }
}

let playGeneration = 0;

async function playEpisode(stateDir, sockPath, opts = {}) {
  const myGen = ++playGeneration;
  const eid = String(opts.eid || '').trim();
  const pid = String(opts.pid || '').trim();
  const audioHint = String(opts.audioUrl || '').trim();
  const startSec = Math.max(0, Number(opts.startSec || 0));
  const speed = Math.min(3.0, Math.max(0.5, Number(opts.speed || 1.0)));
  const volume = Math.min(100, Math.max(0, Number(opts.volume ?? 75)));

  const { target, isLocal } = await resolvePlayableAudioUrl(stateDir, eid, audioHint);
  if (myGen !== playGeneration) return { cancelled: true };

  return withMpv(stateDir, sockPath, false, async (mpv) => {
    await mpv.send(['set_property', 'volume', volume]);
    await mpv.send(['set_property', 'speed', speed]);
    await mpv.send(['loadfile', target, 'replace']);
    await mpv.send(['set_property', 'pause', false]);
    if (startSec > 2) {
      for (let i = 0; i < 20; i++) {
        if (myGen !== playGeneration) break;
        await sleep(110);
        const dur = await mpv.send(['get_property', 'duration']);
        if (typeof dur === 'number' && dur > 0) {
          if (startSec < dur - 5) {
            await mpv.send(['seek', startSec, 'absolute']);
          }
          break;
        }
      }
    }
    if (eid && pid) {
      updateProgress(stateDir, eid, pid, startSec, true).catch(() => {});
    }
    return { ok: true, eid, target, isLocal, startSec, speed, volume };
  });
}

async function playerCommand(stateDir, sockPath, action, value) {
  const onlyRunning = action !== 'play';
  const res = await withMpv(stateDir, sockPath, onlyRunning, async (mpv) => {
    if (action === 'toggle') {
      const p = await mpv.send(['get_property', 'pause']);
      const next = p !== true;
      await mpv.send(['set_property', 'pause', next]);
      return { paused: next };
    }
    if (action === 'play') {
      await mpv.send(['set_property', 'pause', false]);
      return { paused: false };
    }
    if (action === 'pause') {
      await mpv.send(['set_property', 'pause', true]);
      return { paused: true };
    }
    if (action === 'seek') {
      await mpv.send(['seek', Math.max(0, Number(value || 0)), 'absolute']);
      return { ok: true };
    }
    if (action === 'seek-rel') {
      await mpv.send(['seek', Number(value || 0), 'relative']);
      return { ok: true };
    }
    if (action === 'speed') {
      const sp = Math.min(3.0, Math.max(0.5, Number(value || 1.0)));
      await mpv.send(['set_property', 'speed', sp]);
      return { speed: sp };
    }
    if (action === 'volume') {
      const vol = Math.min(100, Math.max(0, Number(value ?? 75)));
      await mpv.send(['set_property', 'volume', vol]);
      return { volume: vol };
    }
    throw new Error(`Unknown player action: ${action}`);
  });
  return res || { inactive: true };
}

async function playerStatus(stateDir, sockPath) {
  const props = await withMpv(stateDir, sockPath, true, async (mpv) => {
    const keys = ['pause', 'time-pos', 'duration', 'volume', 'speed', 'idle-active', 'eof-reached'];
    const vals = await Promise.all(keys.map((k) => mpv.send(['get_property', k], 1200)));
    const isErr = (v) => v && typeof v === 'object' && '__error' in v;
    return {
      active: true,
      paused: isErr(vals[0]) ? true : Boolean(vals[0]),
      pos: isErr(vals[1]) ? 0 : Number(vals[1] || 0),
      duration: isErr(vals[2]) ? 0 : Number(vals[2] || 0),
      volume: isErr(vals[3]) ? 75 : Number(vals[3] ?? 75),
      speed: isErr(vals[4]) ? 1.0 : Number(vals[4] || 1.0),
      idle: isErr(vals[5]) ? false : Boolean(vals[5]),
      eof: isErr(vals[6]) ? false : Boolean(vals[6]),
    };
  });
  return props || { active: false };
}

// ---------------------------------------------------------------------------
// NDJSON RPC Dispatcher
// ---------------------------------------------------------------------------

function parsePayloadArg(arg) {
  if (!arg) return {};
  if (typeof arg === 'object') return arg;
  try { return JSON.parse(String(arg)); } catch { return {}; }
}

async function dispatch(args, stateDir, downloadDir, sockPath) {
  const [cmd, ...rest] = args;
  switch (cmd) {
    case 'auth-status': {
      const cfg = readConfig(stateDir);
      return {
        loggedIn: Boolean(cfg.accessToken || cfg.refreshToken),
        hasMacContainer: hasMacAppContainer(),
        account: cfg.profile || null,
      };
    }
    case 'qr-create':
      return qrCreate(stateDir);
    case 'qr-poll':
      return qrPoll(stateDir, rest[0]);
    case 'import-mac-app':
      return importMacAppLogin(stateDir);
    case 'token-login':
      return loginWithToken(stateDir, rest[0]);
    case 'logout': {
      updateConfig(stateDir, {
        accessToken: '',
        refreshToken: '',
        profile: null,
        explicitLogout: true,
      });
      return { ok: true };
    }
    case 'home-bundle': {
      const p = parsePayloadArg(rest[0]);
      return fetchHomeBundle(stateDir, p.subSortBy || 'latestEpisodePubDate');
    }
    case 'inbox': {
      const p = parsePayloadArg(rest[0]);
      return fetchInbox(stateDir, p.loadMoreKey || null);
    }
    case 'discover':
      return fetchDiscover(stateDir);
    case 'refresh-recommend':
      return refreshRecommend(stateDir);
    case 'category-content': {
      const p = parsePayloadArg(rest[0]);
      return fetchCategoryContent(
        stateDir,
        p.categoryId || rest[0],
        p.tab || 'HOT',
        p.loadMoreKey || null
      );
    }
    case 'mileage-list': {
      const p = parsePayloadArg(rest[0]);
      return fetchMileageList(stateDir, p.rank || 'TOTAL', p.loadMoreKey || null);
    }
    case 'top-list':
      return { episodes: await fetchTopList(stateDir, rest[0] || 'HOT_EPISODES_IN_24_HOURS') };
    case 'subscriptions': {
      const p = parsePayloadArg(rest[0]);
      return fetchSubscriptions(stateDir, p.sortBy || 'latestEpisodePubDate');
    }
    case 'subscribe': {
      const p = parsePayloadArg(rest[0]);
      return toggleSubscription(stateDir, p.pid, Boolean(p.subscribe));
    }
    case 'subscription-star': {
      const p = parsePayloadArg(rest[0]);
      return toggleSubscriptionStar(stateDir, p.pid, Boolean(p.starred));
    }
    case 'podcast-detail': {
      const p = parsePayloadArg(rest[0]);
      return fetchPodcastDetail(stateDir, p.pid || rest[0], p.order || 'desc', p.loadMoreKey || null);
    }
    case 'episode-detail': {
      const p = parsePayloadArg(rest[0]);
      return fetchEpisodeDetail(stateDir, p.eid || rest[0]);
    }
    case 'transcript': {
      const p = parsePayloadArg(rest[0]);
      return fetchTranscript(stateDir, p.eid, p.mediaId || '');
    }
    case 'comments': {
      const p = parsePayloadArg(rest[0]);
      return fetchComments(stateDir, p.eid, p.order || 'HOT', p.loadMoreKey || null);
    }
    case 'comment-thread': {
      const p = parsePayloadArg(rest[0]);
      return fetchCommentThread(stateDir, p.commentId || rest[0]);
    }
    case 'comment-create': {
      const p = parsePayloadArg(rest[0]);
      return createComment(stateDir, p.eid, p.text, p.replyToCommentId || '');
    }
    case 'comment-like': {
      const p = parsePayloadArg(rest[0]);
      return toggleCommentLike(stateDir, p.id, Boolean(p.liked));
    }
    case 'search': {
      const p = parsePayloadArg(rest[0]);
      return searchAll(stateDir, p.keyword || rest[0], Number(p.limit || 20));
    }
    case 'favorites': {
      const p = parsePayloadArg(rest[0]);
      return fetchFavorites(stateDir, p.loadMoreKey || null);
    }
    case 'favorite-toggle': {
      const p = parsePayloadArg(rest[0]);
      return toggleFavorite(stateDir, p.eid, Boolean(p.favorited));
    }
    case 'clap-create': {
      const p = parsePayloadArg(rest[0]);
      return createClap(stateDir, p.eid, p.timestamp, p.duration);
    }
    case 'history': {
      const p = parsePayloadArg(rest[0]);
      return fetchHistory(stateDir, p.loadMoreKey || null);
    }
    case 'queue-pull':
      return fetchCloudQueue(stateDir);
    case 'queue-sync': {
      const p = parsePayloadArg(rest[0]);
      return syncCloudQueue(stateDir, p.eids || []);
    }
    case 'progress-update': {
      const p = parsePayloadArg(rest[0]);
      return updateProgress(stateDir, p.eid, p.pid, p.progress, Boolean(p.markPlayed));
    }
    case 'play-episode':
      return playEpisode(stateDir, sockPath, parsePayloadArg(rest[0]));
    case 'player-cmd':
      return playerCommand(stateDir, sockPath, rest[0], rest[1]);
    case 'player-status':
      return playerStatus(stateDir, sockPath);
    case 'quit-mpv':
      return quitMpv(stateDir, sockPath);
    case 'downloads-list':
      return { downloads: listDownloads(stateDir) };
    case 'download-episode':
      return downloadEpisode(stateDir, downloadDir, parsePayloadArg(rest[0]));
    case 'delete-download':
      return deleteDownloadedEpisode(stateDir, rest[0]);
    default:
      throw new Error(`Unsupported xyz-worker command: ${cmd}`);
  }
}

let inFlight = 0;
let stdinClosed = false;
function maybeExitOnDrain() {
  if (stdinClosed && inFlight === 0) process.exit(0);
}

if (cliQuitMpv) {
  quitMpv(defaultStateDir, resolveMpvSock(defaultStateDir))
    .then((res) => {
      process.stdout.write(JSON.stringify(res) + '\n');
      process.exit(0);
    })
    .catch((err) => {
      process.stderr.write(JSON.stringify({ ok: false, error: err?.message || String(err) }) + '\n');
      process.exit(1);
    });
} else {
  process.stdin.setEncoding('utf8');
  const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
  rl.on('line', (line) => {
    if (!line.trim()) return;
    let req;
    try { req = JSON.parse(line); } catch { return; }
    const id = req.id;
    const stDir = req.stateDir || defaultStateDir;
    const dlDir = req.downloadDir || '';
    const sock = req.mpvSock || resolveMpvSock(stDir);
    if (req.mpvBin && typeof req.mpvBin === 'string') mpvBinary = req.mpvBin;
    inFlight++;
    dispatch(Array.isArray(req.args) ? req.args : [], stDir, dlDir, sock)
      .then((data) => {
        process.stdout.write(JSON.stringify({ id, ok: true, data }) + '\n');
      })
      .catch((err) => {
        process.stdout.write(
          JSON.stringify({
            id,
            ok: false,
            code: err?.code || '',
            error: err?.message || String(err),
          }) + '\n'
        );
      })
      .finally(() => {
        inFlight--;
        maybeExitOnDrain();
      });
  });
  rl.on('close', () => {
    stdinClosed = true;
    maybeExitOnDrain();
  });
}
