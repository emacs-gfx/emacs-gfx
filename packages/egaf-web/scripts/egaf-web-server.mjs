// EGAF Zero-Dependency HTTP + Binary RFC 6455 WebSocket + Media/PWA/Font Gateway (Node 18+/22+).
// Uses a local loopback binary TCP socket (`127.0.0.1:0`) with Emacs (`egaf-web.el`)
// and `egaf-web-mpv.mjs` so `EGF1` binary multi-surface scene delta frames, HTTP Range
// audio streams, open-source WebFonts, and PWA assets work seamlessly out of the box.

import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import zlib from 'node:zlib';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const CLIENT_JS_PATH = path.join(__dirname, 'egaf-web-client.js');
const CLIENT_JS_RAW = fs.readFileSync(CLIENT_JS_PATH);
const CLIENT_JS_GZ = zlib.gzipSync(CLIENT_JS_RAW, { level: 6 });
const CLIENT_ETAG = `"${crypto.createHash('sha1').update(CLIENT_JS_RAW).digest('hex').slice(0, 16)}"`;
const SESSION_SECRET = crypto.randomBytes(32);
const IPC_SECRET = process.env.EGAF_IPC_SECRET || '';
const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const MAX_UPLOAD_BYTES = 64 * 1024 * 1024;
const UPLOAD_ROOT = fs.mkdtempSync(path.join(os.tmpdir(), 'egaf-web-uploads-'));
const COMMERCIAL_FONT_DENY_RE = /pragmata/i;

const MIME_BY_EXT = {
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg',
  '.webp': 'image/webp',
  '.gif': 'image/gif',
  '.svg': 'image/svg+xml',
  '.ico': 'image/x-icon',
  '.bmp': 'image/bmp',
  '.avif': 'image/avif',
  '.mp3': 'audio/mpeg',
  '.m4a': 'audio/mp4',
  '.mp4': 'audio/mp4',
  '.aac': 'audio/aac',
  '.flac': 'audio/flac',
  '.ogg': 'audio/ogg',
  '.oga': 'audio/ogg',
  '.opus': 'audio/ogg',
  '.wav': 'audio/wav',
  '.woff2': 'font/woff2',
  '.woff': 'font/woff',
  '.ttf': 'font/ttf',
  '.otf': 'font/otf',
  '.ttc': 'font/collection',
  '.csv': 'text/csv; charset=utf-8',
  '.txt': 'text/plain; charset=utf-8',
  '.md': 'text/markdown; charset=utf-8',
  '.org': 'text/plain; charset=utf-8',
  '.opml': 'text/x-opml; charset=utf-8',
  '.xml': 'application/xml; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
};

const SW_SOURCE = `// EGAF Standalone PWA Service Worker
const CACHE_NAME = 'egaf-pwa-v1';
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => {
  e.waitUntil(self.clients.claim());
});
self.addEventListener('fetch', (e) => {
  const url = new URL(e.request.url);
  if (e.request.method !== 'GET') return;
  if (url.pathname === '/_egaf/ws'
      || url.pathname.startsWith('/_egaf/media/')
      || url.pathname.startsWith('/_egaf/download/')
      || url.pathname === '/_egaf/upload') {
    return;
  }
  const cacheable = url.pathname === '/_egaf/client.js'
                    || url.pathname === '/_egaf/fonts.css'
                    || url.pathname === '/_egaf/icon.svg'
                    || url.pathname.startsWith('/_egaf/font/');
  if (!cacheable) return;
  e.respondWith(
    fetch(e.request).then((res) => {
      if (res && res.status === 200) {
        const clone = res.clone();
        caches.open(CACHE_NAME).then((c) => c.put(e.request, clone)).catch(() => {});
      }
      return res;
    }).catch(() => caches.match(e.request))
  );
});
`;

let server = null;
let ipcSocket = null;
let ipcListenPort = 0;
let state = {
  host: '127.0.0.1',
  port: 8765,
  tokenHash: '',
  defaultApp: '',
  apps: [],
};

const assetMap = new Map();        // token -> absolute file path
const downloadMap = new Map();     // token -> { path, filename }
const fontList = [];               // [{ id, family, weight, style, path, format }]
const fontById = new Map();        // id -> font entry
const clients = new Map();         // cid -> client state
const mpvChannels = new Map();     // channel -> { sock, lastState }
const srcToMediaToken = new Map(); // raw src -> token
const mediaTokenToSrc = new Map(); // token -> raw src
let mediaSeq = 0;
let nextCid = 1;

function emitToEmacs(obj) {
  if (!ipcSocket || ipcSocket.destroyed || !ipcSocket.writable) return;
  const body = Buffer.from(JSON.stringify(obj), 'utf8');
  const hdr = Buffer.allocUnsafe(5);
  hdr[0] = 1;
  hdr.writeUInt32LE(body.length, 1);
  ipcSocket.write(hdr);
  ipcSocket.write(body);
}

function sendMpvControl(sock, obj) {
  if (!sock || sock.destroyed || !sock.writable) return;
  const body = Buffer.from(JSON.stringify(obj), 'utf8');
  const hdr = Buffer.allocUnsafe(5);
  hdr[0] = 3;
  hdr.writeUInt32LE(body.length, 1);
  sock.write(hdr);
  sock.write(body);
}

function mintMediaToken(src) {
  if (!src) return '';
  let tok = srcToMediaToken.get(src);
  if (tok) return tok;
  if (mediaTokenToSrc.size > 512) {
    const oldest = mediaTokenToSrc.keys().next().value;
    if (oldest) {
      const oldSrc = mediaTokenToSrc.get(oldest);
      mediaTokenToSrc.delete(oldest);
      srcToMediaToken.delete(oldSrc);
    }
  }
  tok = `m_${(++mediaSeq).toString(36)}_${crypto.randomBytes(6).toString('hex')}`;
  srcToMediaToken.set(src, tok);
  mediaTokenToSrc.set(tok, src);
  return tok;
}

function clientMatchesMediaChannel(appSlug, channel) {
  const s = String(appSlug || '').toLowerCase();
  const ch = String(channel || '').toLowerCase();
  if (ch.includes('ncm')) return s.includes('ncm');
  if (ch.includes('podcast')) return s.includes('podcast');
  if (ch.includes('telegram')) return s.includes('telegram');
  return true;
}

function broadcastMediaState(mstate, targetClient = null) {
  if (!mstate) return;
  const tok = mstate.src ? mintMediaToken(mstate.src) : '';
  const payload = Buffer.from(JSON.stringify({
    op: 'media_state',
    channel: mstate.channel,
    reason: mstate.reason || 'update',
    active: Boolean(mstate.active && tok),
    streamUrl: tok ? `/_egaf/media/${encodeURIComponent(tok)}` : '',
    title: mstate.title || '',
    paused: Boolean(mstate.paused),
    timePos: Number(mstate.timePos || 0),
    duration: Number(mstate.duration || 0),
    volume: Number(mstate.volume ?? 75),
    muted: Boolean(mstate.muted),
    speed: Number(mstate.speed || 1.0),
    af: String(mstate.af || ''),
    playSeq: Number(mstate.playSeq || 0),
    seekSeq: Number(mstate.seekSeq || 0),
  }), 'utf8');

  if (targetClient) {
    if (clientMatchesMediaChannel(targetClient.app, mstate.channel)) {
      wsSend(targetClient.socket, 0x01, payload);
    }
    return;
  }
  for (const c of clients.values()) {
    if (clientMatchesMediaChannel(c.app, mstate.channel)) {
      wsSend(c.socket, 0x01, payload);
    }
  }
}

