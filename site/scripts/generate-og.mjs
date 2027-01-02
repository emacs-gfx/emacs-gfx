#!/usr/bin/env node
// Generate bilingual 1200x630 Open Graph preview cards for Emacs GFX from the
// landing page copy truth source (site/src/data/landing.mjs) and brand fonts.

import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { fileURLToPath } from 'node:url';
import sharp from 'sharp';
import { landing } from '../src/data/landing.mjs';

const execFileAsync = promisify(execFile);

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const SITE_DIR = path.resolve(__dirname, '..');
const ROOT_DIR = path.resolve(SITE_DIR, '..');
const OUTPUT_DIR = path.join(SITE_DIR, 'public', 'og');
const META_PATH = path.join(SITE_DIR, 'src', 'data', 'og-meta.json');
const ICON_PATH = path.join(ROOT_DIR, 'design', 'egfx-icon.svg');

const CARD_WIDTH = 1200;
const CARD_HEIGHT = 630;

const CHROME_CANDIDATES = [
  process.env.CHROME_BIN,
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  '/Applications/Chromium.app/Contents/MacOS/Chromium',
  '/usr/bin/google-chrome',
  '/usr/bin/chromium',
  '/usr/bin/chromium-browser',
].filter(Boolean);

function findChrome() {
  for (const bin of CHROME_CANDIDATES) {
    if (fs.existsSync(bin)) return bin;
  }
  throw new Error('No Chrome/Chromium binary found (set CHROME_BIN to override).');
}

