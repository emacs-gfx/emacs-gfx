// HTTP fetch, scoped Eastmoney circuit-breaker, in-memory TTL/LKG cache & atomic JSON utilities.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';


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

async function fetchText(url, { headers = {}, encoding = 'utf8', timeoutMs = 6500, retries = 2 } = {}) {
  let lastErr = null;
  for (let attempt = 0; attempt <= retries; attempt++) {
    if (attempt > 0) {
      await sleepMs(75 * attempt);
    }
    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), timeoutMs);
    try {
      const reqHeaders =
        attempt > 0
          ? { 'User-Agent': UA, Connection: 'close', ...headers }
          : { 'User-Agent': UA, ...headers };
      const res = await fetch(url, { headers: reqHeaders, signal: ctrl.signal });
      if (!res.ok) {
        const statusErr = new Error(`HTTP ${res.status} for ${url}`);
        statusErr.status = res.status;
        throw statusErr;
      }
      const buf = Buffer.from(await res.arrayBuffer());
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
    } finally {
      clearTimeout(timer);
    }
  }
  throw lastErr || new Error(`Fetch failed for ${url}`);
}

async function fetchEmJsonWithMirror(url, opts = {}) {
  const isClist = url.includes('/api/qt/clist/get');
  const isPush2His =
    url.includes('://push2his.eastmoney.com/') || url.includes('://82.push2his.eastmoney.com/');
  const isKlineHis = isPush2His && url.includes('/api/qt/stock/kline/get');
  const isPush2 =
    isPush2His ||
    url.includes('://push2.eastmoney.com/') ||
    url.includes('://82.push2.eastmoney.com/');
  if (isClist && Date.now() < clistCooldownUntil) {
    throw new Error('clist circuit-breaker active');
  }
  if (isKlineHis && Date.now() < klineHisCooldownUntil) {
    throw new Error('push2his kline circuit-breaker active');
  }
  const effOpts = isPush2
    ? { timeoutMs: isPush2His ? 2200 : 2400, ...opts, retries: 0 }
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
        throw err2;
      }
    }
    if (isClist) clistCooldownUntil = Date.now() + 30000;
    if (isKlineHis) klineHisCooldownUntil = Date.now() + 45000;
    throw err;
  }
}


export const emSecidCache = new Map();
export {
  UA, SINA_HEADERS, EM_HEADERS, SHFE_HEADERS, GB_DECODER,
  memCache, lastGoodCache, industryBoardCodeMap, sinaBoardCodeMap, sinaBoardNameByCode,
  cacheGet, lastGoodSet, lastGoodGet, cacheSet,
  ensureDir, readJsonSafe, writeJsonAtomic,
  toNum, roundN, nowStamp, sleepMs, fetchText, fetchEmJsonWithMirror,
};
