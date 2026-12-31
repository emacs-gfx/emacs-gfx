// HTTP fetch, OS system-proxy auto-discovery with direct failover, scoped Eastmoney circuit-breaker & cache utilities.
import { execFile, execFileSync } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import os from 'node:os';
import path from 'node:path';
import tls from 'node:tls';
import zlib from 'node:zlib';


const UA =
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';
const SINA_HEADERS = { 'User-Agent': UA, Referer: 'https://finance.sina.com.cn/' };
const EM_HEADERS = { 'User-Agent': UA, Referer: 'https://quote.eastmoney.com/' };
const SHFE_HEADERS = { 'User-Agent': UA, Referer: 'https://www.shfe.com.cn/' };
const GB_DECODER = new TextDecoder('gb18030');

let _defaultStateDir = path.join(os.homedir(), '.emacs.d', 'egaf-market');
export function setDefaultStateDir(dir) { if (dir) _defaultStateDir = dir; }
export function getDefaultStateDir() { return _defaultStateDir; }

// ------------------------------------------------------------------ Persistence & Cache

const memCache = new Map();
const lastGoodCache = new Map();
const industryBoardCodeMap = new Map();
const sinaBoardCodeMap = new Map();
const sinaBoardNameByCode = new Map();
let clistCooldownUntil = 0;
let klineHisCooldownUntil = 0;
let push2CooldownUntil = 0;
const inflightMap = new Map();

function dedupeInflight(key, fn) {
  const existing = inflightMap.get(key);
  if (existing) return existing;
  const p = Promise.resolve()
    .then(fn)
    .finally(() => {
      if (inflightMap.get(key) === p) inflightMap.delete(key);
    });
  inflightMap.set(key, p);
  return p;
}

function cacheGet(key, ttlMs) {
  const hit = memCache.get(key);
  if (!hit) return null;
  if (Date.now() - hit.ts > ttlMs) {
    memCache.delete(key);
    return null;
  }
  return hit.val;
}

function lastGoodSet(key, val) {
  if (val === null || val === undefined) return val;
  if (lastGoodCache.has(key)) lastGoodCache.delete(key);
  lastGoodCache.set(key, val);
  if (lastGoodCache.size > 640) {
    const oldest = lastGoodCache.keys().next().value;
    if (oldest !== undefined) lastGoodCache.delete(oldest);
  }
  return val;
}

function lastGoodGet(key) {
  return lastGoodCache.get(key) ?? null;
}

function cacheSet(key, val) {
  memCache.set(key, { ts: Date.now(), val });
  lastGoodSet(key, val);
  return val;
}

function ensureDir(dir) {
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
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
  ensureDir(dir);
  const tmp = `${file}.tmp.${process.pid}.${Date.now()}.${Math.random().toString(16).slice(2, 8)}`;
  try {
    fs.writeFileSync(tmp, JSON.stringify(obj, null, 2) + '\n', { encoding: 'utf8', mode });
    if (process.platform !== 'win32') {
      try { fs.chmodSync(tmp, mode); } catch { /* ignore */ }
    }
    fs.renameSync(tmp, file);
  } catch (err) {
    try { if (fs.existsSync(tmp)) fs.unlinkSync(tmp); } catch { /* ignore */ }
    throw err;
  }
}

function toNum(v, fallback = null) {
  if (v === null || v === undefined || v === '' || v === '-') return fallback;
  const n = Number(v);
  return Number.isFinite(n) ? n : fallback;
}

function roundN(v, digits = 4) {
  if (!Number.isFinite(v)) return null;
  const f = 10 ** digits;
  return Math.round(v * f) / f;
}