function escapeHtml(text) {
  return String(text)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function cardSpec(language) {
  const data = landing(language);
  if (language === 'zh') {
    return {
      key: 'zh',
      filename: 'zh-cn.png',
      lang: 'zh-CN',
      brandLine: 'EMACS GFX · 原生图形与应用生态',
      modulesLine: 'egfx · egaf · egfx-mesh · egfx-browser',
      urlLabel: 'emacs-gfx.github.io/zh-cn/',
      headline: data.headline,
      subLine1: 'macOS Metal · Windows Direct3D 11 · Linux Vulkan · 零 OpenGL',
      subLine2: '纯 Elisp 120 FPS 桌面应用、多机持久工作区与原生 WebView / ABI',
      footerLeft: 'github.com/emacs-gfx',
      footerRight: 'GNU Emacs 29.1+ · GPL-3.0',
    };
  }
  return {
    key: 'en',
    filename: 'landing.png',
    lang: 'en',
    brandLine: 'EMACS GFX · NATIVE GRAPHICS & APPS',
    modulesLine: 'egfx · egaf · egfx-mesh · egfx-browser',
    urlLabel: 'emacs-gfx.github.io',
    headline: data.headline,
    subLine1: 'macOS Metal · Windows Direct3D 11 · Linux Vulkan · Zero OpenGL',
    subLine2: '120 FPS pure-Elisp GUI apps, persistent workspaces & native WebView / ABI',
    footerLeft: 'github.com/emacs-gfx',
    footerRight: 'GNU Emacs 29.1+ · GPL-3.0',
  };
}

function renderHtml(spec, iconDataUri) {
  const isZh = spec.key === 'zh';
  const headlineHtml = isZh
    ? spec.headline
        .split('\u200b')
        .map((part) => `<span>${escapeHtml(part)}</span>`)
        .join('<br />')
    : escapeHtml(spec.headline);

  return `<!doctype html>
<html lang="${spec.lang}">
<head>
  <meta charset="utf-8" />
  <link rel="stylesheet" href="/node_modules/@fontsource-variable/source-serif-4/opsz.css" />
  <link rel="stylesheet" href="/node_modules/@fontsource-variable/noto-serif-sc/wght.css" />
  <link rel="stylesheet" href="/node_modules/@fontsource/ibm-plex-mono/400.css" />
  <link rel="stylesheet" href="/node_modules/@fontsource/ibm-plex-mono/500.css" />
  <link rel="stylesheet" href="/node_modules/@fontsource/ibm-plex-mono/600.css" />
  <link rel="stylesheet" href="/node_modules/lxgw-wenkai-webfont/lxgwwenkai-regular.css" />
  <style>
    * { box-sizing: border-box; margin: 0; padding: 0; }
    html, body {
      width: ${CARD_WIDTH}px;
      height: ${CARD_HEIGHT}px;
      overflow: hidden;
      background: #141619;
      color: #e8e6e0;
      -webkit-font-smoothing: antialiased;
      text-rendering: optimizeLegibility;
    }
    .card {
      position: relative;
      width: ${CARD_WIDTH}px;
      height: ${CARD_HEIGHT}px;
      display: flex;
      flex-direction: column;
      justify-content: space-between;
      padding: 58px 76px 46px;
      background:
        radial-gradient(ellipse 68% 76% at 77% 26%, rgba(56, 189, 248, 0.14) 0%, rgba(14, 165, 233, 0.055) 42%, rgba(20, 22, 25, 0) 74%),
        radial-gradient(ellipse 42% 48% at 14% 88%, rgba(56, 189, 248, 0.045) 0%, rgba(20, 22, 25, 0) 70%),
        #141619;
    }
    .top-bar {
      position: absolute;
      top: 0;
      left: 0;
      right: 0;
      height: 6px;
      background: linear-gradient(90deg, #38bdf8 0%, #0ea5e9 55%, #0284c7 100%);
    }
    .header {
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding-bottom: 30px;
      border-bottom: 1px solid rgba(255, 255, 255, 0.09);
    }
    .brand {
      display: flex;
      align-items: center;
      gap: 20px;
    }
    .icon {
      width: 64px;
      height: 64px;
      border-radius: 14px;
      display: block;
      flex-shrink: 0;
    }
    .brand-copy {
      display: flex;
      flex-direction: column;
      gap: 8px;
    }
    .brand-line {
      font-family: "IBM Plex Mono", "LXGW WenKai", sans-serif;
      font-size: 18px;
      font-weight: 500;
      letter-spacing: ${isZh ? '0.09em' : '0.11em'};
      color: #5cc8ff;
      line-height: 1.2;
    }
    .modules-line {
      font-family: "IBM Plex Mono", monospace;
      font-size: 15px;
      font-weight: 400;
      letter-spacing: 0.02em;
      color: #8b8f98;
      line-height: 1.2;
    }
    .site-url {
      font-family: "IBM Plex Mono", monospace;
      font-size: 16px;
      font-weight: 400;
      color: #8b8f98;
      letter-spacing: 0.01em;
    }
    .body {
      display: flex;
      flex-direction: column;
      justify-content: center;
      padding: 12px 0 8px;
    }
    .headline {
      font-family: "Source Serif 4 Variable", "Noto Serif SC Variable", "Songti SC", Georgia, serif;
      font-size: ${isZh ? '76px' : '74px'};
      font-weight: ${isZh ? '600' : '700'};
      line-height: ${isZh ? '1.18' : '1.12'};
      letter-spacing: ${isZh ? '0.015em' : '-0.022em'};
      color: #eceae4;
      max-width: ${isZh ? '12em' : '22ch'};
      text-wrap: balance;
      word-break: ${isZh ? 'keep-all' : 'normal'};
    }
    .sublines {
      margin-top: 28px;
      display: flex;
      flex-direction: column;
      gap: 10px;
      font-family: ${isZh
        ? '"LXGW WenKai", "Source Serif 4 Variable", "Noto Serif SC Variable", sans-serif'
        : '"Source Serif 4 Variable", Georgia, serif'};
      font-size: ${isZh ? '22px' : '24px'};
      font-weight: 400;
      line-height: 1.45;
    }
    .sub-1 {
      color: #b8b6af;
    }
    .sub-2 {
      color: #989da7;
    }
    .footer {
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding-top: 22px;
      border-top: 1px solid rgba(255, 255, 255, 0.09);
      font-family: "IBM Plex Mono", monospace;
      font-size: 16px;
      line-height: 1.2;
    }
    .footer-left {
      color: #5cc8ff;
    }
    .footer-right {
      color: #8b8f98;
    }
  </style>
</head>
<body>
  <main class="card">
    <div class="top-bar"></div>
    <header class="header">
      <div class="brand">
        <img class="icon" src="${iconDataUri}" alt="" width="64" height="64" />
        <div class="brand-copy">
          <div class="brand-line">${escapeHtml(spec.brandLine)}</div>
          <div class="modules-line">${escapeHtml(spec.modulesLine)}</div>
        </div>
      </div>
      <div class="site-url">${escapeHtml(spec.urlLabel)}</div>
    </header>
    <section class="body">
      <h1 class="headline">${headlineHtml}</h1>
      <div class="sublines">
        <p class="sub-1">${escapeHtml(spec.subLine1)}</p>
        <p class="sub-2">${escapeHtml(spec.subLine2)}</p>
      </div>
    </section>
    <footer class="footer">
      <span class="footer-left">${escapeHtml(spec.footerLeft)}</span>
      <span class="footer-right">${escapeHtml(spec.footerRight)}</span>
    </footer>
  </main>
</body>
</html>`;
}

const MIME_TYPES = {
  '.css': 'text/css; charset=utf-8',
  '.html': 'text/html; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.woff': 'font/woff',
  '.woff2': 'font/woff2',
};

function startAssetServer(pages) {
  return new Promise((resolve, reject) => {
    const server = http.createServer((req, res) => {
      const urlPath = new URL(req.url || '/', 'http://127.0.0.1').pathname;
      if (pages.has(urlPath)) {
        res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
        res.end(pages.get(urlPath));
        return;
      }
      if (urlPath.startsWith('/node_modules/')) {
        const rel = urlPath.replace(/^\/+/, '');
        const abs = path.resolve(SITE_DIR, rel);
        if (!abs.startsWith(path.join(SITE_DIR, 'node_modules') + path.sep) || !fs.existsSync(abs)) {
          res.writeHead(404);
          res.end('Not found');
          return;
        }
        const ext = path.extname(abs).toLowerCase();
        res.writeHead(200, { 'Content-Type': MIME_TYPES[ext] || 'application/octet-stream' });
        fs.createReadStream(abs).pipe(res);
        return;
      }
      res.writeHead(404);
      res.end('Not found');
    });
    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const addr = server.address();
      resolve({ server, port: addr.port });
    });
  });
}