function sha256Hex(str) {
  return crypto.createHash('sha256').update(String(str), 'utf8').digest('hex');
}

function signSession(tokenHash) {
  return crypto.createHmac('sha256', SESSION_SECRET).update(tokenHash).digest('hex');
}

function timingSafeEqStr(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string') return false;
  const ba = Buffer.from(a, 'utf8');
  const bb = Buffer.from(b, 'utf8');
  if (ba.length !== bb.length) return false;
  try {
    return crypto.timingSafeEqual(ba, bb);
  } catch {
    return false;
  }
}

function parseCookies(header) {
  const out = {};
  if (!header) return out;
  for (const part of header.split(';')) {
    const idx = part.indexOf('=');
    if (idx > 0) {
      out[part.slice(0, idx).trim()] = decodeURIComponent(part.slice(idx + 1).trim());
    }
  }
  return out;
}

function isAuthenticated(req, urlObj) {
  if (!state.tokenHash) return { ok: true, setCookie: false };
  const cookies = parseCookies(req.headers.cookie || '');
  const expectedSig = signSession(state.tokenHash);
  if (cookies.egaf_session && timingSafeEqStr(cookies.egaf_session, expectedSig)) {
    return { ok: true, setCookie: false };
  }
  const authHeader = req.headers.authorization || '';
  if (authHeader.startsWith('Bearer ')) {
    const raw = authHeader.slice(7).trim();
    if (timingSafeEqStr(sha256Hex(raw), state.tokenHash)) {
      return { ok: true, setCookie: true };
    }
  }
  const qTok = urlObj.searchParams.get('token');
  if (qTok && timingSafeEqStr(sha256Hex(qTok), state.tokenHash)) {
    return { ok: true, setCookie: true };
  }
  return { ok: false, setCookie: false };
}

