#!/usr/bin/env node
// Self-contained Keep-Alive NDJSON worker for `egaf-ncm' (zero npm dependencies).
// Handles NetEase Cloud Music WeAPI encryption, stateful SMS / QR / Cookie login,
// built-in QR PNG generation (no external `qrencode' needed), CDN bad-node failover,
// `mpv' daemon & IPC queue management, 4-minute signed URL auto-refresh, and
// lossless audio downloads using only Node.js >= 18 standard library modules.

import crypto from 'node:crypto';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import zlib from 'node:zlib';

const BASE_URL = process.env.NETEASE_API_BASE_URL || 'https://music.163.com';
const EAPI_BASE_URL = process.env.NETEASE_API_BASE_URL || 'https://interfacepc.music.163.com';
const EAPI_KEY = 'e82ckenh8dichen8';
const NONCE = '0CoJUm6Qyw8W8jud';
const IV = '0102030405060708';
const PUBKEY = '010001';
const MODULUS =
  '00e0b509f6259df8642dbc35662901477df22677ec152b5ff68ace615bb7b725152b3ab17a876aea8a5aa76d2e417629ec4ee341f56135fccf695280104e0312ecbda92557c93870114af6c9d05c4f7f0c3685b7a46bee255932575cce10b424d813cfe4875d3e82047b97ddef52741d546b8e289dc6935b3ece0462db0a22b8e7';
const UA =
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36 Edg/124.0.0.0';
const MAC_UA =
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
const WORKER_DEVICE_ID = crypto.randomBytes(26).toString('hex').toUpperCase();
const WORKER_BUILDVER = String(Math.floor(Date.now() / 1000));
const WEB_SYNTH_COOKIE_KEYS = new Set([
  'WEVNSM',
  'WNMCID',
  '_ntes_nuid',
  '_ntes_nnid',
  'ntes_kaola_ad',
  '__remember_me',
]);
const GUEST_BASE_COOKIE = (() => {
  const alpha = 'abcdefghijklmnopqrstuvwxyz';
  const rb = crypto.randomBytes(6);
  let wnmcPrefix = '';
  for (let i = 0; i < 6; i++) wnmcPrefix += alpha[rb[i] % alpha.length];
  const now = String(Date.now());
  const nuid = crypto.randomBytes(16).toString('hex');
  return [
    'os=pc',
    'appver=3.1.17.204416',
    'osver=Microsoft-Windows-10-Professional-build-19045-64bit',
    'channel=netease',
    'WEVNSM=1.0.0',
    'ntes_kaola_ad=1',
    '__remember_me=true',
    `WNMCID=${wnmcPrefix}.${now}.01.0`,
    `_ntes_nuid=${nuid}`,
    `_ntes_nnid=${nuid},${now}`,
  ].join('; ');
})();
const RISK_CODES = new Set([8860, -462, 8821]);
const CREDENTIAL_ERROR_CODES = new Set([501, 502, 503]);

// CLI args: node netease-worker.mjs [--quit-mpv] [--state-dir DIR] [--mpv-sock PATH] [--mpv-bin BIN]
let defaultStateDir = path.join(os.homedir(), '.emacs.d', 'egaf-ncm');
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
    return `\\\\.\\pipe\\egaf-ncm-mpv-${user}`;
  }
  const cand = path.join(stateDir, 'mpv.sock');
  if (Buffer.byteLength(cand, 'utf8') < 96) return cand;
  const uid = typeof process.getuid === 'function' ? process.getuid() : 'u';
  const shortDir = path.join(os.tmpdir(), `egaf-ncm-${uid}`);
  fs.mkdirSync(shortDir, { recursive: true, mode: 0o700 });
  return path.join(shortDir, 'mpv.sock');
}

// Persistent session cookie jar across multi-step SMS & QR login challenges
let sessionJar = '';
let lastAuthCookie = '';
let cachedUid = null;
let cachedUidCookie = '';
let cachedLikedPid = null;
let cachedLikedPidCookie = '';
let urlsFetchedAt = 0;
let keepaliveTimer = null;
let keepaliveInFlight = false;
let queueGen = 0;
let latestPlayGen = 0;
let tmpFileSeq = 0;
let playbackChain = Promise.resolve();

function serializePlayback(fn) {
  const next = playbackChain.then(fn, fn);
  playbackChain = next.catch(() => {});
  return next;
}

function clearAuthFromSessionJar() {
  if (!sessionJar) return;
  const kept = [];
  for (const seg of String(sessionJar).split(/;\s*/)) {
    const idx = seg.indexOf('=');
    if (idx > 0) {
      const k = seg.slice(0, idx).trim();
      if (k && k !== 'MUSIC_U' && k !== '__csrf') kept.push(seg);
    }
  }
  sessionJar = kept.join('; ');
}

function mergeCookieStrings(...parts) {
  const map = new Map();
  for (const part of parts) {
    if (!part) continue;
    for (const seg of String(part).split(/;\s*/)) {
      const idx = seg.indexOf('=');
      if (idx > 0) {
        const k = seg.slice(0, idx).trim();
        const v = seg.slice(idx + 1).trim();
        if (k && !/^(path|expires|max-age|domain|samesite|secure|httponly)$/i.test(k)) {
          map.set(k, v);
        }
      }
    }
  }
  return [...map].map(([k, v]) => `${k}=${v}`).join('; ');
}

function absorbSetCookies(setCookies) {
  if (!Array.isArray(setCookies) || !setCookies.length) return false;
  let gotMusicU = false;
  const firstPairs = [];
  for (const raw of setCookies) {
    const kv = String(raw).split(';')[0].trim();
    if (kv.startsWith('MUSIC_U=') && kv.length > 10) gotMusicU = true;
    if (kv.includes('=')) firstPairs.push(kv);
  }
  sessionJar = mergeCookieStrings(sessionJar, firstPairs.join('; '));
  return gotMusicU;
}

function absorbBodyCookie(rawCookie, skipJar = false) {
  if (!rawCookie || typeof rawCookie !== 'string') return false;
  let gotMusicU = false;
  const cleaned = rawCookie.replace(/;;+/g, ';');
  for (const seg of cleaned.split(/;\s*/)) {
    const idx = seg.indexOf('=');
    if (idx > 0) {
      const k = seg.slice(0, idx).trim();
      const v = seg.slice(idx + 1).trim();
      if (k === 'MUSIC_U' && v.length > 2) gotMusicU = true;
    }
  }
  if (!skipJar) {
    sessionJar = mergeCookieStrings(sessionJar, cleaned);
  }
  return gotMusicU;
}

function effectiveCookie(reqCookie, skipSessionJar = false) {
  const clean = (reqCookie || '').trim();
  if (clean !== lastAuthCookie) {
    lastAuthCookie = clean;
    cachedUid = null;
    cachedUidCookie = '';
    cachedLikedPid = null;
    cachedLikedPidCookie = '';
  }
  return skipSessionJar
    ? mergeCookieStrings(GUEST_BASE_COOKIE, clean)
    : mergeCookieStrings(GUEST_BASE_COOKIE, sessionJar, clean);
}

// ---------------------------------------------------------------------------
// Config, Queue & Downloads JSON Persistence (`0600` permissions for secrets)
// ---------------------------------------------------------------------------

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
  ensureStateDir(dir);
  const tmp = `${file}.tmp.${process.pid}.${Date.now()}.${++tmpFileSeq}`;
  const payload = JSON.stringify(obj, null, 2) + '\n';
  try {
    fs.writeFileSync(tmp, payload, { encoding: 'utf8', mode });
    for (let attempt = 0; attempt < 3; attempt++) {
      try {
        fs.renameSync(tmp, file);
        return;
      } catch (err) {
        if ((err.code === 'EPERM' || err.code === 'EBUSY') && attempt < 2) {
          continue;
        }
        throw err;
      }
    }
  } catch (err) {
    try { fs.rmSync(tmp, { force: true }); } catch { /* ignore */ }
    throw err;
  }
}

function readConfig(stateDir) {
  const cfg = readJsonSafe(path.join(stateDir, 'config.json'), {});
  return cfg && typeof cfg === 'object' && !Array.isArray(cfg) ? cfg : {};
}

function updateConfig(stateDir, patch) {
  const cur = readConfig(stateDir);
  const next = { ...cur };
  for (const [k, v] of Object.entries(patch)) {
    if (v === null || v === undefined) delete next[k];
    else next[k] = v;
  }
  writeJsonAtomic(path.join(stateDir, 'config.json'), next, 0o600);
  return next;
}

function resolveQuality(stateDir) {
  const cfg = readConfig(stateDir);
  return String(cfg.quality || 'lossless').trim() || 'lossless';
}

function resolveDownloadDir(stateDir, explicitDir) {
  if (explicitDir && String(explicitDir).trim()) {
    const d = String(explicitDir).trim();
    return d.startsWith('~/') ? path.join(os.homedir(), d.slice(2)) : path.resolve(d);
  }
  const cfg = readConfig(stateDir);
  if (cfg.download_dir && String(cfg.download_dir).trim()) {
    const d = String(cfg.download_dir).trim();
    return d.startsWith('~/') ? path.join(os.homedir(), d.slice(2)) : path.resolve(d);
  }
  return path.join(os.homedir(), 'Music', '网易云音乐');
}

function loadDownloadsMap(stateDir) {
  const raw = readJsonSafe(path.join(stateDir, 'downloads.json'), {});
  return raw && typeof raw === 'object' && !Array.isArray(raw) ? raw : {};
}

function saveDownloadsMap(stateDir, data) {
  writeJsonAtomic(path.join(stateDir, 'downloads.json'), data, 0o644);
}