async function main() {
  const chromeBin = findChrome();
  const iconSvg = fs.readFileSync(ICON_PATH, 'utf8');
  const iconDataUri = `data:image/svg+xml;base64,${Buffer.from(iconSvg).toString('base64')}`;

  const specs = [cardSpec('en'), cardSpec('zh')];
  const pages = new Map();
  for (const spec of specs) {
    pages.set(`/${spec.key}.html`, renderHtml(spec, iconDataUri));
  }

  fs.mkdirSync(OUTPUT_DIR, { recursive: true });
  const { server, port } = await startAssetServer(pages);
  const meta = {};

  try {
    for (const spec of specs) {
      const profileDir = fs.mkdtempSync(path.join(os.tmpdir(), 'egfx-og-chrome-'));
      const rawPath = path.join(profileDir, spec.filename);
      const outPath = path.join(OUTPUT_DIR, spec.filename);
      const url = `http://127.0.0.1:${port}/${spec.key}.html`;

      try {
        await execFileAsync(
          chromeBin,
          [
            '--headless=new',
            `--user-data-dir=${profileDir}`,
            '--no-proxy-server',
            '--disable-gpu',
            '--no-first-run',
            '--no-default-browser-check',
            '--hide-scrollbars',
            '--force-device-scale-factor=1',
            `--window-size=${CARD_WIDTH},${CARD_HEIGHT}`,
            '--virtual-time-budget=1500',
            `--screenshot=${rawPath}`,
            url,
          ],
          { timeout: 20_000 },
        );

        const optimized = await sharp(rawPath)
          .resize(CARD_WIDTH, CARD_HEIGHT, { fit: 'cover' })
          .png({ compressionLevel: 9, palette: false })
          .toBuffer();

        fs.writeFileSync(outPath, optimized);

        const hash = crypto.createHash('sha256').update(optimized).digest('hex').slice(0, 8);
        meta[spec.key] = hash;
        console.log(`wrote ${path.relative(ROOT_DIR, outPath)} (${optimized.length} bytes, v=${hash})`);
      } finally {
        fs.rmSync(profileDir, { recursive: true, force: true });
      }
    }
  } finally {
    server.close();
  }

  fs.writeFileSync(META_PATH, `${JSON.stringify(meta, null, 2)}\n`, 'utf8');
  console.log(`wrote ${path.relative(ROOT_DIR, META_PATH)}`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