function nowStamp() {
  const d = new Date();
  const pad = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

function sleepMs(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

// ------------------------------------------------------------------ OS System Proxy Auto-Discovery + Direct Failover

let _proxyState = { url: '', bypass: [], ts: 0, refreshing: false };
let _proxyCooldownUntil = 0;

function parseEnvBypassList() {
  const raw = process.env.NO_PROXY || process.env.no_proxy || '';
  return raw
    .split(/[,\s;]+/)
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean);
}

function normalizeProxyUrl(raw) {
  const s = String(raw || '').trim();
  if (!s) return '';
  if (/^https?:\/\//i.test(s)) return s;
  if (/^[a-z0-9.-]+:\d+$/i.test(s)) return `http://${s}`;
  return '';
}

function parseScutilProxyOutput(txt) {
  if (!txt) return { url: '', bypass: [] };
  const getVal = (k) => {
    const m = txt.match(new RegExp(`^\\s*${k}\\s*:\\s*(.+)$`, 'm'));
    return m ? m[1].trim() : '';
  };
  const httpsOn = getVal('HTTPSEnable') === '1';
  const httpOn = getVal('HTTPEnable') === '1';
  const host = (httpsOn && getVal('HTTPSProxy')) || (httpOn && getVal('HTTPProxy')) || '';
  const port = (httpsOn && getVal('HTTPSPort')) || (httpOn && getVal('HTTPPort')) || '';
  const bypass = [];
  const exBlock = txt.match(/ExceptionsList\s*:\s*<array>\s*\{([\s\S]*?)\}/);
  if (exBlock) {
    for (const ln of exBlock[1].split('\n')) {
      const m = ln.match(/:\s*(\S+)/);
      if (m && m[1]) bypass.push(m[1].trim().toLowerCase());
    }
  }
  return {
    url: host && port ? `http://${host}:${port}` : '',
    bypass,
  };
}

function parseWinRegProxyOutput(txt) {
  if (!txt) return { url: '', bypass: [] };
  const enMatch = txt.match(/ProxyEnable\s+REG_DWORD\s+(0x[0-9a-fA-F]+|\d+)/);
  const enabled = enMatch ? Number(enMatch[1]) === 1 : false;
  if (!enabled) return { url: '', bypass: [] };
  const srvMatch = txt.match(/ProxyServer\s+REG_SZ\s+([^\r\n]+)/);
  const rawSrv = srvMatch ? srvMatch[1].trim() : '';
  let picked = '';
  if (rawSrv.includes('=')) {
    for (const part of rawSrv.split(';')) {
      const [k, v] = part.split('=');
      if (/^(https|http)$/i.test(String(k || '').trim()) && v) {
        picked = normalizeProxyUrl(v);
        if (/^https$/i.test(k.trim())) break;
      }
    }
  } else {
    picked = normalizeProxyUrl(rawSrv);
  }
  const ovMatch = txt.match(/ProxyOverride\s+REG_SZ\s+([^\r\n]+)/);
  const bypass = ovMatch
    ? ovMatch[1].split(/[;\s,]+/).map((s) => s.trim().toLowerCase()).filter(Boolean)
    : [];
  return { url: picked, bypass };
}

function detectSystemProxySync() {
  const envP = normalizeProxyUrl(
    process.env.HTTPS_PROXY || process.env.https_proxy || process.env.HTTP_PROXY || process.env.http_proxy
  );
  const envBypass = parseEnvBypassList();
  if (envBypass.includes('*')) return { url: '', bypass: envBypass };
  if (envP) return { url: envP, bypass: envBypass };
  try {
    if (process.platform === 'darwin') {
      const out = execFileSync('/usr/sbin/scutil', ['--proxy'], {
        encoding: 'utf8',
        timeout: 900,
        stdio: ['ignore', 'pipe', 'ignore'],
      });
      const parsed = parseScutilProxyOutput(out);
      return { url: parsed.url, bypass: [...new Set([...envBypass, ...parsed.bypass])] };
    }
    if (process.platform === 'win32') {
      const out = execFileSync(
        'reg.exe',
        ['query', 'HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings'],
        { encoding: 'utf8', timeout: 1100, windowsHide: true, stdio: ['ignore', 'pipe', 'ignore'] }
      );
      const parsed = parseWinRegProxyOutput(out);
      return { url: parsed.url, bypass: [...new Set([...envBypass, ...parsed.bypass])] };
    }
  } catch { /* fall back to direct */ }
  return { url: '', bypass: envBypass };
}

function refreshSystemProxyAsync() {
  if (_proxyState.refreshing) return;
  const envBypass = parseEnvBypassList();
  if (envBypass.includes('*')) {
    _proxyState = { url: '', bypass: envBypass, ts: Date.now(), refreshing: false };
    return;
  }
  const envP = normalizeProxyUrl(
    process.env.HTTPS_PROXY || process.env.https_proxy || process.env.HTTP_PROXY || process.env.http_proxy
  );
  if (envP) {
    _proxyState = { url: envP, bypass: envBypass, ts: Date.now(), refreshing: false };
    return;
  }
  if (process.platform === 'darwin') {
    _proxyState.refreshing = true;
    execFile('/usr/sbin/scutil', ['--proxy'], { timeout: 1000 }, (err, stdout) => {
      const parsed = err ? { url: '', bypass: [] } : parseScutilProxyOutput(stdout);
      _proxyState = {
        url: parsed.url,
        bypass: [...new Set([...envBypass, ...parsed.bypass])],
        ts: Date.now(),
        refreshing: false,
      };
    });
    return;
  }
  if (process.platform === 'win32') {
    _proxyState.refreshing = true;
    execFile(
      'reg.exe',
      ['query', 'HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings'],
      { timeout: 1200, windowsHide: true },
      (err, stdout) => {
        const parsed = err ? { url: '', bypass: [] } : parseWinRegProxyOutput(stdout);
        _proxyState = {
          url: parsed.url,
          bypass: [...new Set([...envBypass, ...parsed.bypass])],
          ts: Date.now(),
          refreshing: false,
        };
      }
    );
    return;
  }
  _proxyState = { url: '', bypass: envBypass, ts: Date.now(), refreshing: false };
}

function getEffectiveProxyForUrl(targetUrl) {
  if (Date.now() < _proxyCooldownUntil) return '';
  if (_proxyState.ts === 0) {
    const init = detectSystemProxySync();
    _proxyState = { ...init, ts: Date.now(), refreshing: false };
  } else if (Date.now() - _proxyState.ts > 12000) {
    refreshSystemProxyAsync();
  }
  if (!_proxyState.url) return '';
  let host = '';
  try {
    host = new URL(targetUrl).hostname.toLowerCase();
  } catch {
    return '';
  }
  if (
    !host ||
    host === 'localhost' ||
    host === '127.0.0.1' ||
    host === '::1' ||
    host.endsWith('.local') ||
    host.endsWith('.mgr') ||
    /^127\./.test(host) ||
    /^10\./.test(host) ||
    /^192\.168\./.test(host) ||
    /^172\.(1[6-9]|2\d|3[01])\./.test(host)
  ) {
    return '';
  }
  for (const pat of _proxyState.bypass) {
    if (!pat || pat === '<local>') continue;
    if (pat === '*') return '';
    const clean = pat.replace(/^\*\./, '.');
    if (host === pat || (clean.startsWith('.') && (host.endsWith(clean) || host === clean.slice(1)))) {
      return '';
    }
  }
  return _proxyState.url;
}

function decompressHttpBody(buf, contentEncoding) {
  const enc = String(contentEncoding || '').toLowerCase();
  if (!buf.length || !enc || enc === 'identity') return buf;
  try {
    if (enc.includes('gzip') || enc.includes('x-gzip')) return zlib.gunzipSync(buf);
    if (enc.includes('br')) return zlib.brotliDecompressSync(buf);
    if (enc.includes('deflate')) return zlib.inflateSync(buf);
  } catch { /* fall back to raw buffer */ }
  return buf;
}

function fetchViaHttpProxyBuffer(targetUrl, proxyUrl, headers, timeoutMs, redirectsLeft = 3, method = 'GET', bodyBuf = null) {
  return new Promise((resolve, reject) => {
    let u;
    let p;
    try {
      u = new URL(targetUrl);
      p = new URL(proxyUrl);
    } catch (e) {
      reject(e);
      return;
    }
    let settled = false;
    let activeSock = null;
    let activeReq = null;
    const finish = (err, val) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (activeReq) { try { activeReq.destroy(); } catch { /* ignore */ } }
      if (activeSock) { try { activeSock.destroy(); } catch { /* ignore */ } }
      if (err) reject(err);
      else resolve(val);
    };
    const timer = setTimeout(() => {
      const te = new Error(`Proxy request timed out after ${timeoutMs}ms for ${targetUrl}`);
      te.code = 'ETIMEDOUT';
      finish(te);
    }, timeoutMs);

    const reqHeaders = {
      'Accept-Encoding': 'gzip, deflate, br',
      Connection: 'close',
      ...(bodyBuf ? { 'Content-Length': String(bodyBuf.length) } : {}),
      ...headers,
    };

    const handleResponse = (res) => {
      const st = res.statusCode || 0;
      const loc = res.headers?.location;
      if ([301, 302, 303, 307, 308].includes(st) && loc && redirectsLeft > 0) {
        res.resume();
        const nextUrl = new URL(loc, targetUrl).toString();
        const nextMethod = st === 303 ? 'GET' : method;
        const nextBody = st === 303 ? null : bodyBuf;
        clearTimeout(timer);
        settled = true;
        if (activeSock) { try { activeSock.destroy(); } catch { /* ignore */ } }
        fetchViaHttpProxyBuffer(nextUrl, proxyUrl, headers, timeoutMs, redirectsLeft - 1, nextMethod, nextBody)
          .then(resolve, reject);
        return;
      }
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => {
        if (st < 200 || st >= 300) {
          const se = new Error(`HTTP ${st} for ${targetUrl}`);
          se.status = st;
          finish(se);
          return;
        }
        const raw = Buffer.concat(chunks);
        finish(null, decompressHttpBody(raw, res.headers?.['content-encoding']));
      });
      res.on('error', (e) => finish(e));
    };

    if (u.protocol === 'http:') {
      const req = http.request(
        {
          host: p.hostname,
          port: Number(p.port) || 8080,
          method,
          path: targetUrl,
          headers: { Host: u.host, ...reqHeaders },
        },
        handleResponse
      );
      activeReq = req;
      req.on('error', (e) => {
        e.proxyConnectError = true;
        finish(e);
      });
      if (bodyBuf) req.write(bodyBuf);
      req.end();
      return;
    }

    const connectReq = http.request({
      host: p.hostname,
      port: Number(p.port) || 8080,
      method: 'CONNECT',
      path: `${u.hostname}:${u.port || 443}`,
      headers: { Host: `${u.hostname}:${u.port || 443}` },
    });
    activeReq = connectReq;
    connectReq.on('connect', (res, socket) => {
      activeSock = socket;
      if (res.statusCode !== 200) {
        const ce = new Error(`Proxy CONNECT HTTP ${res.statusCode}`);
        ce.proxyConnectError = true;
        finish(ce);
        return;
      }
      const tlsSock = tls.connect(
        { socket, servername: u.hostname },
        () => {
          const hreq = https.request(
            {
              hostname: u.hostname,
              port: u.port || 443,
              path: u.pathname + u.search,
              method,
              headers: { Host: u.host, ...reqHeaders },
              createConnection: () => tlsSock,
              agent: false,
            },
            handleResponse
          );
          activeReq = hreq;
          hreq.on('error', (e) => finish(e));
          if (bodyBuf) hreq.write(bodyBuf);
          hreq.end();
        }
      );
      activeSock = tlsSock;
      tlsSock.on('error', (e) => finish(e));
    });
    connectReq.on('error', (e) => {
      e.proxyConnectError = true;
      finish(e);
    });
    connectReq.end();
  });
}