function escapeHtml(s) {
  return String(s ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function sanitizeFilename(raw) {
  const base = path.basename(String(raw || 'upload.bin')).replace(/[\x00-\x1f/\\:*?"<>|]+/g, '_').trim();
  return base ? base.slice(-120) : 'upload.bin';
}

function appBadgeLabel(slug) {
  const clean = String(slug || 'egaf').replace(/^egaf-/, '').toUpperCase();
  return clean.slice(0, 2) || 'EG';
}

function renderIconSvg(slug) {
  const badge = escapeHtml(appBadgeLabel(slug));
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" width="512" height="512">
  <defs>
    <linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#1b2232"/>
      <stop offset="100%" stop-color="#111520"/>
    </linearGradient>
    <linearGradient id="ac" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#4f8cff"/>
      <stop offset="100%" stop-color="#2563eb"/>
    </linearGradient>
  </defs>
  <rect x="0" y="0" width="512" height="512" rx="112" fill="url(#bg)"/>
  <rect x="20" y="20" width="472" height="472" rx="96" fill="none" stroke="#2d374d" stroke-width="6"/>
  <rect x="76" y="108" width="360" height="18" rx="9" fill="url(#ac)" opacity="0.92"/>
  <text x="256" y="330" text-anchor="middle" fill="#eef2f8"
        font-family="-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif"
        font-size="168" font-weight="700" letter-spacing="-4">${badge}</text>
</svg>`;
}

function renderManifestJson(slug) {
  const isApp = Boolean(slug);
  const title = isApp ? `${slug} · EGAF` : 'EGAF 应用工作台';
  const shortName = isApp ? slug.replace(/^egaf-/, '') : 'EGAF';
  const startUrl = isApp ? `/app/${encodeURIComponent(slug)}` : '/';
  const iconUrl = `/_egaf/icon.svg${isApp ? `?app=${encodeURIComponent(slug)}` : ''}`;
  return JSON.stringify({
    id: startUrl,
    name: title,
    short_name: shortName,
    description: isApp ? `EGAF Web Application (${slug})` : 'EGAF Declarative Web Applications',
    start_url: startUrl,
    scope: startUrl,
    display: 'standalone',
    display_override: ['standalone'],
    background_color: '#14171f',
    theme_color: '#14171f',
    icons: [
      {
        src: iconUrl,
        sizes: 'any',
        type: 'image/svg+xml',
        purpose: 'any maskable',
      },
    ],
  }, null, 2);
}

function renderFontsJson() {
  return JSON.stringify(fontList.map((f) => ({
    id: f.id,
    family: String(f.family || '').replace(/["\\]/g, ''),
    weight: f.weight || 'normal',
    style: f.style || 'normal',
    format: f.format || 'truetype',
    url: `/_egaf/font/${encodeURIComponent(f.id)}`,
  })));
}

function renderFontsCss() {
  if (!fontList.length) return '/* EGAF open-source WebFonts: using host/system font stack */\n';
  return fontList.map((f) => {
    const fam = String(f.family || '').replace(/["\\]/g, '');
    const fmt = f.format || 'truetype';
    const wt = f.weight || 'normal';
    const st = f.style || 'normal';
    return `@font-face {
  font-family: "${fam}";
  src: local("${fam}"), url("/_egaf/font/${encodeURIComponent(f.id)}") format("${fmt}");
  font-weight: ${wt};
  font-style: ${st};
  font-display: swap;
}`;
  }).join('\n\n') + '\n';
}

function renderLoginHtml(errMsg = '') {
  return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>EGAF 访问验证</title>
<link rel="icon" type="image/svg+xml" href="/_egaf/icon.svg">
<style>
  :root {
    color-scheme: light dark;
    --bg: #f6f7f9; --card: #ffffff; --fg: #161a22; --muted: #647084;
    --bd: #dce1ea; --accent: #2563eb; --accent-h: #1d4ed8; --err: #dc2626;
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --bg: #12141a; --card: #1a1e27; --fg: #e6ebf2; --muted: #8b96a9;
      --bd: #2a3140; --accent: #3b82f6; --accent-h: #60a5fa; --err: #f87171;
    }
  }
  * { box-sizing: border-box; }
  body {
    margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 24px;
    background: var(--bg); color: var(--fg);
    font: 16px/1.55 "PragmataPro", "LXGW WenKai", "霞鹜文楷", "PingFang SC", sans-serif;
  }
  form {
    width: 100%; max-width: 380px; padding: 28px; border-radius: 12px;
    background: var(--card); border: 1px solid var(--bd);
  }
  h1 { margin: 0 0 6px; font-size: 20px; font-weight: 600; }
  p { margin: 0 0 20px; font-size: 14px; color: var(--muted); }
  .row { display: flex; gap: 10px; }
  input {
    flex: 1; height: 40px; padding: 0 12px; border-radius: 8px;
    border: 1px solid var(--bd); background: var(--bg); color: var(--fg);
    font: 15px "PragmataPro", "LXGW WenKai Mono", "霞鹜文楷等宽", ui-monospace, monospace;
  }
  input:focus { outline: 2px solid var(--accent); outline-offset: -1px; }
  button {
    height: 40px; padding: 0 18px; border-radius: 8px; border: none;
    background: var(--accent); color: #fff; font: inherit; font-size: 15px;
    font-weight: 500; cursor: pointer; white-space: nowrap;
  }
  button:hover { background: var(--accent-h); }
  .err { margin-top: 12px; font-size: 14px; color: var(--err); }
</style>
</head>
<body>
  <form method="POST" action="/_egaf/auth">
    <h1>EGAF Web 工作台</h1>
    <p>输入访问口令以继续</p>
    <div class="row">
      <input type="password" name="token" placeholder="Access Token" autofocus required>
      <button type="submit">进入</button>
    </div>
    ${errMsg ? `<div class="err">${escapeHtml(errMsg)}</div>` : ''}
  </form>
</body>
</html>`;
}

function renderLauncherHtml() {
  const cards = state.apps.map((a) => `
    <a class="card" href="/app/${encodeURIComponent(a.slug)}">
      <div class="title">${escapeHtml(a.title || a.slug)}</div>
      <div class="slug">${escapeHtml(a.slug)}${a.live ? '  |  运行中' : ''}</div>
      <div class="doc">${escapeHtml(a.doc || 'EGAF 声明式图形应用')}</div>
    </a>`).join('');

  return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="theme-color" content="#14171f">
<link rel="manifest" href="/_egaf/manifest.json">
<link rel="icon" type="image/svg+xml" href="/_egaf/icon.svg">
<title>EGAF 应用启动台</title>
<style>
  :root {
    color-scheme: light dark;
    --bg: #f6f7f9; --card: #ffffff; --card-h: #f0f4fb; --fg: #161a22;
    --muted: #606c80; --subtle: #8893a4; --bd: #dce1ea; --bd-h: #3b82f6;
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --bg: #111318; --card: #181c24; --card-h: #1e2430; --fg: #e6ebf2;
      --muted: #94a0b4; --subtle: #687488; --bd: #272e3d; --bd-h: #4c8dff;
    }
  }
  * { box-sizing: border-box; }
  body {
    margin: 0; min-height: 100vh;
    padding: calc(48px + env(safe-area-inset-top, 0px)) 24px calc(32px + env(safe-area-inset-bottom, 0px));
    background: var(--bg); color: var(--fg);
    font: 16px/1.6 "PragmataPro", "LXGW WenKai", "霞鹜文楷", "PingFang SC", sans-serif;
  }
  main { max-width: 920px; margin: 0 auto; }
  header { margin-bottom: 28px; }
  h1 { margin: 0 0 6px; font-size: 24px; font-weight: 600; letter-spacing: -0.01em; }
  .sub { color: var(--muted); font-size: 15px; }
  .grid {
    display: grid; grid-template-columns: repeat(auto-fill, minmax(270px, 1fr));
    gap: 14px;
  }
  a.card {
    display: block; padding: 18px 20px; border-radius: 12px; text-decoration: none;
    color: inherit; background: var(--card); border: 1px solid var(--bd);
    transition: background 120ms ease, border-color 120ms ease;
  }
  a.card:hover { background: var(--card-h); border-color: var(--bd-h); }
  .title { font-size: 17px; font-weight: 600; margin-bottom: 2px; }
  .slug {
    font: 13px/1.4 "PragmataPro", "LXGW WenKai Mono", "霞鹜文楷等宽", ui-monospace, monospace;
    color: var(--subtle); margin-bottom: 10px;
  }
  .doc { font-size: 14px; color: var(--muted); display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; }
  .empty { color: var(--muted); padding: 32px 0; }
</style>
</head>
<body>
  <main>
    <header>
      <h1>EGAF 应用工作台</h1>
      <div class="sub">共 ${state.apps.length} 个已注册应用，点击卡片直接打开</div>
    </header>
    ${state.apps.length ? `<div class="grid">${cards}</div>` : '<div class="empty">当前尚未加载任何 egaf-defapp 应用。</div>'}
  </main>
</body>
</html>`;
}

function renderAppShellHtml(slug) {
  const encSlug = encodeURIComponent(slug);
  return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover,interactive-widget=resizes-content">
<meta name="theme-color" content="#14171f">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="mobile-web-app-capable" content="yes">
<link rel="manifest" href="/_egaf/manifest.json?app=${encSlug}">
<link id="egaf-favicon" rel="icon" type="image/svg+xml" href="/_egaf/icon.svg?app=${encSlug}">
<link rel="apple-touch-icon" href="/_egaf/icon.svg?app=${encSlug}">
<title>${escapeHtml(slug)} · EGAF</title>
<style>
  html, body {
    margin: 0; padding: 0; width: 100%; height: 100%; overflow: hidden;
    background: #14171f; overscroll-behavior: none;
    -webkit-font-smoothing: antialiased; -moz-osx-font-smoothing: grayscale;
  }
  @media (prefers-color-scheme: light) {
    html, body { background: #f6f7f9; }
  }
  #egaf-stage {
    position: fixed; left: 0; top: 0; width: 100%; height: 100%; display: block;
    user-select: none; -webkit-user-select: none; -webkit-touch-callout: none;
    touch-action: none;
  }
  #egaf-ime {
    position: fixed; left: -9999px; top: 0; width: 2px; height: 18px;
    opacity: 0; padding: 0; margin: 0; border: none; outline: none;
    resize: none; overflow: hidden; background: transparent; color: transparent;
    caret-color: transparent; z-index: -1; font-size: 16px;
  }
  #egaf-status {
    display: none; position: fixed; top: calc(10px + env(safe-area-inset-top, 0px));
    right: 14px; z-index: 2147483640;
    font: 13px/1.4 "PragmataPro", "LXGW WenKai", "霞鹜文楷", "PingFang SC", sans-serif;
    color: #94a3b8; pointer-events: none;
  }
  #egaf-audio-pill {
    display: none; position: fixed; top: calc(12px + env(safe-area-inset-top, 0px));
    right: 14px; z-index: 2147483644; padding: 6px 12px; border-radius: 8px;
    background: #2563eb; color: #ffffff; border: none; cursor: pointer;
    box-shadow: 0 6px 18px rgba(0,0,0,0.32);
    font: 13px/1.4 "PragmataPro", "LXGW WenKai", "霞鹜文楷", "PingFang SC", sans-serif;
  }
  #egaf-audio-pill:hover { background: #1d4ed8; }
  #egaf-file-bar {
    display: none; position: fixed; top: calc(14px + env(safe-area-inset-top, 0px));
    left: 50%; transform: translateX(-50%);
    z-index: 2147483645; align-items: center; gap: 10px; padding: 8px 14px;
    border-radius: 10px; background: #1e2430; color: #e6ebf2;
    border: 1px solid #364154; box-shadow: 0 10px 28px rgba(0,0,0,0.38);
    font: 14px/1.4 "PragmataPro", "LXGW WenKai", "霞鹜文楷", "PingFang SC", sans-serif;
  }
  @media (prefers-color-scheme: light) {
    #egaf-file-bar {
      background: #ffffff; color: #161a22; border-color: #cfd7e3;
      box-shadow: 0 10px 28px rgba(15,23,42,0.14);
    }
  }
  #egaf-file-bar button {
    height: 30px; padding: 0 12px; border-radius: 6px; font: inherit; font-size: 13px;
    cursor: pointer; border: 1px solid transparent; white-space: nowrap;
  }
  #egaf-file-pick-btn { background: #2563eb; color: #ffffff; font-weight: 500; }
  #egaf-file-pick-btn:hover { background: #1d4ed8; }
  #egaf-file-cancel-btn {
    background: transparent; color: inherit; border-color: rgba(148,163,184,0.38);
  }
  #egaf-file-cancel-btn:hover { background: rgba(148,163,184,0.12); }
</style>
</head>
<body>
  <canvas id="egaf-stage"></canvas>
  <textarea id="egaf-ime" autocomplete="off" autocorrect="off" autocapitalize="off" spellcheck="false" aria-label="EGAF Input"></textarea>
  <input id="egaf-file-input" type="file" style="display:none">
  <button id="egaf-audio-pill" type="button">点击开启浏览器音频</button>
  <div id="egaf-file-bar">
    <span id="egaf-file-prompt">选择本地文件</span>
    <button id="egaf-file-pick-btn" type="button">选择文件…</button>
    <button id="egaf-file-cancel-btn" type="button">取消</button>
  </div>
  <div id="egaf-status"></div>
  <script>window.__EGAF_BOOT__ = ${JSON.stringify({ app: slug })};</script>
  <script src="/_egaf/client.js"></script>
</body>
</html>`;
}

function serveLocalRangeFile(req, res, filePath, cacheControl = 'private, max-age=3600') {
  fs.stat(filePath, (err, st) => {
    if (err || !st.isFile()) {
      res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
      res.end('File unreadable');
      return;
    }
    const ext = path.extname(filePath).toLowerCase();
    const mime = MIME_BY_EXT[ext] || 'application/octet-stream';
    const total = st.size;
    const range = req.headers.range;

    if (range && /^bytes=\d*-\d*$/.test(range)) {
      const [sRaw, eRaw] = range.slice(6).split('-');
      let start = sRaw ? parseInt(sRaw, 10) : 0;
      let end = eRaw ? parseInt(eRaw, 10) : total - 1;
      if (!sRaw && eRaw) {
        start = Math.max(0, total - parseInt(eRaw, 10));
        end = total - 1;
      }
      if (start >= total || start > end || start < 0) {
        res.writeHead(416, { 'Content-Range': `bytes */${total}` });
        res.end();
        return;
      }
      end = Math.min(total - 1, end);
      res.writeHead(206, {
        'Content-Type': mime,
        'Content-Length': end - start + 1,
        'Content-Range': `bytes ${start}-${end}/${total}`,
        'Accept-Ranges': 'bytes',
        'Cache-Control': cacheControl,
      });
      if (req.method === 'HEAD') { res.end(); return; }
      fs.createReadStream(filePath, { start, end }).pipe(res);
      return;
    }

    res.writeHead(200, {
      'Content-Type': mime,
      'Content-Length': total,
      'Accept-Ranges': 'bytes',
      'Cache-Control': cacheControl,
    });
    if (req.method === 'HEAD') { res.end(); return; }
    fs.createReadStream(filePath).pipe(res);
  });
}

function serveAsset(req, res, token) {
  const filePath = assetMap.get(token);
  if (!filePath) {
    res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('Asset not found');
    return;
  }
  serveLocalRangeFile(req, res, filePath, 'private, max-age=3600');
}

function proxyRemoteAudioStream(req, res, targetUrl, redirectsLeft = 5) {
  let parsed;
  try {
    parsed = new URL(targetUrl);
  } catch {
    res.writeHead(400, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('Invalid media URL');
    return;
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    res.writeHead(400, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('Unsupported media protocol');
    return;
  }
  const mod = parsed.protocol === 'https:' ? https : http;
  const headers = {
    'User-Agent': 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36',
    Accept: '*/*',
  };
  if (req.headers.range) {
    headers.Range = req.headers.range;
  }
  const upReq = mod.request(parsed, { method: req.method === 'HEAD' ? 'HEAD' : 'GET', headers }, (upRes) => {
    const sc = upRes.statusCode || 502;
    if ([301, 302, 303, 307, 308].includes(sc) && upRes.headers.location && redirectsLeft > 0) {
      upRes.resume();
      const nextUrl = new URL(upRes.headers.location, parsed).toString();
      proxyRemoteAudioStream(req, res, nextUrl, redirectsLeft - 1);
      return;
    }
    const ext = path.extname(parsed.pathname || '').toLowerCase();
    const fallbackMime = MIME_BY_EXT[ext] || 'audio/mpeg';
    const outHeaders = {
      'Content-Type': upRes.headers['content-type'] || fallbackMime,
      'Accept-Ranges': upRes.headers['accept-ranges'] || 'bytes',
      'Cache-Control': 'no-store',
    };
    if (upRes.headers['content-length']) outHeaders['Content-Length'] = upRes.headers['content-length'];
    if (upRes.headers['content-range']) outHeaders['Content-Range'] = upRes.headers['content-range'];
    res.writeHead(sc, outHeaders);
    if (req.method === 'HEAD') {
      upRes.resume();
      res.end();
      return;
    }
    upRes.pipe(res);
  });
  upReq.on('error', () => {
    if (!res.headersSent) {
      res.writeHead(502, { 'Content-Type': 'text/plain; charset=utf-8' });
    }
    try { res.end(); } catch { /* ignore */ }
  });
  req.on('close', () => {
    try { upReq.destroy(); } catch { /* ignore */ }
  });
  upReq.end();
}

function serveMediaStream(req, res, token) {
  const src = mediaTokenToSrc.get(token);
  if (!src) {
    res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('Media stream expired or not found');
    return;
  }
  if (/^https?:\/\//i.test(src)) {
    proxyRemoteAudioStream(req, res, src);
    return;
  }
  serveLocalRangeFile(req, res, src, 'no-store');
}

function serveFont(req, res, fontId) {
  const entry = fontById.get(fontId);
  if (!entry || !entry.path || COMMERCIAL_FONT_DENY_RE.test(entry.family || '')
      || COMMERCIAL_FONT_DENY_RE.test(entry.path)) {
    res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('Font not found');
    return;
  }
  serveLocalRangeFile(req, res, entry.path, 'private, max-age=86400');
}

function serveDownload(req, res, token) {
  const entry = downloadMap.get(token);
  if (!entry || !entry.path) {
    res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('Download expired or not found');
    return;
  }
  fs.stat(entry.path, (err, st) => {
    if (err || !st.isFile()) {
      res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
      res.end('Download file unreadable');
      return;
    }
    const fname = sanitizeFilename(entry.filename || path.basename(entry.path));
    const asciiFallback = fname.replace(/[^\x20-\x7e]+/g, '_') || 'download.bin';
    const ext = path.extname(fname).toLowerCase();
    const mime = MIME_BY_EXT[ext] || 'application/octet-stream';
    res.writeHead(200, {
      'Content-Type': mime,
      'Content-Length': st.size,
      'Content-Disposition': `attachment; filename="${asciiFallback}"; filename*=UTF-8''${encodeURIComponent(fname)}`,
      'Cache-Control': 'no-store',
    });
    if (req.method === 'HEAD') { res.end(); return; }
    fs.createReadStream(entry.path).pipe(res);
  });
}

function handleFileUpload(req, res, urlObj) {
  const cid = parseInt(urlObj.searchParams.get('cid') || '0', 10);
  const reqId = parseInt(urlObj.searchParams.get('reqId') || '0', 10);
  const rawName = urlObj.searchParams.get('name') || 'upload.bin';
  if (!cid || !reqId || !clients.has(cid)) {
    res.writeHead(400, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(JSON.stringify({ ok: false, error: 'Invalid upload session' }));
    return;
  }
  const safeName = sanitizeFilename(rawName);
  const destPath = path.join(UPLOAD_ROOT, `u${cid}_${reqId}_${Date.now()}_${safeName}`);
  const out = fs.createWriteStream(destPath, { mode: 0o600 });
  let total = 0;
  let aborted = false;

  req.on('data', (chunk) => {
    if (aborted) return;
    total += chunk.length;
    if (total > MAX_UPLOAD_BYTES) {
      aborted = true;
      out.destroy();
      try { fs.unlinkSync(destPath); } catch { /* ignore */ }
      res.writeHead(413, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: false, error: 'File exceeds 64 MiB limit' }));
      emitToEmacs({ ev: 'file_cancel', cid, reqId });
      return;
    }
    out.write(chunk);
  });

  req.on('end', () => {
    if (aborted) return;
    out.end(() => {
      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: true, name: safeName, size: total }));
      emitToEmacs({ ev: 'file_picked', cid, reqId, path: destPath, name: safeName });
    });
  });

  req.on('error', () => {
    aborted = true;
    out.destroy();
    try { fs.unlinkSync(destPath); } catch { /* ignore */ }
    emitToEmacs({ ev: 'file_cancel', cid, reqId });
  });
}

// RFC 6455 WebSocket Frame Codec (supports 0x01 Text and 0x02 Binary)
function wsSend(socket, opcode, payloadBuf) {
  if (!socket || socket.destroyed || !socket.writable) return;
  if (socket.writableLength > 4 * 1024 * 1024) return;
  const len = payloadBuf.length;
  let header;
  if (len < 126) {
    header = Buffer.allocUnsafe(2);
    header[0] = 0x80 | opcode;
    header[1] = len;
  } else if (len < 65536) {
    header = Buffer.allocUnsafe(4);
    header[0] = 0x80 | opcode;
    header[1] = 126;
    header.writeUInt16BE(len, 2);
  } else {
    header = Buffer.allocUnsafe(10);
    header[0] = 0x80 | opcode;
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(len), 2);
  }
  socket.write(header);
  if (len > 0) socket.write(payloadBuf);
}