function listLiveDownloads(stateDir) {
  const map = loadDownloadsMap(stateDir);
  const found = Object.values(map).filter(
    (e) => e && typeof e === 'object' && typeof e.file === 'string' && fs.existsSync(e.file)
  );
  found.sort((a, b) => String(b.at || '').localeCompare(String(a.at || '')));
  return { count: found.length, total: found.length, downloads: found };
}

// ---------------------------------------------------------------------------
// NetEase WeAPI Crypto & HTTP Transport
// ---------------------------------------------------------------------------

function aesEncrypt(text, key) {
  const c = crypto.createCipheriv('aes-128-cbc', Buffer.from(key), Buffer.from(IV));
  return Buffer.concat([c.update(text, 'utf8'), c.final()]).toString('base64');
}

function modPow(b, e, m) {
  let r = 1n;
  b %= m;
  while (e > 0n) {
    if (e & 1n) r = (r * b) % m;
    b = (b * b) % m;
    e >>= 1n;
  }
  return r;
}

function rsaEncrypt(text) {
  const hex = Buffer.from(text).reverse().toString('hex');
  return modPow(BigInt('0x' + hex), BigInt('0x' + PUBKEY), BigInt('0x' + MODULUS))
    .toString(16)
    .padStart(256, '0');
}

function cookieValue(cookie, name) {
  const m = (cookie || '').match(new RegExp('(?:^|;\\s*)' + name + '=([^;]*)'));
  return m ? m[1] : '';
}

function weapi(data, cookie) {
  const secret = crypto.randomBytes(8).toString('hex').slice(0, 16);
  const plain = JSON.stringify({ ...data, csrf_token: cookieValue(cookie, '__csrf') });
  return {
    params: aesEncrypt(aesEncrypt(plain, NONCE), secret),
    encSecKey: rsaEncrypt(secret),
  };
}

function eapi(uri, data) {
  const text = JSON.stringify(data);
  const message = `nobody${uri}use${text}md5forencrypt`;
  const digest = crypto.createHash('md5').update(message).digest('hex');
  const plain = `${uri}-36cd479b6b5-${text}-36cd479b6b5-${digest}`;
  const cipher = crypto.createCipheriv('aes-128-ecb', Buffer.from(EAPI_KEY), null);
  return {
    params: Buffer.concat([cipher.update(plain, 'utf8'), cipher.final()])
      .toString('hex')
      .toUpperCase(),
  };
}

function extractSetCookies(headers) {
  if (typeof headers.getSetCookie === 'function') {
    return headers.getSetCookie();
  }
  const raw = headers.get('set-cookie');
  if (!raw) return [];
  return raw.split(/,(?=\s*[^;=,\s]+=)/);
}

async function httpPost(url, bodyObj, cookie, opts = {}) {
  const skipJar = Boolean(opts.skipSessionJar);
  const effCookie = opts.rawCookieHeader !== undefined
    ? opts.rawCookieHeader
    : effectiveCookie(cookie, skipJar);
  const res = await fetch(url, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/x-www-form-urlencoded',
      ...(opts.omitReferer ? {} : { Referer: 'https://music.163.com/' }),
      'User-Agent': opts.userAgent || UA,
      ...(effCookie ? { Cookie: effCookie } : {}),
    },
    body: new URLSearchParams(bodyObj).toString(),
    signal: AbortSignal.timeout(opts.timeoutMs || 25_000),
  });
  const setCookies = extractSetCookies(res.headers);
  let gotMusicU = skipJar
    ? setCookies.some((raw) => {
        const kv = String(raw).split(';')[0].trim();
        return kv.startsWith('MUSIC_U=') && kv.length > 10;
      })
    : absorbSetCookies(setCookies);
  const text = await res.text();
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    throw new Error(`Invalid JSON (HTTP ${res.status}): ${text.slice(0, 120)}`);
  }
  if (parsed && typeof parsed === 'object') {
    if (typeof parsed.cookie === 'string' && absorbBodyCookie(parsed.cookie, skipJar)) {
      gotMusicU = true;
    }
    Object.defineProperty(parsed, '__gotMusicU', { value: gotMusicU, enumerable: false });
  }
  return parsed;
}

const weapiPost = (ep, data, cookie, opts) => {
  const eff = effectiveCookie(cookie, Boolean(opts && opts.skipSessionJar));
  const csrf = encodeURIComponent(cookieValue(eff, '__csrf'));
  const url = `${BASE_URL}/weapi/${ep}${csrf ? `?csrf_token=${csrf}` : ''}`;
  return httpPost(url, weapi(data || {}, eff), cookie, opts);
};