async function fetchDirectBuffer(url, reqHeaders, timeoutMs, method = 'GET', bodyBuf = null) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      method,
      headers: reqHeaders,
      body: bodyBuf || undefined,
      signal: ctrl.signal,
    });
    if (!res.ok) {
      const statusErr = new Error(`HTTP ${res.status} for ${url}`);
      statusErr.status = res.status;
      throw statusErr;
    }
    return Buffer.from(await res.arrayBuffer());
  } finally {
    clearTimeout(timer);
  }
}

async function fetchText(
  url,
  { method = 'GET', body = null, headers = {}, encoding = 'utf8', timeoutMs = 6500, retries = 2 } = {}
) {
  const effMethod = String(method || 'GET').toUpperCase();
  const bodyBuf =
    body === null || body === undefined
      ? null
      : Buffer.isBuffer(body)
        ? body
        : Buffer.from(String(body), 'utf8');
  let lastErr = null;
  for (let attempt = 0; attempt <= retries; attempt++) {
    if (attempt > 0) {
      await sleepMs(75 * attempt);
    }
    try {
      const reqHeaders =
        attempt > 0
          ? { 'User-Agent': UA, Connection: 'close', ...headers }
          : { 'User-Agent': UA, ...headers };
      const proxyUrl = getEffectiveProxyForUrl(url);
      let buf;
      if (proxyUrl) {
        try {
          buf = await fetchViaHttpProxyBuffer(url, proxyUrl, reqHeaders, timeoutMs, 3, effMethod, bodyBuf);
        } catch (pErr) {
          // Disable local proxy when the local proxy port itself is not listening (`ECONNREFUSED`),
          // or fail over directly for this request if the proxy tunnel failed/timed out.
          if (pErr?.code === 'ECONNREFUSED') {
            _proxyCooldownUntil = Date.now() + 5000;
            refreshSystemProxyAsync();
            buf = await fetchDirectBuffer(url, reqHeaders, timeoutMs, effMethod, bodyBuf);
          } else if (pErr?.proxyConnectError || pErr?.code === 'ETIMEDOUT') {
            buf = await fetchDirectBuffer(url, reqHeaders, timeoutMs, effMethod, bodyBuf);
          } else {
            throw pErr;
          }
        }
      } else {
        buf = await fetchDirectBuffer(url, reqHeaders, timeoutMs, effMethod, bodyBuf);
      }
      if (encoding === 'gb18030' || encoding === 'gbk') {
        return GB_DECODER.decode(buf);
      }
      return buf.toString('utf8');
    } catch (err) {
      lastErr = err;
      const st = err?.status;
      if (st && st >= 400 && st < 500 && st !== 408 && st !== 429) {
        break;
      }
    }
  }
  throw lastErr || new Error(`Fetch failed for ${url}`);
}