function flushClientQueue(client) {
  if (!client || !client.queue.length) return;
  if (client.flushTimer) {
    clearTimeout(client.flushTimer);
    client.flushTimer = null;
  }
  const batch = client.queue.splice(0, client.queue.length);
  client.inFlight = true;
  if (client.watchdog) clearTimeout(client.watchdog);
  client.watchdog = setTimeout(() => {
    client.watchdog = null;
    client.inFlight = false;
    if (client.queue.length) flushClientQueue(client);
  }, 120);
  emitToEmacs({ ev: 'input', cid: client.cid, batch });
}

function acknowledgeClientTurn(client) {
  if (!client) return;
  client.inFlight = false;
  if (client.watchdog) {
    clearTimeout(client.watchdog);
    client.watchdog = null;
  }
  if (client.queue.length) flushClientQueue(client);
}

function enqueueClientInput(client, ev) {
  if (ev.t === 'file_cancel') {
    emitToEmacs({ ev: 'file_cancel', cid: client.cid, reqId: ev.reqId || 0 });
    return;
  }
  if (ev.t === 'media_ev') {
    const ch = ev.channel ? mpvChannels.get(ev.channel) : null;
    if (ch && ch.sock) {
      sendMpvControl(ch.sock, ev);
    } else {
      for (const [chName, entry] of mpvChannels.entries()) {
        if (entry.sock && clientMatchesMediaChannel(client.app, chName)) {
          sendMpvControl(entry.sock, ev);
        }
      }
    }
    return;
  }
  const q = client.queue;
  const last = q.length ? q[q.length - 1] : null;
  if (last && ev.t === 'move' && last.t === 'move'
      && ev.btn === last.btn && (ev.mods || 0) === (last.mods || 0)) {
    last.x = ev.x;
    last.y = ev.y;
  } else if (last && ev.t === 'wheel' && last.t === 'wheel'
             && (ev.code ?? 1) === (last.code ?? 1)
             && (ev.mods || 0) === (last.mods || 0)
             && last.phase !== 'end' && ev.phase !== 'end') {
    last.x = ev.x;
    last.y = ev.y;
    last.dx = (last.dx || 0) + (ev.dx || 0);
    last.dy = (last.dy || 0) + (ev.dy || 0);
    if (!last.phase && ev.phase) last.phase = ev.phase;
  } else if (last && ev.t === 'resize' && last.t === 'resize') {
    Object.assign(last, ev);
  } else if (last && ev.t === 'route' && last.t === 'route') {
    last.hash = ev.hash;
  } else if (last && ev.t === 'key' && last.t === 'key'
             && ev.repeat && last.repeat && ev.key === last.key) {
    // Coalesce queued OS key-repeat events while a frame is in flight.
  } else {
    q.push(ev);
  }

  const discrete = ev.t !== 'move' && ev.t !== 'wheel' && ev.t !== 'resize'
                   && !(ev.t === 'key' && ev.repeat);
  if (discrete || !client.inFlight) {
    flushClientQueue(client);
  }
}