const eapiPost = (ep, data, cookie, opts) => {
  const skipJar = Boolean(opts && opts.skipSessionJar);
  const cleanPath = String(ep).replace(/^\/?(?:eapi|api)\//, '');
  const uri = `/api/${cleanPath}`;
  const jarSource = skipJar ? String(cookie || '') : mergeCookieStrings(sessionJar, cookie);
  const header = {
    osver: '15.5',
    deviceId: cookieValue(jarSource, 'deviceId') || WORKER_DEVICE_ID,
    os: 'osx',
    appver: '3.1.10.5100',
    versioncode: '140',
    mobilename: '',
    buildver: cookieValue(jarSource, 'buildver') || WORKER_BUILDVER,
    resolution: '1920x1080',
    __csrf: cookieValue(jarSource, '__csrf'),
    channel: 'netease',
    requestId: `${Date.now()}_${String(Math.floor(Math.random() * 1000)).padStart(4, '0')}`,
  };
  const musicU = cookieValue(jarSource, 'MUSIC_U');
  if (musicU) header.MUSIC_U = musicU;
  const nmtid = cookieValue(jarSource, 'NMTID');
  if (nmtid) header.NMTID = nmtid;
  const headerCookies = Object.entries(header).map(
    ([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`
  );
  for (const seg of String(jarSource).split(/;\s*/)) {
    const idx = seg.indexOf('=');
    if (idx > 0) {
      const k = seg.slice(0, idx).trim();
      if (k && !(k in header) && !WEB_SYNTH_COOKIE_KEYS.has(k)) {
        headerCookies.push(seg);
      }
    }
  }
  const url = `${EAPI_BASE_URL}/eapi/${cleanPath}`;
  return httpPost(
    url,
    eapi(uri, { ...(data || {}), e_r: false, header }),
    cookie,
    { ...opts, rawCookieHeader: headerCookies.join('; '), userAgent: MAC_UA, omitReferer: true }
  );
};

const plainPost = (ep, data, cookie, opts) =>
  httpPost(`${BASE_URL}/${ep}`, data || {}, cookie, opts);

// ---------------------------------------------------------------------------
// Zero-Dependency QR Code (Versions 1..10, EC Level L, Byte Mode) -> PNG Writer
// ---------------------------------------------------------------------------

// Total codewords & EC codewords per block for QR Versions 1..10 at EC Level L:
// [version, totalDataCodewords, ecCodewordsPerBlock, numBlocksGroup1, dataPerBlock1, numBlocksGroup2, dataPerBlock2, alignPositions]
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
  pushBits(0b0100, 4); // Byte mode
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
  // Reserve format info & dark module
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

  // Place data bits in upward/downward 2-column zig-zag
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
    const fbits = qrFormatBits(0b01, mask); // EC Level L = 01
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
  // 8-bit RGB PNG so ImageIO / GdkPixbuf / WIC decode uniformly with zero palette quirks
  const rowStride = 1 + dim * 3;
  const raw = Buffer.alloc(dim * rowStride, 255);
  for (let y = 0; y < dim; y++) {
    const rowOff = y * rowStride;
    raw[rowOff] = 0; // filter type 0 (None)
    const mr = Math.floor(y / scale) - margin;
    if (mr < 0 || mr >= n) continue;
    for (let x = 0; x < dim; x++) {
      const mc = Math.floor(x / scale) - margin;
      if (mc >= 0 && mc < n && matrix[mr][mc]) {
        const px = rowOff + 1 + x * 3;
        raw[px] = 17;
        raw[px + 1] = 24;
        raw[px + 2] = 39;
      }
    }
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(dim, 0);
  ihdr.writeUInt32BE(dim, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 2; // truecolor RGB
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
// CDN Bad-Node Failover (`m804`/`m704` -> `m801..m803`, `m10..m11`)
// ---------------------------------------------------------------------------

const CDN_FAMILIES = {
  jd: ['m801.music.126.net', 'm802.music.126.net', 'm803.music.126.net',
       'm701.music.126.net', 'm702.music.126.net', 'm703.music.126.net'],
  ym: ['m10.music.126.net', 'm11.music.126.net'],
};

function cdnFamily(url) {
  if (!url) return null;
  if (url.includes('/jdymusic/')) return 'jd';
  if (url.includes('/ymusic/')) return 'ym';
  return null;
}

function replaceHost(url, host) {
  try {
    const u = new URL(url);
    u.host = host;
    return u.toString();
  } catch {
    return url;
  }
}

async function probeAudioUrl(url, timeoutMs = 1800) {
  try {
    const res = await fetch(url, {
      headers: { Range: 'bytes=0-1', 'User-Agent': UA },
      signal: AbortSignal.timeout(timeoutMs),
    });
    try { await res.body?.cancel(); } catch { /* ignore */ }
    return res.status === 200 || res.status === 206;
  } catch {
    return false;
  }
}

async function healCdnUrls(entries) {
  for (const fam of ['jd', 'ym']) {
    const byHost = new Map();
    for (const e of entries) {
      if (!e.url || e.isLocal || cdnFamily(e.url) !== fam) continue;
      let host = '';
      try { host = new URL(e.url).host; } catch { continue; }
      if (!byHost.has(host)) byHost.set(host, []);
      byHost.get(host).push(e);
    }
    let cachedWinner = null;
    for (const [, group] of byHost) {
      const sample = group[0].url;
      if (await probeAudioUrl(sample)) continue;
      if (!cachedWinner) {
        cachedWinner = await new Promise((resolve) => {
          const hosts = CDN_FAMILIES[fam];
          let left = hosts.length;
          let settled = false;
          for (const h of hosts) {
            probeAudioUrl(replaceHost(sample, h)).then((ok) => {
              if (settled) return;
              if (ok) { settled = true; resolve(h); }
              else if (--left === 0) { settled = true; resolve(null); }
            });
          }
        });
      }
      if (cachedWinner) {
        for (const e of group) e.url = replaceHost(e.url, cachedWinner);
      }
    }
  }
  return entries;
}

// ---------------------------------------------------------------------------
// Background `mpv` Daemon, IPC Socket Client & 4-Minute Signed URL Keepalive
// ---------------------------------------------------------------------------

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
      try {
        msg = JSON.parse(line);
      } catch {
        continue;
      }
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

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function cleanEnvForMpv() {
  const env = { ...process.env };
  for (const k of ['HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy']) {
    delete env[k];
  }
  const bypass = 'music.163.com,.163.com,.126.net,.127.net,localhost,127.0.0.1';
  env.NO_PROXY = env.NO_PROXY ? `${bypass},${env.NO_PROXY}` : bypass;
  env.no_proxy = env.NO_PROXY;
  return env;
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
          '--prefetch-playlist=yes',
          '--loop-playlist=inf',
          `--input-ipc-server=${sockPath}`,
          '--volume=70',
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
      throw new Error('未检测到 mpv 播放器，请先安装 mpv（macOS: brew install mpv / Linux: apt install mpv / Windows: winget install mpv）');
    }
  } finally {
    try { fs.rmSync(lockDir, { recursive: true, force: true }); } catch { /* ignore */ }
  }
  throw new Error('mpv 播放器未能启动，请确认本机已安装 mpv');
}

function hasFreshStartLock(lockDir) {
  try {
    return Date.now() - fs.statSync(lockDir).mtimeMs <= 15000;
  } catch {
    return false;
  }
}

async function quitMpv(stateDir, sockPath, waitMs = 1500) {
  stopUrlKeepalive();
  const lockDir = path.join(stateDir, 'mpv.start.lock');
  let sock = await connectMpv(sockPath, 300);
  if (!sock && hasFreshStartLock(lockDir)) {
    const deadline = Date.now() + 2000;
    while (!sock && hasFreshStartLock(lockDir) && Date.now() < deadline) {
      await sleep(100);
      sock = await connectMpv(sockPath, 300);
    }
  }
  if (!sock) {
    return { ok: true, quit: true, running: false, wasRunning: false };
  }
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
  return { ok: true, quit: true, running: false, wasRunning: true };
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

// ---------------------------------------------------------------------------
// Domain Helpers & Song / Playlist / Login / Playback Actions
// ---------------------------------------------------------------------------

const song = (s, priv = null) => {
  const ars = (s.ar || s.artists || []).filter(Boolean);
  const al = s.al || s.album || {};
  const alia = Array.isArray(s.alia) && s.alia.length ? s.alia : (Array.isArray(s.alias) ? s.alias : []);
  const maxBr = priv?.maxBrLevel || '';
  const level =
    s.hr || maxBr === 'hires' || maxBr === 'jymaster' || maxBr === 'sky'
      ? 'hires'
      : s.sq || maxBr === 'lossless'
        ? 'lossless'
        : s.h || maxBr === 'exhigh'
          ? 'exhigh'
          : 'standard';
  return {
    id: s.id,
    name: s.name || '',
    artist: ars.map((a) => a.name).filter(Boolean).join(' / '),
    artistId: ars[0]?.id || 0,
    album: al.name || '',
    albumId: al.id || 0,
    subtitle: alia.filter(Boolean).join(' / '),
    ms: s.dt || s.duration || 0,
    vip: s.fee === 1 || s.fee === 4,
    level,
    cover: String(al.picUrl || s.picUrl || ''),
    ...(typeof s.liked === 'boolean' ? { liked: s.liked } : {}),
  };
};

async function songsByIds(ids, cookie) {
  if (!ids.length) return [];
  const chunks = [];
  for (let i = 0; i < ids.length; i += 200) chunks.push(ids.slice(i, i + 200));
  const resList = await Promise.all(
    chunks.map((c) => weapiPost('v3/song/detail', { c: JSON.stringify(c.map((id) => ({ id: Number(id) }))) }, cookie))
  );
  const byId = new Map();
  for (const det of resList) {
    const privById = new Map((det.privileges || []).filter(Boolean).map((p) => [Number(p.id), p]));
    for (const s of det.songs || []) {
      if (s && s.id) byId.set(Number(s.id), song(s, privById.get(Number(s.id))));
    }
  }
  return ids.map((id) => byId.get(Number(id))).filter(Boolean);
}

async function getUid(cookie) {
  const key = (cookie || '').trim();
  if (cachedUid && key === cachedUidCookie) return cachedUid;
  const j = await weapiPost('w/nuser/account/get', {}, cookie);
  const uid = j?.profile?.userId;
  if (!uid) throw new Error('需要登录网易云账号（点击右上角「登录」）');
  cachedUid = Number(uid);
  cachedUidCookie = key;
  return cachedUid;
}

async function getLikedPid(cookie) {
  const key = (cookie || '').trim();
  const uid = await getUid(cookie);
  if (cachedLikedPid && key === cachedLikedPidCookie) return cachedLikedPid;
  const j = await weapiPost('user/playlist', { uid, limit: 1000, offset: 0, includeVideo: true }, cookie);
  const p = (j.playlist || []).find((x) => x.specialType === 5) || (j.playlist || [])[0];
  if (!p) throw new Error('找不到「我喜欢的音乐」歌单');
  cachedLikedPid = p.id;
  cachedLikedPidCookie = key;
  return cachedLikedPid;
}

function parseOpts(rest, defLimit) {
  const o = { limit: defLimit, offset: 0, start: 1, unlike: false, quality: '', cookie: '', dir: '' };
  const pos = [];
  for (let i = 0; i < rest.length; i++) {
    const a = rest[i];
    if (a === '--limit') {
      const n = Number(rest[++i]);
      o.limit = Number.isFinite(n) && n > 0 ? Math.floor(n) : defLimit;
    } else if (a === '--offset') {
      const n = Number(rest[++i]);
      o.offset = Number.isFinite(n) && n >= 0 ? Math.floor(n) : 0;
    } else if (a === '--start') {
      const n = Number(rest[++i]);
      o.start = Number.isFinite(n) && n >= 1 ? Math.floor(n) : 1;
    } else if (a === '--unlike') o.unlike = true;
    else if (a === '--quality') o.quality = String(rest[++i] || '');
    else if (a === '--cookie') o.cookie = String(rest[++i] || '');
    else if (a === '--dir') o.dir = String(rest[++i] || '');
    else pos.push(a);
  }
  return { o, pos };
}

function extractTargetId(raw) {
  const s = String(raw || '').trim();
  const m = s.match(/[?&#/]id=(\d+)/);
  return m ? m[1] : s;
}

async function searchFirstId(kw, type, listKey, cookie) {
  let list = [];
  try {
    const j = await weapiPost('cloudsearch/pc', { s: kw, type, limit: 10, offset: 0 }, cookie);
    list = j?.result?.[listKey] || [];
  } catch { /* fallback */ }
  if (!list.length) {
    const j = await plainPost('api/search/get/web', { s: kw, type, limit: 10, offset: 0, total: true }, cookie);
    list = j?.result?.[listKey] || [];
  }
  if (!list.length) throw new Error(`未找到「${kw}」`);
  return list[0].id;
}

async function fetchStreamUrls(ids, level, stateDir, cookie, ignoreLocal = false) {
  const dlMap = ignoreLocal ? {} : loadDownloadsMap(stateDir);
  const byId = new Map();
  const remoteIds = [];
  for (const rawId of ids) {
    const key = String(rawId);
    const local = dlMap[key];
    if (!ignoreLocal && local && typeof local.file === 'string' && fs.existsSync(local.file)) {
      byId.set(Number(rawId), {
        id: Number(rawId),
        url: local.file,
        level: local.level || 'lossless',
        br: local.br || 0,
        isLocal: true,
        trial: false,
      });
    } else {
      remoteIds.push(Number(rawId));
    }
  }
  const encodeType = ['standard', 'higher'].includes(level) ? 'aac' : 'flac';
  for (let i = 0; i < remoteIds.length; i += 200) {
    const chunk = remoteIds.slice(i, i + 200);
    const j = await weapiPost(
      'song/enhance/player/url/v1',
      { ids: JSON.stringify(chunk), level, encodeType },
      cookie
    );
    for (const item of j.data || []) {
      if (item && item.url) {
        const trial = Boolean(item.freeTrialInfo && typeof item.freeTrialInfo === 'object');
        byId.set(Number(item.id), {
          id: Number(item.id),
          url: item.url,
          level: item.level || level,
          br: item.br || 0,
          isLocal: false,
          trial,
        });
      }
    }
  }
  const ordered = ids.map((id) => byId.get(Number(id))).filter(Boolean);
  await healCdnUrls(ordered);
  return new Map(ordered.map((e) => [Number(e.id), e]));
}

function buildM3uLines(entries) {
  const lines = ['#EXTM3U'];
  for (const e of entries) {
    const sec = Math.max(0, Math.round((e.song.ms || 0) / 1000));
    const title = `${e.song.artist || '未知歌手'} - ${e.song.name || '未知歌曲'} [#${e.song.id}]`.replace(/[\r\n]+/g, ' ');
    lines.push(`#EXTINF:${sec},${title}`);
    lines.push(e.url);
  }
  return lines.join('\n') + '\n';
}

function stopUrlKeepalive() {
  if (keepaliveTimer) {
    clearInterval(keepaliveTimer);
    keepaliveTimer = null;
  }
}

function armUrlKeepalive(stateDir, sockPath) {
  stopUrlKeepalive();
  urlsFetchedAt = Date.now();
  keepaliveTimer = setInterval(async () => {
    if (keepaliveInFlight) return;
    if (Date.now() - urlsFetchedAt < 240_000) return; // Refresh every 4 minutes
    keepaliveInFlight = true;
    try {
      const startGen = queueGen;
      const qFile = path.join(stateDir, 'queue.json');
      const m3uFile = path.join(stateDir, 'queue.m3u8');
      const qData = readJsonSafe(qFile, null);
      if (!qData || !Array.isArray(qData.songs) || qData.songs.length < 2) {
        stopUrlKeepalive();
        return;
      }
      const cfgCookie = readConfig(stateDir).cookie || '';
      const quality = resolveQuality(stateDir);
      const preStatus = await withMpv(stateDir, sockPath, true, async (c) => {
        const [idle, pos] = await Promise.all([
          c.send(['get_property', 'idle-active']),
          c.send(['get_property', 'playlist-pos']),
        ]);
        return { idle, pos };
      });
      if (!preStatus || preStatus.idle === true || typeof preStatus.pos !== 'number' || preStatus.pos < 0) {
        return;
      }
      const ids = qData.songs.map((s) => Number(s.id));
      const urlMap = await fetchStreamUrls(ids, quality, stateDir, cfgCookie);
      if (!urlMap.size || queueGen !== startGen) return;

      const entries = qData.songs
        .map((s) => {
          const u = urlMap.get(Number(s.id));
          return u ? { song: s, url: u.url } : null;
        })
        .filter(Boolean);
      if (!entries.length) return;
      const byId = new Map(entries.map((e) => [String(e.song.id), e]));

      await serializePlayback(async () => {
        if (queueGen !== startGen) return;
        const refreshEntry = (plItem) => {
          const m = String(plItem.title || '').match(/\[#(\d+)\]/);
          const hit = m && byId.get(m[1]);
          const title = plItem.title || (hit ? `${hit.song.artist} - ${hit.song.name} [#${hit.song.id}]` : '');
          return { title, url: hit ? hit.url : plItem.filename };
        };
        const tmpM3u = `${m3uFile}.reload.${process.pid}.${++tmpFileSeq}`;
        try {
          await withMpv(stateDir, sockPath, true, async (c) => {
            const [idle, pos, playlist, shuf] = await Promise.all([
              c.send(['get_property', 'idle-active']),
              c.send(['get_property', 'playlist-pos']),
              c.send(['get_property', 'playlist']),
              c.send(['get_property', 'shuffle']),
            ]);
            if (idle === true || !Array.isArray(playlist) || typeof pos !== 'number' || pos < 0 || pos >= playlist.length) {
              return;
            }
            fs.writeFileSync(m3uFile, buildM3uLines(entries), 'utf8');
            const before = playlist.slice(0, pos).map(refreshEntry);
            const after = playlist.slice(pos + 1).map(refreshEntry);
            if (before.length + after.length > 0) {
              fs.writeFileSync(
                tmpM3u,
                '#EXTM3U\n' + [...before, ...after].map((e) => `#EXTINF:-1,${e.title}\n${e.url}\n`).join(''),
                'utf8'
              );
              const wasShuf = shuf === true;
              if (wasShuf) await c.send(['set_property', 'shuffle', false]);
              try {
                await c.send(['playlist-clear']);
                await c.send(['loadlist', tmpM3u, 'append']);
                for (let i = 0; i < before.length; i++) {
                  await c.send(['playlist-move', 1 + i, i]);
                }
              } finally {
                if (wasShuf) await c.send(['set_property', 'shuffle', true]);
              }
            }
            urlsFetchedAt = Date.now();
          });
        } finally {
          try { fs.rmSync(tmpM3u, { force: true }); } catch { /* ignore */ }
        }
      });
    } catch {
      // Retry silently on next 90s tick
    } finally {
      keepaliveInFlight = false;
    }
  }, 90_000);
  if (typeof keepaliveTimer.unref === 'function') keepaliveTimer.unref();
}

async function playSongIds(idList, start1Based, stateDir, sockPath, cookie) {
  const ids = idList.map(Number).filter((n) => Number.isSafeInteger(n) && n > 0);
  if (!ids.length) throw new Error('没有可播放的歌曲 ID');
  const myPlayGen = ++latestPlayGen;
  const reqIdx = Math.max(0, Math.min(ids.length - 1, (start1Based || 1) - 1));
  const targetId = ids[reqIdx];
  const quality = resolveQuality(stateDir);
  const [metaSongs, urlMap] = await Promise.all([
    songsByIds(ids, cookie),
    fetchStreamUrls(ids, quality, stateDir, cookie),
  ]);
  if (myPlayGen !== latestPlayGen) {
    return { ok: true, superseded: true };
  }
  const metaById = new Map(metaSongs.map((s) => [Number(s.id), s]));
  const playable = [];
  for (const id of ids) {
    const u = urlMap.get(id);
    if (!u || !u.url) continue;
    const s = metaById.get(id) || { id, name: `曲目 #${id}`, artist: '', album: '', ms: 240000, vip: false, cover: '' };
    playable.push({ song: { ...s, level: u.level || quality }, url: u.url });
  }
  if (!playable.length) {
    const hasLogin = Boolean(cookieValue(cookie, 'MUSIC_U'));
    throw new Error(
      hasLogin
        ? '所选曲目暂无版权或需要更高会员权限'
        : '该曲目为 VIP 专享或需登录播放，请点击右上角「登录」网易云账号'
    );
  }
  let playIdx = playable.findIndex((e) => Number(e.song.id) === targetId);
  if (playIdx < 0) playIdx = Math.min(reqIdx, playable.length - 1);

  return serializePlayback(async () => {
    if (myPlayGen !== latestPlayGen) {
      return { ok: true, superseded: true };
    }
    queueGen++;
    ensureStateDir(stateDir);
    const qFile = path.join(stateDir, 'queue.json');
    const m3uFile = path.join(stateDir, 'queue.m3u8');
    writeJsonAtomic(
      qFile,
      {
        start: playIdx + 1,
        skipped: ids.length - playable.length,
        songs: playable.map((e) => e.song),
      },
      0o644
    );
    fs.writeFileSync(m3uFile, buildM3uLines(playable), 'utf8');

    await withMpv(stateDir, sockPath, false, async (c) => {
      const wasShuf = (await c.send(['get_property', 'shuffle'])) === true;
      await c.send(['set_property', 'pause', true]);
      if (wasShuf) await c.send(['set_property', 'shuffle', false]);
      const r = await c.send(['loadlist', m3uFile, 'replace']);
      if (r && r.__error) {
        if (wasShuf) await c.send(['set_property', 'shuffle', true]);
        throw new Error(`mpv 拒绝加载播放列表：${r.__error}`);
      }
      if (playIdx > 0) await c.send(['set_property', 'playlist-pos', playIdx]);
      if (wasShuf) {
        await c.send(['playlist-shuffle']);
        const pl = await c.send(['get_property', 'playlist']);
        const targetTag = `[#${playable[playIdx].song.id}]`;
        if (Array.isArray(pl)) {
          const idxAfter = pl.findIndex((it) => String(it?.title || '').includes(targetTag));
          if (idxAfter >= 0) await c.send(['set_property', 'playlist-pos', idxAfter]);
        }
        await c.send(['set_property', 'shuffle', true]);
      }
      await c.send(['set_property', 'pause', false]);
      await c.send(['set_property', 'prefetch-playlist', true]);
    });
    armUrlKeepalive(stateDir, sockPath);
    return {
      ok: true,
      count: playable.length,
      skipped: ids.length - playable.length,
      start: playIdx + 1,
      song: playable[playIdx].song,
    };
  });
}

async function playPodcastEpisode(progId, stateDir, sockPath, cookie) {
  const myPlayGen = ++latestPlayGen;
  const j = await weapiPost('dj/program/detail', { id: Number(progId) }, cookie);
  const p = j?.program || {};
  const ms = p.mainSong || {};
  if (!ms.id) throw new Error(`找不到播客节目：${progId}`);
  const s = {
    ...song(ms),
    programId: Number(progId),
    name: p.name || ms.name || '播客节目',
    cover: String(p.coverUrl || ms.album?.picUrl || ''),
  };
  const quality = resolveQuality(stateDir);
  const urlMap = await fetchStreamUrls([Number(ms.id)], quality, stateDir, cookie);
  if (myPlayGen !== latestPlayGen) return { ok: true, superseded: true };
  const u = urlMap.get(Number(ms.id));
  if (!u || !u.url) throw new Error('该播客节目暂无可播放音频地址');

  return serializePlayback(async () => {
    if (myPlayGen !== latestPlayGen) return { ok: true, superseded: true };
    queueGen++;
    ensureStateDir(stateDir);
    const qFile = path.join(stateDir, 'queue.json');
    const m3uFile = path.join(stateDir, 'queue.m3u8');
    const entries = [{ song: s, url: u.url }];
    writeJsonAtomic(qFile, { start: 1, skipped: 0, songs: [s] }, 0o644);
    fs.writeFileSync(m3uFile, buildM3uLines(entries), 'utf8');

    await withMpv(stateDir, sockPath, false, async (c) => {
      await c.send(['set_property', 'pause', true]);
      const r = await c.send(['loadlist', m3uFile, 'replace']);
      if (r && r.__error) throw new Error(`mpv 拒绝加载播客：${r.__error}`);
      await c.send(['set_property', 'pause', false]);
    });
    armUrlKeepalive(stateDir, sockPath);
    return { ok: true, count: 1, song: s };
  });
}

async function appendSongToQueue(idOrKw, stateDir, sockPath, cookie, insertIdx = -1) {
  let sid = /^\d+$/.test(String(idOrKw)) ? Number(idOrKw) : await searchFirstId(String(idOrKw), 1, 'songs', cookie);
  const quality = resolveQuality(stateDir);
  const [metaList, urlMap] = await Promise.all([
    songsByIds([sid], cookie),
    fetchStreamUrls([sid], quality, stateDir, cookie),
  ]);
  const u = urlMap.get(sid);
  if (!u || !u.url) throw new Error('该歌曲暂无可播放地址（可能需要登录 VIP）');
  const s = { ...(metaList[0] || { id: sid, name: `曲目 #${sid}`, artist: '', album: '', ms: 240000 }), level: u.level || quality };

  return serializePlayback(async () => {
    queueGen++;
    ensureStateDir(stateDir);
    const qFile = path.join(stateDir, 'queue.json');
    const m3uFile = path.join(stateDir, 'queue.m3u8');
    const curQ = readJsonSafe(qFile, { start: 1, skipped: 0, songs: [] });
    const prevSongs = Array.isArray(curQ.songs) ? [...curQ.songs] : [];
    const line = buildM3uLines([{ song: s, url: u.url }]).replace(/^#EXTM3U\n/, '');

    let finalIdx = prevSongs.length;
    await withMpv(stateDir, sockPath, false, async (c) => {
      const cntBefore = await c.send(['get_property', 'playlist-count']);
      const tmpSingle = `${m3uFile}.add.${process.pid}.${Date.now()}.${++tmpFileSeq}.m3u8`;
      fs.writeFileSync(tmpSingle, '#EXTM3U\n' + line, 'utf8');
      try {
        const r = await c.send(['loadlist', tmpSingle, 'append']);
        if (r && r.__error) throw new Error(`mpv 加入队列失败：${r.__error}`);
      } finally {
        try { fs.rmSync(tmpSingle, { force: true }); } catch { /* ignore */ }
      }
      const cntAfter = await c.send(['get_property', 'playlist-count']);
      const appendedAt = Number.isInteger(cntAfter) && cntAfter > 0 ? cntAfter - 1 : -1;
      if (insertIdx >= 0 && appendedAt > 0) {
        const clamped = Math.min(insertIdx, appendedAt);
        if (clamped < appendedAt) {
          await c.send(['playlist-move', appendedAt, clamped]);
        }
        finalIdx = clamped;
      } else if (Number.isInteger(cntBefore) && cntBefore === 0 && prevSongs.length > 0) {
        // Cold-started mpv only has this single appended track; keep queue.json aligned.
        prevSongs.length = 0;
        finalIdx = 0;
      }
    });

    const insPos = insertIdx >= 0 ? Math.min(insertIdx, prevSongs.length) : prevSongs.length;
    prevSongs.splice(insPos, 0, s);
    writeJsonAtomic(qFile, { ...curQ, songs: prevSongs }, 0o644);
    fs.appendFileSync(m3uFile, (fs.existsSync(m3uFile) ? '' : '#EXTM3U\n') + line, 'utf8');
    if (prevSongs.length >= 2) armUrlKeepalive(stateDir, sockPath);
    return { ok: true, song: s, count: prevSongs.length, index: finalIdx };
  });
}

async function appendSongsToQueueBatch(idList, stateDir, sockPath, cookie) {
  const ids = idList.map(Number).filter((n) => Number.isSafeInteger(n) && n > 0);
  if (!ids.length) return { ok: true, added: 0, skipped: 0, count: 0 };
  const quality = resolveQuality(stateDir);
  const [metaSongs, urlMap] = await Promise.all([
    songsByIds(ids, cookie),
    fetchStreamUrls(ids, quality, stateDir, cookie),
  ]);
  const metaById = new Map(metaSongs.map((s) => [Number(s.id), s]));
  const playable = [];
  for (const id of ids) {
    const u = urlMap.get(id);
    if (!u || !u.url) continue;
    const s = metaById.get(id) || { id, name: `曲目 #${id}`, artist: '', album: '', ms: 240000, vip: false, cover: '' };
    playable.push({ song: { ...s, level: u.level || quality }, url: u.url });
  }
  if (!playable.length) throw new Error('所选曲目暂无可播放地址（可能需要登录 VIP）');

  return serializePlayback(async () => {
    queueGen++;
    ensureStateDir(stateDir);
    const qFile = path.join(stateDir, 'queue.json');
    const m3uFile = path.join(stateDir, 'queue.m3u8');
    const curQ = readJsonSafe(qFile, { start: 1, skipped: 0, songs: [] });
    const prevSongs = Array.isArray(curQ.songs) ? [...curQ.songs] : [];
    const lines = buildM3uLines(playable).replace(/^#EXTM3U\n/, '');

    await withMpv(stateDir, sockPath, false, async (c) => {
      const cntBefore = await c.send(['get_property', 'playlist-count']);
      const tmpBatch = `${m3uFile}.batch.${process.pid}.${Date.now()}.${++tmpFileSeq}.m3u8`;
      fs.writeFileSync(tmpBatch, '#EXTM3U\n' + lines, 'utf8');
      try {
        const r = await c.send(['loadlist', tmpBatch, 'append']);
        if (r && r.__error) throw new Error(`mpv 批量加入队列失败：${r.__error}`);
      } finally {
        try { fs.rmSync(tmpBatch, { force: true }); } catch { /* ignore */ }
      }
      if (Number.isInteger(cntBefore) && cntBefore === 0 && prevSongs.length > 0) {
        prevSongs.length = 0;
      }
    });

    const nextSongs = [...prevSongs, ...playable.map((e) => e.song)];
    writeJsonAtomic(qFile, { ...curQ, songs: nextSongs }, 0o644);
    fs.appendFileSync(m3uFile, (fs.existsSync(m3uFile) ? '' : '#EXTM3U\n') + lines, 'utf8');
    if (nextSongs.length >= 2) armUrlKeepalive(stateDir, sockPath);
    return { ok: true, added: playable.length, skipped: ids.length - playable.length, count: nextSongs.length };
  });
}

function sanitizeFilenameBase(raw, fallback) {
  let s = String(raw || '')
    .replace(/[\x00-\x1f\x7f/\\:*?"<>|\r\n\t]+/g, ',')
    .replace(/^\.+/, '')
    .replace(/[. ]+$/, '')
    .trim();
  if (!s || /^(con|prn|aux|nul|com[1-9]|lpt[1-9])$/i.test(s)) {
    s = fallback;
  }
  // Cap UTF-8 byte length <= 180 so `<base>-<id>.flac.part.<pid>.<seq>` never hits ENAMETOOLONG (255).
  let out = '';
  let bytes = 0;
  for (const ch of s) {
    const b = Buffer.byteLength(ch, 'utf8');
    if (bytes + b > 180) break;
    out += ch;
    bytes += b;
  }
  return out.replace(/[. ]+$/, '').trim() || fallback;
}

async function downloadLosslessSong(idOrKw, stateDir, explicitDownloadDir, cookie) {
  const sid = /^\d+$/.test(String(idOrKw)) ? Number(idOrKw) : await searchFirstId(String(idOrKw), 1, 'songs', cookie);
  const metaList = await songsByIds([sid], cookie);
  if (!metaList.length) throw new Error(`未找到歌曲：${idOrKw}`);
  const s = metaList[0];

  let picked = null;
  let sawTrial = false;
  for (const lv of ['hires', 'lossless', 'exhigh', 'higher', 'standard']) {
    const map = await fetchStreamUrls([sid], lv, stateDir, cookie, true);
    const hit = map.get(sid);
    if (hit && hit.url && !hit.isLocal) {
      if (hit.trial) {
        sawTrial = true;
        continue;
      }
      picked = hit;
      break;
    }
  }
  if (!picked || !picked.url) {
    throw new Error(
      sawTrial
        ? `《${s.name}》当前仅返回 30 秒 VIP 试听片段，已跳过下载（需登录 VIP 账号下载完整版）`
        : `《${s.name}》暂无可下载音源（可能需登录 VIP 账号）`
    );
  }

  const outDir = resolveDownloadDir(stateDir, explicitDownloadDir);
  fs.mkdirSync(outDir, { recursive: true });
  const safeBase = sanitizeFilenameBase(`${s.artist || '未知歌手'} - ${s.name || sid}`, `song-${sid}`);

  const res = await fetch(picked.url, {
    headers: { 'User-Agent': UA, Referer: 'https://music.163.com/' },
    signal: AbortSignal.timeout(170_000),
  });
  if (!res.ok) throw new Error(`下载失败（HTTP ${res.status}）`);
  const ctype = (res.headers.get('content-type') || '').toLowerCase();
  if (ctype.includes('text/html') || ctype.includes('application/json') || ctype.includes('text/plain')) {
    throw new Error(`下载返回非音频内容（${ctype.split(';')[0]}）`);
  }
  const buf = Buffer.from(await res.arrayBuffer());
  if (buf.length < 128) throw new Error('下载的音频文件为空');

  let ext = '';
  if (buf.subarray(0, 4).toString('ascii') === 'fLaC') ext = 'flac';
  else if (buf.length >= 12 && buf.subarray(4, 8).toString('ascii') === 'ftyp') ext = 'm4a';
  else if (buf.subarray(0, 4).toString('ascii') === 'OggS') ext = 'ogg';
  else if (buf.subarray(0, 3).toString('ascii') === 'ID3' || (buf[0] === 0xff && (buf[1] & 0xe0) === 0xe0)) ext = 'mp3';
  else throw new Error('下载内容不是有效的音频格式');

  const dlMap = loadDownloadsMap(stateDir);
  let finalPath = path.join(outDir, `${safeBase}.${ext}`);
  // Prevent overwriting a different song ID that happens to share Artist - Name
  const conflictingEntry = Object.entries(dlMap).find(
    ([otherId, rec]) => otherId !== String(sid) && rec && rec.file === finalPath
  );
  if (conflictingEntry) {
    finalPath = path.join(outDir, `${safeBase}-${sid}.${ext}`);
  }
  const tmpPath = `${finalPath}.part.${process.pid}.${++tmpFileSeq}`;
  try {
    fs.writeFileSync(tmpPath, buf);
    fs.renameSync(tmpPath, finalPath);
  } catch (err) {
    try { fs.rmSync(tmpPath, { force: true }); } catch { /* ignore */ }
    throw err;
  }

  const record = {
    id: sid,
    name: s.name,
    artist: s.artist,
    file: finalPath,
    level: picked.level || (ext === 'flac' ? 'lossless' : 'exhigh'),
    br: picked.br || 0,
    bytes: buf.length,
    at: new Date().toISOString(),
  };
  dlMap[String(sid)] = record;
  saveDownloadsMap(stateDir, dlMap);
  return record;
}

// ---------------------------------------------------------------------------
// Command Dispatcher
// ---------------------------------------------------------------------------

async function dispatch(args, reqCookie, stateDir, downloadDir, sockPath) {
  const cmd = args[0];
  const rest = args.slice(1);
  const cfgCookie = reqCookie || readConfig(stateDir).cookie || '';

  if (cmd === 'raw') {
    const ep = String(rest[0] || '');
    const payload = JSON.parse(rest[1] || '{}');
    return ep.startsWith('api/') ? plainPost(ep, payload, cfgCookie) : weapiPost(ep, payload, cfgCookie);
  }
  if (cmd === 'liked-ids') {
    const j = await weapiPost('song/like/get', { trackIds: '[]' }, cfgCookie);
    if (j.code !== 200) throw new Error(`code=${j.code}`);
    const ids = (Array.isArray(j.ids) ? j.ids : []).map(Number);
    return { count: ids.length, total: ids.length, ids };
  }
  if (cmd === 'like') {
    const { o, pos } = parseOpts(rest, 1);
    const id = Number(pos[0]);
    const like = !o.unlike;
    const j = await weapiPost('radio/like', { alg: 'itembased', trackId: id, like, time: 3 }, cfgCookie);
    if (j.code === 200) return { id, liked: like, code: 200 };
    const pid = await getLikedPid(cfgCookie);
    const j2 = await weapiPost(
      'playlist/manipulate/tracks',
      { op: like ? 'add' : 'del', pid, trackIds: JSON.stringify([id]), imme: 'true' },
      cfgCookie
    );
    if (j2.code === 200 || (like && j2.code === 502)) {
      return { id, liked: like, code: 200 };
    }
    throw new Error(j2.message || j.message || '红心操作失败，请确认已登录');
  }
  if (cmd === 'dislike') {
    const id = Number(rest[0]);
    const j = await weapiPost('radio/trash/add', { songId: id, time: 25, alg: 'RT' }, cfgCookie);
    if (j.code !== 200) throw new Error(j.message || `code=${j.code}`);
    return { id, disliked: true };
  }
  if (cmd === 'daily') {
    const { o } = parseOpts(rest, 40);
    const j = await weapiPost('v2/discovery/recommend/songs', {}, cfgCookie);
    const list = (j.data && j.data.dailySongs) || j.recommend || [];
    if (!list.length && j.code !== 200) throw new Error('登录已过期或未登录');
    const songs = list.slice(o.offset, o.offset + o.limit).map(song);
    return { count: songs.length, total: list.length, songs };
  }
  if (cmd === 'recent') {
    const { o } = parseOpts(rest, 30);
    const uid = await getUid(cfgCookie);
    const j = await weapiPost('v1/play/record', { uid, type: 1 }, cfgCookie);
    if (j.code && j.code !== 200) {
      throw new Error(j.msg || j.message || `获取最近播放失败 (code=${j.code})`);
    }
    const list = j.weekData || j.allData || [];
    const items = list.slice(o.offset, o.offset + o.limit).filter((x) => x.song).map((x) => ({ ...song(x.song), plays: x.playCount }));
    return { count: items.length, total: list.length, songs: items };
  }
  if (cmd === 'fm') {
    const { o } = parseOpts(rest, 12);
    const want = Math.min(o.limit, 30);
    const seen = new Set();
    const out = [];
    let lastCode = 200;
    for (let i = 0; i < 6 && out.length < want; i++) {
      const j = await weapiPost('radio/get', {}, cfgCookie);
      lastCode = Number(j.code || 200);
      if (lastCode !== 200 && !out.length) {
        throw new Error(j.msg || j.message || (lastCode === 301 ? '需要登录网易云账号' : `私人漫游请求失败 (code=${lastCode})`));
      }
      const batch = j.data || [];
      if (!batch.length) break;
      for (const s of batch) {
        if (!seen.has(s.id)) {
          seen.add(s.id);
          out.push(song(s));
        }
      }
    }
    return { count: out.slice(0, want).length, songs: out.slice(0, want) };
  }
  if (cmd === 'liked') {
    const { o } = parseOpts(rest, 1000);
    const pid = await getLikedPid(cfgCookie);
    const j = await weapiPost('v6/playlist/detail', { id: pid, n: 0, s: 8 }, cfgCookie);
    const tids = ((j.playlist || {}).trackIds || []).slice().sort((a, b) => (b.at || 0) - (a.at || 0));
    const ids = tids.slice(o.offset, o.offset + o.limit).map((x) => x.id);
    const songs = (await songsByIds(ids, cfgCookie)).map((s) => ({ ...s, liked: true }));
    return { count: songs.length, total: tids.length, songs };
  }
  if (cmd === 'playlist') {
    const { o, pos } = parseOpts(rest, 500);
    const rawTarget = extractTargetId(pos[0]);
    const id = /^\d+$/.test(rawTarget) ? +rawTarget : await searchFirstId(rawTarget, 1000, 'playlists', cfgCookie);
    const j = await weapiPost('v6/playlist/detail', { id, n: o.limit, s: 8 }, cfgCookie);
    if (!j.playlist) throw new Error(`没有这个歌单：id=${id}`);
    const tracks = j.playlist.tracks || [];
    const privById = new Map((j.privileges || []).filter(Boolean).map((p) => [Number(p.id), p]));
    let songs = tracks.slice(o.offset, o.offset + o.limit).map((s) => song(s, privById.get(Number(s.id))));
    if (Array.isArray(j.playlist.trackIds)) {
      const ids = j.playlist.trackIds.slice(o.offset, o.offset + o.limit).map((t) => t.id);
      const byId = new Map(tracks.map((s) => [s.id, song(s, privById.get(Number(s.id)))]));
      const missing = ids.filter((tid) => !byId.has(tid));
      for (const s of await songsByIds(missing, cfgCookie)) byId.set(s.id, s);
      songs = ids.map((tid) => byId.get(tid)).filter(Boolean);
    }
    return {
      id: j.playlist.id,
      name: j.playlist.name,
      description: j.playlist.description || '',
      count: songs.length,
      total: j.playlist.trackCount ?? tracks.length,
      songs,
    };
  }
  if (cmd === 'album') {
    const { o, pos } = parseOpts(rest, 200);
    const rawTarget = extractTargetId(pos[0]);
    const id = /^\d+$/.test(rawTarget) ? +rawTarget : await searchFirstId(rawTarget, 10, 'albums', cfgCookie);
    const j = await weapiPost(`v1/album/${id}`, {}, cfgCookie);
    if (j.code && j.code !== 200) throw new Error(j.message || `获取专辑失败 (code=${j.code})`);
    const songs = (j.songs || []).slice(o.offset, o.offset + o.limit).map((s) => song(s, s.privilege));
    return { id, album: j.album, name: j.album?.name || rawTarget, count: songs.length, total: j.album?.size ?? songs.length, songs };
  }
  if (cmd === 'artist') {
    const { o, pos } = parseOpts(rest, 50);
    const rawTarget = extractTargetId(pos[0]);
    const id = /^\d+$/.test(rawTarget) ? +rawTarget : await searchFirstId(rawTarget, 100, 'artists', cfgCookie);
    let j = await weapiPost(`v1/artist/${id}`, {}, cfgCookie);
    let list = j.hotSongs || [];
    const name = (j.artist && j.artist.name) || rawTarget;
    if (!list.length) {
      j = await weapiPost('artist/top/song', { id }, cfgCookie);
      list = j.songs || [];
    }
    const songs = list.slice(o.offset, o.offset + o.limit).map((s) => song(s, s.privilege));
    return { id, name, count: songs.length, total: list.length, songs };
  }
  if (cmd === 'podcast') {
    const { o, pos } = parseOpts(rest, 30);
    const rawTarget = extractTargetId(pos[0]);
    const id = /^\d+$/.test(rawTarget) ? +rawTarget : await searchFirstId(rawTarget, 1009, 'djRadios', cfgCookie);
    const j = await weapiPost('dj/program/byradio', { radioId: id, limit: o.limit, offset: o.offset, asc: false }, cfgCookie);
    const progs = j.programs || [];
    const songs = progs
      .filter((p) => p.mainSong && p.mainSong.id)
      .map((p) => ({
        ...song(p.mainSong),
        name: p.name || p.mainSong.name || '播客节目',
        cover: String(p.coverUrl || p.mainSong?.album?.picUrl || ''),
        programId: p.id,
        program: p.name || '',
      }));
    return { id, name: progs[0]?.radio?.name || String(id), count: songs.length, total: j.count ?? progs.length, songs };
  }
  if (cmd === 'play-ids' && rest[0]) {
    const ids = String(rest[0]).split(',').map(Number).filter((n) => Number.isSafeInteger(n) && n > 0);
    const songs = await songsByIds(ids, cfgCookie);
    return { count: songs.length, total: ids.length, start: 1, songs };
  }
  if (cmd === 'myplaylists') {
    const { o } = parseOpts(rest, 100);
    const uid = await getUid(cfgCookie);
    const j = await weapiPost('user/playlist', { uid, limit: o.offset + o.limit, includeVideo: true }, cfgCookie);
    const list = j.playlist || [];
    const page = list.slice(o.offset, o.offset + o.limit);
    return {
      count: page.length,
      total: j.total ?? j.count ?? list.length,
      playlists: page.map((p) => ({
        id: p.id,
        name: p.name,
        description: p.description || '',
        count: p.trackCount,
        cover: p.coverImgUrl || '',
        specialType: p.specialType || 0,
        special: p.specialType || 0,
        userId: p.userId || 0,
        sub: p.subscribed === true || (Boolean(uid) && Boolean(p.userId) && Number(p.userId) !== Number(uid)),
      })),
    };
  }

  // ---- Authentication: SMS, Built-in QR PNG, Cookie Paste & Setup ----
  const normalizePhone = (raw) =>
    String(raw || '')
      .trim()
      .replace(/^(?:\+?86|0086)[\s-]*/, '')
      .replace(/[\s-]+/g, '');

  if (cmd === 'sms-send') {
    clearAuthFromSessionJar();
    const phone = normalizePhone(rest[0]);
    let j = await eapiPost(
      'middle/captcha/sent/v1',
      { cellphone: phone, ctcode: '86', secrete: 'music_middleuser_pclogin', scene: '0' },
      ''
    );
    if (Number(j.code) !== 200 && Number(j.code) !== 400 && Number(j.code) !== 405) {
      const j2 = await weapiPost(
        'sms/captcha/sent',
        { cellphone: phone, ctcode: '86', secrete: 'music_middleuser_pclogin' },
        ''
      );
      if (Number(j2.code) === 200) j = j2;
    }
    if (Number(j.code) !== 200) {
      throw new Error(j.message || j.msg || `发送验证码失败 (code=${j.code})`);
    }
    return { sent: true };
  }
  if (cmd === 'sms-login') {
    clearAuthFromSessionJar();
    const phone = normalizePhone(rest[0]);
    const captcha = String(rest[1] || '').trim();
    const payload = {
      type: '1',
      https: 'true',
      phone,
      countrycode: '86',
      captcha,
      remember: 'true',
      rememberLogin: 'true',
      secureCaptcha: '',
    };
    let j = await eapiPost('w/login/cellphone', payload, '');
    let gotMusicU = Boolean(Number(j.code) === 200 && j.__gotMusicU);
    if (!gotMusicU && !CREDENTIAL_ERROR_CODES.has(Number(j.code)) && !RISK_CODES.has(Number(j.code))) {
      j = await weapiPost('w/login/cellphone', payload, '');
      gotMusicU = Boolean(Number(j.code) === 200 && j.__gotMusicU);
    }
    if (!gotMusicU && RISK_CODES.has(Number(j.code))) {
      await eapiPost('login/cellphone/twice/used/confirm', {}, '');
      j = await eapiPost('w/login/cellphone', payload, '');
      gotMusicU = Boolean(Number(j.code) === 200 && j.__gotMusicU);
    }
    if (!gotMusicU) {
      const msg = j.message || j.msg || `code=${j.code}`;
      const riskHint = RISK_CODES.has(Number(j.code))
        ? '（触发网易云异地/账号风控，可切换到「Cookie 直连」粘贴 MUSIC_U 登录）'
        : '';
      throw new Error(`${msg}${riskHint}`);
    }
    updateConfig(stateDir, { cookie: sessionJar, phone });
    cachedUid = null;
    cachedUidCookie = '';
    cachedLikedPid = null;
    cachedLikedPidCookie = '';
    return { state: 'ok', cookie: sessionJar };
  }
  if (cmd === 'qr-start') {
    clearAuthFromSessionJar();
    const pngOut = String(rest[0] || '').trim();
    let j = await eapiPost('login/qrcode/unikey', { type: 3 }, '');
    if (!j.unikey && Number(j.code) === 404) {
      j = await weapiPost('login/qrcode/unikey', { type: 1, header: {} }, '');
    }
    if (!j.unikey) throw new Error('未能获取登录二维码 key');
    const url = `https://music.163.com/login?codekey=${j.unikey}`;
    if (pngOut) {
      await fsp.mkdir(path.dirname(pngOut), { recursive: true });
      await fsp.writeFile(pngOut, renderQrPngBuffer(url, 8, 2));
    }
    return { key: j.unikey, url, png: pngOut || null };
  }
  if (cmd === 'qr-check') {
    const key = String(rest[0] || '').trim();
    let j = await eapiPost('login/qrcode/client/login', { key, type: 3 }, '');
    if (Number(j.code) === 404) {
      j = await weapiPost('login/qrcode/client/login', { key, type: 1 }, '');
    }
    const code = Number(j.code);
    if (code === 800) return { state: 'expired', code, message: j.message || '二维码已过期' };
    if (code === 801) return { state: 'waiting', code, message: j.message || '等待扫码' };
    if (code === 802) {
      return {
        state: 'scanned',
        code,
        nickname: j.nickname || '',
        message: j.message || '已扫码，请在手机上确认登录',
      };
    }
    if (code === 803) {
      const musicU = j.__gotMusicU ? cookieValue(sessionJar, 'MUSIC_U') : '';
      if (!musicU) return { state: 'error', code, message: '扫码完成但未收到登录凭证' };
      updateConfig(stateDir, { cookie: sessionJar });
      cachedUid = null;
      cachedUidCookie = '';
      cachedLikedPid = null;
      cachedLikedPidCookie = '';
      return { state: 'ok', code, cookie: sessionJar };
    }
    if (RISK_CODES.has(code)) {
      return {
        state: 'risk',
        code,
        message: j.message || '网易云风控拦截扫码登录，请改用「短信验证码」或「Cookie 直连」',
      };
    }
    return { state: 'error', code, message: j.message || `扫码异常 (code=${code})` };
  }
  if (cmd === 'cookie-login') {
    const rawInput = String(rest[0] || '').replace(/[\r\n]+/g, ' ').trim();
    if (!rawInput) throw new Error('请粘贴包含 MUSIC_U 的 Cookie 内容');
    let normalized = rawInput.replace(/^Cookie:\s*/i, '').trim();
    if (!normalized.includes('=')) {
      normalized = `MUSIC_U=${normalized}`;
    }
    if (!cookieValue(normalized, 'MUSIC_U')) {
      throw new Error('未在输入中识别到 MUSIC_U 字段（格式如 MUSIC_U=xxx）');
    }
    const merged = mergeCookieStrings(normalized);
    const check = await weapiPost('w/nuser/account/get', {}, merged, { skipSessionJar: true });
    const prof = check?.profile;
    if (!prof || !prof.userId) {
      throw new Error('该 Cookie 无效或已过期，请从已登录的浏览器 music.163.com 重新复制');
    }
    clearAuthFromSessionJar();
    sessionJar = mergeCookieStrings(sessionJar, merged);
    updateConfig(stateDir, { cookie: merged });
    cachedUid = Number(prof.userId);
    cachedUidCookie = merged;
    cachedLikedPid = null;
    cachedLikedPidCookie = '';
    return {
      state: 'ok',
      uid: prof.userId,
      nickname: prof.nickname || '网易云用户',
      cookie: merged,
    };
  }
  if (cmd === 'setup') {
    const { o } = parseOpts(rest, 1);
    const patch = {};
    if (o.cookie) {
      patch.cookie = o.cookie;
      clearAuthFromSessionJar();
      sessionJar = mergeCookieStrings(sessionJar, o.cookie);
      cachedUid = null;
      cachedUidCookie = '';
      cachedLikedPid = null;
      cachedLikedPidCookie = '';
    }
    if (o.quality) patch.quality = o.quality;
    if (o.dir) patch.download_dir = o.dir;
    updateConfig(stateDir, patch);
    return { ok: true };
  }

  // ---- Audio Playback (`mpv') & Lossless Downloads ----
  if (cmd === 'player-play-ids') {
    const { o, pos } = parseOpts(rest, 200);
    const ids = String(pos[0] || '').split(',');
    return playSongIds(ids, o.start, stateDir, sockPath, cfgCookie);
  }
  if (cmd === 'player-episode') {
    return playPodcastEpisode(rest[0], stateDir, sockPath, cfgCookie);
  }
  if (cmd === 'player-add') {
    let insertIdx = -1;
    const argsPos = [];
    for (let i = 0; i < rest.length; i++) {
      if (rest[i] === '--insert' && rest[i + 1] !== undefined) {
        const n = Number(rest[++i]);
        if (Number.isInteger(n) && n >= 0) insertIdx = n;
      } else {
        argsPos.push(rest[i]);
      }
    }
    return appendSongToQueue(argsPos[0], stateDir, sockPath, cfgCookie, insertIdx);
  }
  if (cmd === 'player-add-ids') {
    const ids = String(rest[0] || '').split(',');
    return appendSongsToQueueBatch(ids, stateDir, sockPath, cfgCookie);
  }
  if (cmd === 'player-move') {
    const fromIdx = Number(rest[0]);
    const toIdx = Number(rest[1]);
    if (!Number.isInteger(fromIdx) || !Number.isInteger(toIdx) || fromIdx < 0 || toIdx < 0) {
      throw new Error('无效的队列移动索引');
    }
    return serializePlayback(async () => {
      queueGen++;
      const qFile = path.join(stateDir, 'queue.json');
      const curQ = readJsonSafe(qFile, null);
      if (curQ && Array.isArray(curQ.songs) && Math.max(fromIdx, toIdx) < curQ.songs.length && fromIdx !== toIdx) {
        const songs = [...curQ.songs];
        const [picked] = songs.splice(fromIdx, 1);
        songs.splice(toIdx, 0, picked);
        writeJsonAtomic(qFile, { ...curQ, songs }, 0o644);
      }
      await withMpv(stateDir, sockPath, true, async (c) => {
        const mpvTgt = toIdx > fromIdx ? toIdx + 1 : toIdx;
        await c.send(['playlist-move', fromIdx, mpvTgt]);
      });
      return { ok: true };
    });
  }
  if (cmd === 'player-ops') {
    const ops = JSON.parse(rest[0] || '[]');
    if (!Array.isArray(ops)) return { ok: true };
    return serializePlayback(async () => {
      queueGen++;
      await withMpv(stateDir, sockPath, true, async (c) => {
        for (const op of ops) {
          if (Array.isArray(op) && op.length) await c.send(op);
        }
      });
      return { ok: true };
    });
  }
  if (cmd === 'player-jump') {
    const idx0 = Math.max(0, (Number(rest[0]) || 1) - 1);
    return serializePlayback(async () => {
      await withMpv(stateDir, sockPath, true, async (c) => {
        const cnt = await c.send(['get_property', 'playlist-count']);
        if (!Number.isInteger(cnt) || idx0 >= cnt) throw new Error('队列位置超出当前播放列表');
        await c.send(['set_property', 'playlist-pos', idx0]);
        await c.send(['set_property', 'pause', false]);
      });
      return { ok: true };
    });
  }
  if (cmd === 'player-remove') {
    const idx0 = Math.max(0, (Number(rest[0]) || 1) - 1);
    return serializePlayback(async () => {
      queueGen++;
      const qFile = path.join(stateDir, 'queue.json');
      const curQ = readJsonSafe(qFile, null);
      if (curQ && Array.isArray(curQ.songs)) {
        const songs = curQ.songs.filter((_, i) => i !== idx0);
        writeJsonAtomic(qFile, { ...curQ, songs }, 0o644);
      }
      await withMpv(stateDir, sockPath, true, async (c) => {
        const [cnt, cur, paused] = await Promise.all([
          c.send(['get_property', 'playlist-count']),
          c.send(['get_property', 'playlist-pos']),
          c.send(['get_property', 'pause']),
        ]);
        if (!Number.isInteger(cnt) || idx0 >= cnt) return;
        if (idx0 === cur) {
          if (cnt <= 1) {
            await c.send(['stop']);
            await c.send(['playlist-clear']);
          } else {
            await c.send(['set_property', 'playlist-pos', idx0 + 1 < cnt ? idx0 + 1 : idx0 - 1]);
            await c.send(['playlist-remove', idx0]);
            await c.send(['set_property', 'pause', paused === true]);
          }
        } else {
          await c.send(['playlist-remove', idx0]);
        }
      });
      return { ok: true };
    });
  }
  if (cmd === 'player-clear') {
    return serializePlayback(async () => {
      queueGen++;
      latestPlayGen++;
      stopUrlKeepalive();
      const qFile = path.join(stateDir, 'queue.json');
      if (fs.existsSync(qFile)) writeJsonAtomic(qFile, { start: 1, skipped: 0, songs: [] }, 0o644);
      await withMpv(stateDir, sockPath, true, async (c) => {
        await c.send(['stop']);
        await c.send(['playlist-clear']);
      });
      return { ok: true };
    });
  }
  if (cmd === 'player-quit') {
    return serializePlayback(async () => {
      queueGen++;
      latestPlayGen++;
      return quitMpv(stateDir, sockPath);
    });
  }
  if (cmd === 'player-ctl') {
    const sub = rest[0];
    if (sub === 'quit') {
      return serializePlayback(async () => {
        queueGen++;
        latestPlayGen++;
        return quitMpv(stateDir, sockPath);
      });
    }
    const arg = rest[1];
    const onlyLive = ['pause', 'stop', 'volume', 'speed', 'af', 'shuffle', 'repeat', 'seek'].includes(sub);
    await withMpv(stateDir, sockPath, onlyLive, async (c) => {
      if (sub === 'pause') await c.send(['set_property', 'pause', true]);
      else if (sub === 'stop') await c.send(['stop']);
      else if (sub === 'resume') await c.send(['set_property', 'pause', false]);
      else if (sub === 'toggle') {
        const cur = await c.send(['get_property', 'pause']);
        if (!cur || !cur.__error) await c.send(['set_property', 'pause', !(cur === true)]);
      } else if (sub === 'next') {
        await c.send(['playlist-next', 'weak']);
        await c.send(['set_property', 'pause', false]);
      } else if (sub === 'prev') {
        await c.send(['playlist-prev', 'weak']);
        await c.send(['set_property', 'pause', false]);
      } else if (sub === 'seek') {
        const v = Number(arg);
        await c.send(['seek', Number.isFinite(v) ? v : 0, rest[2] || 'relative']);
      } else if (sub === 'volume') {
        const v = Number(arg);
        await c.send(['set_property', 'volume', Number.isFinite(v) ? v : 70]);
      } else if (sub === 'speed') {
        const v = Number(arg);
        await c.send(['set_property', 'speed', Number.isFinite(v) && v > 0 ? v : 1.0]);
      } else if (sub === 'af') await c.send(['set_property', 'af', String(arg || '')]);
      else if (sub === 'shuffle') {
        const want = arg === 'on';
        if (want) {
          await c.send(['set_property', 'loop-file', 'no']);
          await c.send(['set_property', 'loop-playlist', 'inf']);
        }
        const cur = await c.send(['get_property', 'shuffle']);
        const curBool = (cur && cur.__error) ? !want : Boolean(cur);
        if (curBool !== want) {
          await c.send([want ? 'playlist-shuffle' : 'playlist-unshuffle']);
          await c.send(['set_property', 'shuffle', want]);
        }
      } else if (sub === 'repeat') {
        const m = arg || 'list';
        await c.send(['set_property', 'loop-file', m === 'single' ? 'inf' : 'no']);
        await c.send(['set_property', 'loop-playlist', m === 'list' ? 'inf' : 'no']);
      }
    });
    return { ok: true };
  }
  if (cmd === 'player-status') {
    const rawProps = await withMpv(stateDir, sockPath, true, async (c) => {
      const names = [
        'idle-active', 'pause', 'time-pos', 'duration', 'volume',
        'playlist-pos', 'speed', 'loop-file', 'loop-playlist', 'shuffle',
        'media-title',
      ];
      return Promise.all(names.map((n) => c.send(['get_property', n], 450)));
    });
    if (!Array.isArray(rawProps)) return { active: false, props: null };
    const isErr = (v) => Boolean(v && typeof v === 'object' && '__error' in v);
    if (isErr(rawProps[0]) || isErr(rawProps[1])) {
      return { active: false, props: null };
    }
    const props = rawProps.map((v) => (isErr(v) ? null : v));
    return { active: true, props };
  }
  if (cmd === 'downloads-list') {
    return listLiveDownloads(stateDir);
  }
  if (cmd === 'download-song') {
    return downloadLosslessSong(rest[0], stateDir, downloadDir, cfgCookie);
  }

  throw new Error(`Unsupported worker command: ${cmd}`);
}

let inFlight = 0;
let stdinClosed = false;
function maybeExitOnDrain() {
  if (stdinClosed && inFlight === 0) {
    stopUrlKeepalive();
    process.exit(0);
  }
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
  const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
  rl.on('line', (line) => {
    if (!line.trim()) return;
    let req;
    try {
      req = JSON.parse(line);
    } catch {
      return;
    }
    const id = req.id;
    const stDir = req.stateDir || defaultStateDir;
    const dlDir = req.downloadDir || '';
    const sock = req.mpvSock || resolveMpvSock(stDir);
    if (req.mpvBin && typeof req.mpvBin === 'string') mpvBinary = req.mpvBin;
    inFlight++;
    dispatch(Array.isArray(req.args) ? req.args : [], String(req.cookie || ''), stDir, dlDir, sock)
      .then((data) => {
        process.stdout.write(JSON.stringify({ id, ok: true, data }) + '\n');
      })
      .catch((err) => {
        process.stdout.write(JSON.stringify({ id, ok: false, error: err?.message || String(err) }) + '\n');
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