async function fetchEmJsonWithMirror(url, opts = {}) {
  const isClist = url.includes('/api/qt/clist/get');
  const isTrends = url.includes('/api/qt/stock/trends2/');
  const isPush2His =
    url.includes('://push2his.eastmoney.com/') || url.includes('://82.push2his.eastmoney.com/');
  const isKlineHis = isPush2His && url.includes('/api/qt/stock/kline/get');
  const isPush2Host =
    url.includes('://push2.eastmoney.com/') || url.includes('://82.push2.eastmoney.com/');
  const isPush2 = isPush2His || isPush2Host;
  if (isClist && Date.now() < clistCooldownUntil) {
    throw new Error('clist circuit-breaker active');
  }
  if (isKlineHis && Date.now() < klineHisCooldownUntil) {
    throw new Error('push2his kline circuit-breaker active');
  }
  if (isPush2Host && !isTrends && Date.now() < push2CooldownUntil) {
    throw new Error('push2 circuit-breaker active');
  }
  const effOpts = isPush2
    ? { timeoutMs: isPush2His ? 1500 : 1300, ...opts, retries: 0 }
    : opts;
  try {
    return JSON.parse(await fetchText(url, { headers: EM_HEADERS, ...effOpts }));
  } catch (err) {
    const mirrorUrl = url
      .replace('://push2.eastmoney.com/', '://82.push2.eastmoney.com/')
      .replace('://push2his.eastmoney.com/', '://82.push2his.eastmoney.com/');
    if (mirrorUrl !== url) {
      try {
        return JSON.parse(await fetchText(mirrorUrl, { headers: EM_HEADERS, ...effOpts }));
      } catch (err2) {
        if (isClist) clistCooldownUntil = Date.now() + 30000;
        if (isKlineHis) klineHisCooldownUntil = Date.now() + 45000;
        if (isPush2Host && !isTrends && !err2?.status) push2CooldownUntil = Date.now() + 25000;
        throw err2;
      }
    }
    if (isClist) clistCooldownUntil = Date.now() + 30000;
    if (isKlineHis) klineHisCooldownUntil = Date.now() + 45000;
    if (isPush2Host && !isTrends && !err?.status) push2CooldownUntil = Date.now() + 25000;
    throw err;
  }
}


export const emSecidCache = new Map();
export {
  UA, SINA_HEADERS, EM_HEADERS, SHFE_HEADERS, GB_DECODER,
  memCache, lastGoodCache, industryBoardCodeMap, sinaBoardCodeMap, sinaBoardNameByCode,
  cacheGet, lastGoodSet, lastGoodGet, cacheSet, dedupeInflight,
  ensureDir, readJsonSafe, writeJsonAtomic,
  toNum, roundN, nowStamp, sleepMs, fetchText, fetchEmJsonWithMirror,
};