function consumeWsFrames(client) {
  let buf = client.buf;
  while (buf.length >= 2) {
    const b0 = buf[0];
    const b1 = buf[1];
    const fin = (b0 & 0x80) !== 0;
    const opcode = b0 & 0x0f;
    const masked = (b1 & 0x80) !== 0;
    let len = b1 & 0x7f;
    let off = 2;

    if (len === 126) {
      if (buf.length < 4) break;
      len = buf.readUInt16BE(2);
      off = 4;
    } else if (len === 127) {
      if (buf.length < 10) break;
      const big = buf.readBigUInt64BE(2);
      if (big > 4194304n) {
        client.socket.destroy();
        return;
      }
      len = Number(big);
      off = 10;
    }

    const maskLen = masked ? 4 : 0;
    if (buf.length < off + maskLen + len) break;

    const payload = Buffer.from(buf.subarray(off + maskLen, off + maskLen + len));
    if (masked) {
      const mask = buf.subarray(off, off + 4);
      for (let i = 0; i < len; i++) payload[i] ^= mask[i & 3];
    }
    buf = buf.subarray(off + maskLen + len);

    if (opcode === 0x08) {
      wsSend(client.socket, 0x08, Buffer.alloc(0));
      client.socket.end();
      return;
    }
    if (opcode === 0x09) {
      wsSend(client.socket, 0x0a, payload);
      continue;
    }
    if (opcode === 0x0a) {
      client.alive = true;
      continue;
    }
    if (opcode === 0x01 || opcode === 0x02 || opcode === 0x00) {
      if (opcode !== 0x00) {
        client.fragOp = opcode;
        client.frags = [payload];
      } else if (client.frags) {
        client.frags.push(payload);
      }
      if (fin && client.frags) {
        const full = client.frags.length === 1 ? client.frags[0] : Buffer.concat(client.frags);
        client.frags = null;
        if (client.fragOp === 0x01) {
          try {
            const msg = JSON.parse(full.toString('utf8'));
            if (msg && typeof msg.t === 'string') enqueueClientInput(client, msg);
          } catch { /* ignore malformed frame */ }
        }
      }
    }
  }
  client.buf = buf;
}

function disconnectClient(cid) {
  const c = clients.get(cid);
  if (!c) return;
  clients.delete(cid);
  if (c.flushTimer) clearTimeout(c.flushTimer);
  if (c.watchdog) clearTimeout(c.watchdog);
  try { c.socket.destroy(); } catch { /* ignore */ }
  emitToEmacs({ ev: 'close', cid });
}

function handleRequest(req, res) {
  const urlObj = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);
  const pathname = urlObj.pathname;

  if (pathname === '/favicon.ico') {
    const svg = renderIconSvg(state.defaultApp || 'egaf');
    res.writeHead(200, {
      'Content-Type': 'image/svg+xml; charset=utf-8',
      'Cache-Control': 'public, max-age=86400',
    });
    res.end(svg);
    return;
  }

  if (pathname === '/_egaf/icon.svg') {
    const svg = renderIconSvg(urlObj.searchParams.get('app') || state.defaultApp || 'egaf');
    res.writeHead(200, {
      'Content-Type': 'image/svg+xml; charset=utf-8',
      'Cache-Control': 'public, max-age=86400',
    });
    res.end(svg);
    return;
  }

  if (pathname === '/_egaf/health') {
    res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(JSON.stringify({ ok: true, apps: state.apps.length, clients: clients.size }));
    return;
  }

  if (pathname === '/_egaf/auth' && req.method === 'POST') {
    let body = '';
    req.on('data', (chunk) => {
      if (body.length < 4096) body += chunk.toString('utf8');
    });
    req.on('end', () => {
      const params = new URLSearchParams(body);
      const tok = (params.get('token') || '').trim();
      if (state.tokenHash && timingSafeEqStr(sha256Hex(tok), state.tokenHash)) {
        const sig = signSession(state.tokenHash);
        res.writeHead(303, {
          Location: '/',
          'Set-Cookie': `egaf_session=${sig}; HttpOnly; SameSite=Lax; Path=/`,
        });
        res.end();
      } else {
        const html = renderLoginHtml('访问口令不正确');
        res.writeHead(401, { 'Content-Type': 'text/html; charset=utf-8' });
        res.end(html);
      }
    });
    return;
  }

  const auth = isAuthenticated(req, urlObj);
  if (!auth.ok) {
    const html = renderLoginHtml();
    res.writeHead(401, { 'Content-Type': 'text/html; charset=utf-8' });
    res.end(html);
    return;
  }

  if (auth.setCookie && urlObj.searchParams.has('token')) {
    urlObj.searchParams.delete('token');
    const cleanTarget = urlObj.pathname + (urlObj.search || '');
    const sig = signSession(state.tokenHash);
    res.writeHead(302, {
      Location: cleanTarget || '/',
      'Set-Cookie': `egaf_session=${sig}; HttpOnly; SameSite=Lax; Path=/`,
    });
    res.end();
    return;
  }

  if (pathname === '/_egaf/manifest.json') {
    const body = renderManifestJson((urlObj.searchParams.get('app') || '').trim());
    res.writeHead(200, {
      'Content-Type': 'application/manifest+json; charset=utf-8',
      'Cache-Control': 'private, max-age=300',
    });
    res.end(body);
    return;
  }

  if (pathname === '/_egaf/sw.js') {
    res.writeHead(200, {
      'Content-Type': 'application/javascript; charset=utf-8',
      'Service-Worker-Allowed': '/',
      'Cache-Control': 'no-cache',
    });
    res.end(SW_SOURCE);
    return;
  }

  if (pathname === '/_egaf/fonts.json') {
    const body = renderFontsJson();
    res.writeHead(200, {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'private, max-age=3600',
    });
    res.end(body);
    return;
  }

  if (pathname === '/_egaf/fonts.css') {
    const css = renderFontsCss();
    res.writeHead(200, {
      'Content-Type': 'text/css; charset=utf-8',
      'Cache-Control': 'private, max-age=3600',
    });
    res.end(css);
    return;
  }

  if (pathname.startsWith('/_egaf/font/')) {
    const fontId = decodeURIComponent(pathname.slice('/_egaf/font/'.length));
    serveFont(req, res, fontId);
    return;
  }

  if (pathname === '/_egaf/client.js') {
    if (req.headers['if-none-match'] === CLIENT_ETAG) {
      res.writeHead(304);
      res.end();
      return;
    }
    const acceptGz = /\bgzip\b/.test(req.headers['accept-encoding'] || '');
    const headers = {
      'Content-Type': 'application/javascript; charset=utf-8',
      ETag: CLIENT_ETAG,
      'Cache-Control': 'no-cache',
    };
    if (acceptGz) {
      headers['Content-Encoding'] = 'gzip';
      headers['Content-Length'] = CLIENT_JS_GZ.length;
      res.writeHead(200, headers);
      res.end(CLIENT_JS_GZ);
    } else {
      headers['Content-Length'] = CLIENT_JS_RAW.length;
      res.writeHead(200, headers);
      res.end(CLIENT_JS_RAW);
    }
    return;
  }

  if (pathname === '/_egaf/upload' && req.method === 'POST') {
    handleFileUpload(req, res, urlObj);
    return;
  }

  if (pathname.startsWith('/_egaf/download/')) {
    const token = decodeURIComponent(pathname.slice('/_egaf/download/'.length));
    serveDownload(req, res, token);
    return;
  }

  if (pathname.startsWith('/_egaf/asset/')) {
    const token = decodeURIComponent(pathname.slice('/_egaf/asset/'.length));
    serveAsset(req, res, token);
    return;
  }

  if (pathname.startsWith('/_egaf/media/')) {
    const token = decodeURIComponent(pathname.slice('/_egaf/media/'.length));
    serveMediaStream(req, res, token);
    return;
  }

  if (pathname === '/') {
    if (state.defaultApp) {
      const html = renderAppShellHtml(state.defaultApp);
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      res.end(html);
      return;
    }
    const html = renderLauncherHtml();
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
    res.end(html);
    return;
  }

  let slug = null;
  if (pathname.startsWith('/app/')) {
    slug = decodeURIComponent(pathname.slice(5)).replace(/\/+$/, '');
  } else {
    const cand = decodeURIComponent(pathname.slice(1)).replace(/\/+$/, '');
    if (cand && !cand.includes('/') && state.apps.some((a) => a.slug === cand)) {
      res.writeHead(302, { Location: `/app/${encodeURIComponent(cand)}` });
      res.end();
      return;
    }
  }

  if (slug && /^[a-zA-Z0-9_.-]+$/.test(slug)) {
    const html = renderAppShellHtml(slug);
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
    res.end(html);
    return;
  }

  res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
  res.end('Not Found');
}

function sanitizeShortToken(raw, maxLen = 64) {
  const s = String(raw || '').trim().replace(/[^a-zA-Z0-9_.:@-]/g, '');
  return s.slice(0, maxLen);
}

function handleUpgrade(req, socket) {
  const urlObj = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);
  if (urlObj.pathname !== '/_egaf/ws') {
    socket.destroy();
    return;
  }
  const auth = isAuthenticated(req, urlObj);
  if (!auth.ok) {
    socket.write('HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n');
    socket.destroy();
    return;
  }
  const wsKey = req.headers['sec-websocket-key'];
  if (!wsKey) {
    socket.destroy();
    return;
  }
  const app = (urlObj.searchParams.get('app') || state.defaultApp || '').trim();
  if (!app) {
    socket.write('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
    socket.destroy();
    return;
  }

  const accept = crypto.createHash('sha1').update(wsKey + WS_GUID).digest('base64');
  socket.write(
    'HTTP/1.1 101 Switching Protocols\r\n' +
    'Upgrade: websocket\r\n' +
    'Connection: Upgrade\r\n' +
    `Sec-WebSocket-Accept: ${accept}\r\n\r\n`
  );
  socket.setNoDelay(true);

  const cid = nextCid++;
  const vw = Math.max(240, Math.min(7680, parseInt(urlObj.searchParams.get('vw') || '1280', 10) || 1280));
  const vh = Math.max(180, Math.min(4320, parseInt(urlObj.searchParams.get('vh') || '800', 10) || 800));
  const dpr = Math.max(0.5, Math.min(4, parseFloat(urlObj.searchParams.get('dpr') || '1') || 1));
  const scheme = urlObj.searchParams.get('scheme') === 'light' ? 'light' : 'dark';
  const tab = sanitizeShortToken(urlObj.searchParams.get('tab') || '', 48);
  const route = String(urlObj.searchParams.get('route') || '').slice(0, 512);
  const prefTheme = sanitizeShortToken(urlObj.searchParams.get('theme') || '', 24);
  const prefFont = sanitizeShortToken(urlObj.searchParams.get('font') || '', 32);
  const rawScale = parseFloat(urlObj.searchParams.get('scale') || '');
  const prefScale = Number.isFinite(rawScale) && rawScale >= 0.5 && rawScale <= 3.0 ? rawScale : 0;
  const standalone = urlObj.searchParams.get('standalone') === '1';

  const client = {
    cid,
    app,
    tab,
    socket,
    buf: Buffer.alloc(0),
    fragOp: 0,
    frags: null,
    alive: true,
    queue: [],
    flushTimer: null,
    inFlight: false,
    watchdog: null,
  };
  clients.set(cid, client);
  wsSend(socket, 0x01, Buffer.from(JSON.stringify({ op: 'welcome', cid }), 'utf8'));

  // Replay active audio stream state (if any) for this app channel
  for (const ch of mpvChannels.values()) {
    if (ch.lastState && ch.lastState.active) {
      broadcastMediaState(ch.lastState, client);
    }
  }

  socket.on('data', (chunk) => {
    client.alive = true;
    client.buf = client.buf.length ? Buffer.concat([client.buf, chunk]) : chunk;
    consumeWsFrames(client);
  });
  socket.on('close', () => disconnectClient(cid));
  socket.on('error', () => disconnectClient(cid));

  emitToEmacs({
    ev: 'open',
    cid,
    app,
    tab,
    route,
    prefTheme,
    prefFont,
    prefScale,
    standalone,
    vw,
    vh,
    dpr,
    scheme,
  });
}

function startOrUpdateServer(cfg) {
  const prevHost = state.host;
  const prevPort = state.port;
  state = {
    host: cfg.host || state.host || '127.0.0.1',
    port: cfg.port != null ? Number(cfg.port) : state.port,
    tokenHash: cfg.tokenHash ?? state.tokenHash ?? '',
    defaultApp: cfg.defaultApp ?? state.defaultApp ?? '',
    apps: Array.isArray(cfg.apps) ? cfg.apps : state.apps,
  };

  if (server && state.host === prevHost && state.port === prevPort) {
    const addr = server.address();
    if (addr && typeof addr === 'object') {
      emitToEmacs({ ev: 'ready', host: state.host, port: addr.port, ipcPort: ipcListenPort });
    }
    return;
  }

  if (server) {
    for (const cid of [...clients.keys()]) disconnectClient(cid);
    try { server.close(); } catch { /* ignore */ }
    server = null;
  }

  server = http.createServer(handleRequest);
  server.on('upgrade', handleUpgrade);
  server.on('error', (err) => {
    emitToEmacs({ ev: 'error', message: err.message || String(err) });
  });
  server.listen(state.port, state.host, () => {
    const addr = server.address();
    const actualPort = addr && typeof addr === 'object' ? addr.port : state.port;
    state.port = actualPort;
    emitToEmacs({ ev: 'ready', host: state.host, port: actualPort, ipcPort: ipcListenPort });
  });
}

function cleanupUploadRoot() {
  try {
    fs.rmSync(UPLOAD_ROOT, { recursive: true, force: true });
  } catch { /* ignore */ }
}

function shutdownAll() {
  for (const cid of [...clients.keys()]) disconnectClient(cid);
  for (const entry of mpvChannels.values()) {
    try { entry.sock.destroy(); } catch { /* ignore */ }
  }
  mpvChannels.clear();
  cleanupUploadRoot();
  if (server) {
    try { server.close(() => process.exit(0)); } catch { process.exit(0); }
    setTimeout(() => process.exit(0), 150).unref();
  } else {
    process.exit(0);
  }
}

function registerOpenSourceFonts(items) {
  fontList.length = 0;
  fontById.clear();
  if (!Array.isArray(items)) return;
  for (const it of items) {
    if (!it || typeof it.path !== 'string' || typeof it.family !== 'string') continue;
    // Hard guard: never serve commercial PragmataPro font files externally
    if (COMMERCIAL_FONT_DENY_RE.test(it.family) || COMMERCIAL_FONT_DENY_RE.test(it.path)) {
      continue;
    }
    const id = sanitizeShortToken(it.id || sha256Hex(it.path).slice(0, 12), 40);
    if (!id) continue;
    const entry = {
      id,
      family: it.family,
      weight: it.weight || 'normal',
      style: it.style || 'normal',
      format: it.format || 'truetype',
      path: it.path,
    };
    fontList.push(entry);
    fontById.set(id, entry);
  }
}

function handleEmacsControl(cmd) {
  if (!cmd || typeof cmd !== 'object') return;
  switch (cmd.op) {
    case 'config':
      startOrUpdateServer(cmd);
      break;
    case 'fonts':
      registerOpenSourceFonts(cmd.fonts);
      break;
    case 'assets':
      if (cmd.map && typeof cmd.map === 'object') {
        for (const [tok, fp] of Object.entries(cmd.map)) {
          if (typeof fp === 'string' && fp) assetMap.set(tok, fp);
        }
      }
      break;
    case 'downloads':
      if (cmd.map && typeof cmd.map === 'object') {
        for (const [tok, info] of Object.entries(cmd.map)) {
          if (info && typeof info.path === 'string') {
            downloadMap.set(tok, { path: info.path, filename: info.filename || '' });
          }
        }
      }
      break;
    case 'host': {
      const msg = cmd.msg;
      if (!msg || typeof msg !== 'object') break;
      const frame = Buffer.from(JSON.stringify(msg), 'utf8');
      if (cmd.cid === 0) {
        // Broadcast host event (e.g. headless global alert / audio tone)
        const targetApp = cmd.app || '';
        for (const c of clients.values()) {
          if (!targetApp || c.app === targetApp) {
            wsSend(c.socket, 0x01, frame);
          }
        }
      } else {
        const c = clients.get(cmd.cid);
        if (c) wsSend(c.socket, 0x01, frame);
      }
      break;
    }
    case 'ack': {
      const c = clients.get(cmd.cid);
      if (c) acknowledgeClientTurn(c);
      break;
    }
    case 'kick':
      disconnectClient(cmd.cid);
      break;
    case 'stop':
      shutdownAll();
      break;
  }
}

// Local loopback binary IPC server (`[type:u8][len:u32-le][payload]`)
// Packet types:
//   1 = Emacs JSON control bus
//   2 = Emacs -> Browser zero-copy `EGF1` binary scene frame
//   3 = Virtual MPV (`egaf-web-mpv.mjs`) <-> Browser real-time media bridge
const ipcServer = net.createServer((sock) => {
  sock.setNoDelay(true);
  let authed = !IPC_SECRET;
  let role = 'unknown'; // 'emacs' | 'mpv'
  let mpvChannel = '';
  let buf = Buffer.alloc(0);

  sock.on('data', (chunk) => {
    buf = buf.length ? Buffer.concat([buf, chunk]) : chunk;
    while (buf.length >= 5) {
      const ptype = buf[0];
      const plen = buf.readUInt32LE(1);
      if (plen > 32 * 1024 * 1024) {
        sock.destroy();
        return;
      }
      if (buf.length < 5 + plen) break;
      const payload = buf.subarray(5, 5 + plen);
      buf = buf.subarray(5 + plen);

      if (!authed || role === 'unknown') {
        if (ptype === 1) {
          let authCmd = null;
          try { authCmd = JSON.parse(payload.toString('utf8')); } catch { sock.destroy(); return; }
          if (IPC_SECRET) {
            if (!authCmd || authCmd.op !== 'auth' || !timingSafeEqStr(authCmd.secret, IPC_SECRET)) {
              sock.destroy();
              return;
            }
            authed = true;
            role = 'emacs';
            ipcSocket = sock;
            continue;
          }
          authed = true;
          role = 'emacs';
          ipcSocket = sock;
          handleEmacsControl(authCmd);
          continue;
        }
        if (ptype === 3) {
          let hello = null;
          try { hello = JSON.parse(payload.toString('utf8')); } catch { sock.destroy(); return; }
          if (!hello || hello.op !== 'mpv_hello'
              || (IPC_SECRET && !timingSafeEqStr(hello.secret, IPC_SECRET))) {
            sock.destroy();
            return;
          }
          authed = true;
          role = 'mpv';
          mpvChannel = sanitizeShortToken(hello.channel || 'default', 64) || 'default';
          const prev = mpvChannels.get(mpvChannel);
          mpvChannels.set(mpvChannel, { sock, lastState: prev ? prev.lastState : null });
          continue;
        }
        sock.destroy();
        return;
      }

      if (role === 'emacs') {
        if (ptype === 2) {
          if (plen >= 4) {
            const cid = payload.readUInt32LE(0);
            const c = clients.get(cid);
            if (c) {
              wsSend(c.socket, 0x02, payload.subarray(4));
              acknowledgeClientTurn(c);
            }
          }
        } else if (ptype === 1) {
          let cmd = null;
          try { cmd = JSON.parse(payload.toString('utf8')); } catch { continue; }
          handleEmacsControl(cmd);
        }
      } else if (role === 'mpv' && ptype === 3) {
        let msg = null;
        try { msg = JSON.parse(payload.toString('utf8')); } catch { continue; }
        if (!msg || typeof msg !== 'object') continue;
        const ch = mpvChannel || sanitizeShortToken(msg.channel || 'default', 64);
        if (msg.op === 'mpv_state') {
          msg.channel = ch;
          mpvChannels.set(ch, { sock, lastState: msg });
          broadcastMediaState(msg);
        } else if (msg.op === 'mpv_bye') {
          const stopped = { channel: ch, active: false, src: '', paused: true };
          mpvChannels.delete(ch);
          broadcastMediaState(stopped);
        }
      }
    }
  });

  sock.on('close', () => {
    if (role === 'emacs' && ipcSocket === sock) {
      shutdownAll();
    } else if (role === 'mpv' && mpvChannel) {
      const cur = mpvChannels.get(mpvChannel);
      if (cur && cur.sock === sock) {
        mpvChannels.delete(mpvChannel);
        broadcastMediaState({ channel: mpvChannel, active: false, src: '', paused: true });
      }
    }
  });
  sock.on('error', () => {
    if (role === 'emacs' && ipcSocket === sock) shutdownAll();
  });
});

ipcServer.listen(0, '127.0.0.1', () => {
  const addr = ipcServer.address();
  ipcListenPort = addr && typeof addr === 'object' ? addr.port : 0;
  process.stdout.write(`${JSON.stringify({ ev: 'ipc', port: ipcListenPort })}\n`);
});

setInterval(() => {
  for (const [cid, c] of clients.entries()) {
    if (!c.alive) {
      disconnectClient(cid);
      continue;
    }
    c.alive = false;
    wsSend(c.socket, 0x09, Buffer.alloc(0));
  }
}, 25000).unref();

process.on('SIGINT', shutdownAll);
process.on('SIGTERM', shutdownAll);
process.stdin.resume();
process.stdin.on('end', shutdownAll);
process.stdin.on('close', shutdownAll);
