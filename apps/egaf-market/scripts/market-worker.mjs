#!/usr/bin/env node
// Self-contained Keep-Alive NDJSON worker for `egaf-market' (zero npm dependencies).
// Covers:
// 1. Multi-market real-time quotes, symbol search & K-lines:
//    - CN A-shares, ETFs & indices (Sina HQ + Sina KLine + qfq/raw)
//    - CN domestic & global futures (Sina InnerFutures / GlobalFutures)
//    - HK indices & equities (Tencent qt.gtimg / ifzq qfqday, or LongPort OpenAPI)
//    - US equities, ETFs & macro indicators (Yahoo Finance v8 chart, or LongPort OpenAPI)
// 2. Market breadth & industry sector heatmap (Eastmoney ulist + Sina newSinaHy fallback).
// 3. Full-coverage Options T-quote chains with implied volatility (IV) & analytical Greeks:
//    - SSE/SZSE ETF Options (`510050` 50ETF, `510300` 300ETF, `510500` 500ETF, `588000` 科创50)
//      via Sina StockOptionService + `CON_OP_*` & `CON_SO_*` live Greeks
//    - CFFEX Index Options (`io` 沪深300, `mo` 中证1000, `ho` 上证50) via Sina OptionService + Black-76
//    - SHFE/INE Commodity Options (`au`, `ag`, `cu`, `al`, `rb`, `sc`, `fu`) via SHFE daily JSON + Black-76
//    - US/HK Equity & ETF Options (`AAPL`, `NVDA`, `TSLA`, `SPY`, `QQQ`, etc.) via Yahoo Cookie+Crumb v7
//      + Black-Scholes Greeks (and LongPort OpenAPI option chain when configured)
// 4. Dual-mode Portfolio, Conditional Plan Ledger & LongPort OpenAPI HMAC-SHA256 Broker Bridge,
//    with optional initial seed import from `EGAF_MARKET_SEED_DIR' when configured.

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createInterface } from 'node:readline';

const UA =
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';
const SINA_HEADERS = { 'User-Agent': UA, Referer: 'https://finance.sina.com.cn/' };
const EM_HEADERS = { 'User-Agent': UA, Referer: 'https://quote.eastmoney.com/' };
const SHFE_HEADERS = { 'User-Agent': UA, Referer: 'https://www.shfe.com.cn/' };
const GB_DECODER = new TextDecoder('gb18030');

let defaultStateDir = path.join(os.homedir(), '.emacs.d', 'egaf-market');
for (let i = 2; i < process.argv.length; i++) {
  if (process.argv[i] === '--state-dir' && process.argv[i + 1]) {
    defaultStateDir = process.argv[++i];
  }
}

// ------------------------------------------------------------------ Persistence & Cache

const memCache = new Map();
const lastGoodCache = new Map();
const industryBoardCodeMap = new Map();
const sinaBoardCodeMap = new Map();
const sinaBoardNameByCode = new Map();
let push2CooldownUntil = 0;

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
  const isPush2 =
    url.includes('://push2.eastmoney.com/') || url.includes('://82.push2.eastmoney.com/');
  if (isPush2 && Date.now() < push2CooldownUntil) {
    throw new Error('push2 circuit-breaker active');
  }
  const effOpts = isPush2
    ? { timeoutMs: 2400, ...opts, retries: 0 }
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
        if (isPush2) push2CooldownUntil = Date.now() + 30000;
        throw err2;
      }
    }
    if (isPush2) push2CooldownUntil = Date.now() + 30000;
    throw err;
  }
}

// ------------------------------------------------------------------ Symbol Normalization

const CN_ALIASES = {
  上证指数: 'sh000001', 上证: 'sh000001', 深证成指: 'sz399001', 创业板指: 'sz399006',
  沪深300: 'sh000300', 中证500: 'sh000905', 中证1000: 'sh000852', 科创50: 'sh000688',
  上证50: 'sh000016', 北证50: 'bj899050',
  '50ETF': 'sh510050', '300ETF': 'sh510300', '500ETF': 'sh510500', 科创50ETF: 'sh588000',
  茅台: 'sh600519', 贵州茅台: 'sh600519', 宁德: 'sz300750', 宁德时代: 'sz300750',
  比亚迪: 'sz002594', 招商银行: 'sh600036', 五粮液: 'sz000858', 中国平安: 'sh601318',
  中芯国际: 'sh688981', 东方财富: 'sz300059', 寒武纪: 'sh688256', 赛力斯: 'sh601127',
};

const HK_ALIASES = {
  恒生指数: 'hkHSI', 恒指: 'hkHSI', HSI: 'hkHSI',
  恒生科技: 'hkHSTECH', 恒科: 'hkHSTECH', HSTECH: 'hkHSTECH',
  国企指数: 'hkHSCEI', HSCEI: 'hkHSCEI',
  腾讯: 'hk00700', 腾讯控股: 'hk00700', 阿里: 'hk09988', 阿里巴巴: 'hk09988',
  美团: 'hk03690', 小米: 'hk01810', 小米集团: 'hk01810', 中海油: 'hk00883',
  比亚迪股份: 'hk01211', 港交所: 'hk00388',
};

const US_ALIASES = {
  纳指: 'yh_^IXIC', 纳斯达克: 'yh_^IXIC', IXIC: 'yh_^IXIC',
  标普: 'yh_^GSPC', 标普500: 'yh_^GSPC', SPX: 'yh_^GSPC',
  道指: 'yh_^DJI', 道琼斯: 'yh_^DJI', DJI: 'yh_^DJI',
  十年美债: 'yh_^TNX', 美债10Y: 'yh_^TNX', TNX: 'yh_^TNX',
  美元指数: 'yh_DX-Y.NYB', DXY: 'yh_DX-Y.NYB',
  离岸人民币: 'yh_USDCNH=X', USDCNH: 'yh_USDCNH=X',
  英伟达: 'yh_NVDA', 苹果: 'yh_AAPL', 微软: 'yh_MSFT', 特斯拉: 'yh_TSLA',
  谷歌: 'yh_GOOGL', 亚马逊: 'yh_AMZN', 博通: 'yh_AVGO', 台积电: 'yh_TSM',
};

const GLOBAL_FUT_ALIASES = {
  纽约黄金: 'hf_GC', COMEX黄金: 'hf_GC', GC: 'hf_GC',
  纽约白银: 'hf_SI', COMEX白银: 'hf_SI', SI: 'hf_SI',
  WTI原油: 'hf_CL', 美原油: 'hf_CL', CL: 'hf_CL',
  布伦特原油: 'hf_OIL', 布油: 'hf_OIL', OIL: 'hf_OIL',
  美铜: 'hf_HG', 伦铜: 'hf_CAD',
};

const CN_FUT_ALIASES = {
  沪深300股指: 'IF0', 上证50股指: 'IH0', 中证500股指: 'IC0', 中证1000股指: 'IM0',
  十年期国债: 'T0', 三十年期国债: 'TL0',
  沪金: 'AU0', 沪银: 'AG0', 沪铜: 'CU0', 沪铝: 'AL0', 螺纹钢: 'RB0',
  原油: 'SC0', 燃油: 'FU0', 铁矿石: 'I0', 甲醇: 'MA0', 纯碱: 'SA0', 豆粕: 'M0', 碳酸锂: 'LC0',
};

const CFFEX_NAMES = {
  IF: '沪深300股指', IH: '上证50股指', IC: '中证500股指', IM: '中证1000股指',
  T: '十年期国债', TF: '五年期国债', TS: '两年期国债', TL: '三十年期国债',
};

const YAHOO_NAMES = {
  '^IXIC': '纳斯达克', '^GSPC': '标普500', '^DJI': '道琼斯',
  '^TNX': '十年美债', 'DX-Y.NYB': '美元指数', 'USDCNH=X': '离岸人民币',
  NVDA: '英伟达', AAPL: '苹果', MSFT: '微软', TSLA: '特斯拉',
  SPY: '标普500ETF', QQQ: '纳指100ETF', GOOGL: '谷歌', AMZN: '亚马逊', META: 'Meta',
};

const FUT_MULTIPLIERS = {
  IH: 300, IF: 300, IC: 200, IM: 200, T: 10000, TF: 10000, TL: 10000, TS: 20000,
  AU: 1000, AG: 15, CU: 5, AL: 5, ZN: 5, PB: 5, NI: 1, SN: 1, AO: 20,
  RB: 10, HC: 10, I: 100, J: 100, JM: 60, FU: 10, BU: 10, RU: 10, SC: 1000,
  MA: 10, TA: 5, FG: 20, SA: 20, SR: 10, CF: 5, M: 10, Y: 10, P: 10, LC: 1, SI: 5,
};

const suggestNameCache = new Map();

function normalizeSync(rawInput) {
  let raw = String(rawInput || '').trim();
  if (!raw) return '';
  const eqIdx = raw.indexOf('=');
  if (eqIdx > 0 && !raw.includes('=X') && !raw.includes('=F')) {
    raw = raw.slice(0, eqIdx).trim();
  }
  if (CN_ALIASES[raw]) return CN_ALIASES[raw];
  const up = raw.toUpperCase();
  if (CN_ALIASES[up]) return CN_ALIASES[up];
  if (HK_ALIASES[raw]) return HK_ALIASES[raw];
  if (HK_ALIASES[up]) return HK_ALIASES[up];
  if (US_ALIASES[raw]) return US_ALIASES[raw];
  if (US_ALIASES[up]) return US_ALIASES[up];
  if (GLOBAL_FUT_ALIASES[raw]) return GLOBAL_FUT_ALIASES[raw];
  if (GLOBAL_FUT_ALIASES[up]) return GLOBAL_FUT_ALIASES[up];
  if (CN_FUT_ALIASES[raw]) return `nf_${CN_FUT_ALIASES[raw]}`;
  if (CN_FUT_ALIASES[up]) return `nf_${CN_FUT_ALIASES[up]}`;

  const lo = raw.toLowerCase();
  if (/^(sh|sz|bj)\d{6}$/.test(lo)) return lo;
  if (/^s_(sh|sz|bj)\d{6}$/.test(lo)) return lo.slice(2);
  if (/^\d{6}$/.test(raw)) {
    if (/^(920|4|8)/.test(raw)) return `bj${raw}`;
    if (/^(6|900|5)/.test(raw)) return `sh${raw}`;
    return `sz${raw}`;
  }
  if (/^\d{5}$/.test(raw)) return `hk${raw}`;
  if (/^(\d{1,5})\.HK$/i.test(raw)) {
    return `hk${raw.split('.')[0].padStart(5, '0')}`;
  }
  if (/^(\d{6})\.(SH|SS)$/i.test(raw)) return `sh${raw.slice(0, 6)}`;
  if (/^(\d{6})\.SZ$/i.test(raw)) return `sz${raw.slice(0, 6)}`;
  if (/^(\d{6})\.BJ$/i.test(raw)) return `bj${raw.slice(0, 6)}`;
  if (lo.startsWith('hk')) {
    const rest = raw.slice(2).trim();
    if (/^\d{1,5}$/.test(rest)) return `hk${rest.padStart(5, '0')}`;
    return `hk${rest.toUpperCase()}`;
  }
  if (lo.startsWith('nf_')) return `nf_${raw.slice(3).trim().toUpperCase()}`;
  if (lo.startsWith('hf_')) return `hf_${raw.slice(3).trim().toUpperCase()}`;
  if (lo.startsWith('yh_')) return `yh_${raw.slice(3).trim()}`;
  if (/^[A-Za-z]{1,2}\d{3,4}$/.test(raw)) return `nf_${up}`;
  if (/^([A-Z]{1,5})\.US$/i.test(raw)) return `yh_${raw.split('.')[0].toUpperCase()}`;
  if (raw.startsWith('^') && /^\^[A-Z0-9._-]{2,9}$/.test(up)) return `yh_${up}`;
  return '';
}

function mapEastmoneySuggestRow(it) {
  if (!it || !it.Code) return null;
  const code = String(it.Code).trim();
  const name = String(it.Name || code).trim();
  const cls = String(it.Classify || '');
  const mkt = String(it.MarketType || '');
  const st = String(it.SecurityTypeName || '');
  const jys = String(it.JYS || '');

  if (['OTCFUND', 'Bond', 'Option', 'NEEQ', 'XETR', 'LSE', 'KRX'].includes(cls)) return null;
  if (st.includes('债券') || st.includes('期权') || st.includes('三板')) return null;

  if (code === '899050') {
    return { symbol: 'bj899050', name, market: 'CN-IDX', type_label: '指数' };
  }
  if (st === '京A' || (cls === 'AStock' && /^(920|8|4)\d{5}$/.test(code))) {
    return { symbol: `bj${code}`, name, market: 'CN', type_label: '北A' };
  }
  if (mkt === '1' && /^\d{6}$/.test(code)) {
    if (cls === 'Index' || st === '指数') {
      return { symbol: `sh${code}`, name, market: 'CN-IDX', type_label: '沪指' };
    }
    if (cls === 'AStock' || cls === 'Fund' || jys === '9') {
      const lbl = cls === 'Fund' ? 'ETF' : code.startsWith('688') ? '科创' : '沪A';
      return { symbol: `sh${code}`, name, market: 'CN', type_label: lbl };
    }
  }
  if (mkt === '2' && /^\d{6}$/.test(code)) {
    if (cls === 'Index' || st === '指数') {
      return { symbol: `sz${code}`, name, market: 'CN-IDX', type_label: '深指' };
    }
    if (cls === 'AStock' || cls === 'Fund' || jys === '10') {
      const lbl = cls === 'Fund' ? 'ETF' : code.startsWith('30') ? '创业' : '深A';
      return { symbol: `sz${code}`, name, market: 'CN', type_label: lbl };
    }
  }
  if (cls === 'HK' || (mkt === '5' && /^\d{1,5}$/.test(code))) {
    return { symbol: `hk${code.padStart(5, '0')}`, name, market: 'HK', type_label: '港股' };
  }
  if (cls === 'UniversalIndex' && mkt === '5') {
    return { symbol: `hk${code.toUpperCase()}`, name, market: 'HK', type_label: '港指' };
  }
  if (cls === 'UsStock' || mkt === '7') {
    return { symbol: `yh_${code.toUpperCase()}`, name, market: 'US', type_label: '美股' };
  }
  return null;
}

async function searchSymbols(query) {
  const q = String(query || '').trim();
  if (!q) return [];
  const ckey = `search:${q.toLowerCase()}`;
  const cached = cacheGet(ckey, 30000);
  if (cached) return cached;

  const out = [];
  const seen = new Set();
  const pushHit = (item) => {
    if (item && item.symbol && !seen.has(item.symbol)) {
      seen.add(item.symbol);
      out.push(item);
    }
  };

  const direct = normalizeSync(q);
  if (direct) {
    pushHit({ symbol: direct, name: q, market: marketTagOf(direct), type_label: marketTagOf(direct) });
  }

  await Promise.all([
    (async () => {
      try {
        const emUrl = `https://searchadapter.eastmoney.com/api/suggest/get?input=${encodeURIComponent(q)}&type=14&token=D43BF722C8E33BDC906FB84D85E326E8&count=16`;
        const json = JSON.parse(await fetchText(emUrl, { headers: EM_HEADERS, timeoutMs: 5000 }));
        for (const it of json?.QuotationCodeTable?.Data || []) {
          pushHit(mapEastmoneySuggestRow(it));
        }
      } catch { /* fallback to Sina */ }
    })(),
    (async () => {
      try {
        const url = `https://suggest3.sinajs.cn/suggest/type=11,22,23,31,41&key=${encodeURIComponent(q)}`;
        const txt = await fetchText(url, { headers: SINA_HEADERS, encoding: 'gb18030', timeoutMs: 5000 });
        const m = txt.match(/="([^"]*)"/);
        if (m && m[1]) {
          for (const item of m[1].split(';')) {
            const f = item.split(',');
            if (f.length < 5) continue;
            const tp = f[1];
            const code = f[2];
            const full = f[3];
            const name = f[4];
            let sym = '';
            let lbl = '';
            if (tp === '11' || tp === '22' || tp === '23') {
              sym = /^(sh|sz|bj)\d{6}$/i.test(full) ? full.toLowerCase() : normalizeSync(code);
              lbl = tp === '11' ? 'A股' : 'ETF';
            } else if (tp === '31') {
              sym = `hk${String(code).padStart(5, '0')}`;
              lbl = '港股';
            } else if (tp === '41') {
              sym = `yh_${String(code).toUpperCase()}`;
              lbl = '美股';
            }
            if (sym) {
              pushHit({ symbol: sym, name: name || sym, market: marketTagOf(sym), type_label: lbl });
            }
          }
        }
      } catch { /* ignore */ }
    })(),
  ]);

  if (/^[A-Za-z]{1,5}$/.test(q)) {
    const usCand = `yh_${q.toUpperCase()}`;
    pushHit({ symbol: usCand, name: q.toUpperCase(), market: 'US', type_label: '美股' });
  }

  return cacheSet(ckey, out.slice(0, 16));
}

async function searchWithLiveQuotes(stateDir, query) {
  const q = String(query || '').trim();
  const watchSet = new Set(loadWatchlist(stateDir));
  let candidates;
  if (!q) {
    const seeds = [...watchSet].slice(0, 12);
    candidates = seeds.map((s) => ({ symbol: s, name: s, market: marketTagOf(s), type_label: marketTagOf(s) }));
  } else {
    candidates = (await searchSymbols(q)).slice(0, 12);
  }
  const syms = candidates.map((c) => c.symbol);
  const qmap = syms.length ? await fetchQuotesMap(syms) : {};
  return candidates
    .map((c) => {
      const live = qmap[c.symbol];
      return {
        symbol: c.symbol,
        name: live?.name && live.name !== c.symbol ? live.name : c.name,
        market: live?.market || c.market || marketTagOf(c.symbol),
        type_label: c.type_label || live?.market || marketTagOf(c.symbol),
        last: live?.last ?? null,
        change: live?.change ?? null,
        change_pct: live?.change_pct ?? null,
        in_watchlist: watchSet.has(c.symbol),
      };
    })
    .filter((c) => !q || c.last !== null || !c.symbol.startsWith('yh_'));
}

async function resolveSymbol(rawInput) {
  const sync = normalizeSync(rawInput);
  if (sync) return sync;
  const key = String(rawInput || '').trim();
  if (!key) throw new Error('标的代码不能为空');
  if (suggestNameCache.has(key)) return suggestNameCache.get(key);
  const hits = await searchSymbols(key);
  if (!hits.length) throw new Error(`无法识别标的: ${key}`);
  suggestNameCache.set(key, hits[0].symbol);
  return hits[0].symbol;
}

function marketTagOf(sym) {
  if (sym.startsWith('sh000') || sym.startsWith('sz399') || sym.startsWith('bj899')) return 'CN-IDX';
  if (sym.startsWith('sh') || sym.startsWith('sz') || sym.startsWith('bj')) return 'CN';
  if (sym.startsWith('hk')) return 'HK';
  if (sym.startsWith('yh_')) return 'US';
  if (sym.startsWith('nf_') || sym.startsWith('hf_')) return 'FUT';
  if (sym.startsWith('op_')) return 'OPT';
  return 'MKT';
}

function inferMultiplier(sym, custom = null) {
  if (Number.isFinite(custom) && custom > 0) return Number(custom);
  if (sym.startsWith('nf_')) {
    const m = sym.slice(3).match(/^[A-Z]+/i);
    if (m && FUT_MULTIPLIERS[m[0].toUpperCase()]) {
      return FUT_MULTIPLIERS[m[0].toUpperCase()];
    }
  }
  if (sym.startsWith('op_')) {
    if (/^op_(io|mo|ho)/i.test(sym)) return 100;
    if (/^op_\d{8}/i.test(sym)) return 10000;
    return 100;
  }
  return 1;
}

// ------------------------------------------------------------------ Multi-Market Quotes

function parseSinaRow(sym, f) {
  if (sym.startsWith('hf_')) {
    const last = toNum(f[0]);
    const prev = toNum(f[7]);
    const valid = last && prev;
    return {
      symbol: sym,
      name: f[13] || sym.slice(3),
      market: 'FUT',
      last,
      prev_close: prev,
      open: toNum(f[8]),
      high: toNum(f[4]),
      low: toNum(f[5]),
      change: valid ? roundN(last - prev, 4) : null,
      change_pct: valid ? roundN(((last - prev) / prev) * 100, 2) : null,
      volume: toNum(f[14], 0),
      amount: null,
      bid: toNum(f[2]),
      ask: toNum(f[3]),
      time: f[6] || '',
    };
  }
  if (sym.startsWith('nf_')) {
    if (toNum(f[0]) !== null) {
      const contract = sym.slice(3).toUpperCase();
      const pm = contract.match(/^[A-Z]+/);
      const prod = pm ? CFFEX_NAMES[pm[0]] || pm[0] : contract;
      const tail = pm ? contract.slice(pm[0].length) : '';
      const last = toNum(f[3]);
      const prev = toNum(f[14]) || toNum(f[13]);
      const valid = last && prev;
      return {
        symbol: sym,
        name: `${prod}${tail}`,
        market: 'FUT',
        last,
        prev_close: prev,
        open: toNum(f[0]),
        high: toNum(f[1]),
        low: toNum(f[2]),
        change: valid ? roundN(last - prev, 4) : null,
        change_pct: valid ? roundN(((last - prev) / prev) * 100, 2) : null,
        volume: toNum(f[4], 0),
        amount: null,
        bid: toNum(f[16]),
        ask: toNum(f[26]),
        time: f[37] || '',
      };
    }
    const last = toNum(f[8]);
    const prev = toNum(f[10]);
    const valid = last && prev;
    return {
      symbol: sym,
      name: f[0] || sym.slice(3),
      market: 'FUT',
      last,
      prev_close: prev,
      open: toNum(f[2]),
      high: toNum(f[3]),
      low: toNum(f[4]),
      change: valid ? roundN(last - prev, 4) : null,
      change_pct: valid ? roundN(((last - prev) / prev) * 100, 2) : null,
      volume: toNum(f[14], 0),
      amount: null,
      bid: toNum(f[6]),
      ask: toNum(f[7]),
      time: f[1] || '',
    };
  }
  const prev = toNum(f[2]);
  const last = toNum(f[3]) || prev;
  const valid = last && prev;
  let vol = toNum(f[8], 0);
  if (sym.startsWith('sh000') && vol) vol *= 100;
  return {
    symbol: sym,
    name: f[0] || sym,
    market: marketTagOf(sym),
    last,
    prev_close: prev,
    open: toNum(f[1]),
    high: toNum(f[4]),
    low: toNum(f[5]),
    change: valid ? roundN(last - prev, 4) : 0,
    change_pct: valid ? roundN(((last - prev) / prev) * 100, 2) : 0,
    volume: vol,
    amount: toNum(f[9], 0),
    bid: toNum(f[6]),
    ask: toNum(f[7]),
    time: f[31] || '',
  };
}

async function fetchSinaBatch(symbols) {
  if (!symbols.length) return {};
  const url = `https://hq.sinajs.cn/list=${symbols.join(',')}`;
  const txt = await fetchText(url, { headers: SINA_HEADERS, encoding: 'gb18030' });
  const out = {};
  const re = /var hq_str_([^=]+)="([^"]*)";/g;
  let m;
  while ((m = re.exec(txt)) !== null) {
    const sym = m[1].trim();
    const body = m[2];
    if (!body) continue;
    out[sym] = parseSinaRow(sym, body.split(','));
  }
  return out;
}

async function fetchTencentHkBatch(symbols) {
  if (!symbols.length) return {};
  const url = `https://qt.gtimg.cn/q=${symbols.join(',')}`;
  const txt = await fetchText(url, { encoding: 'gb18030' });
  const out = {};
  for (const rawLine of txt.split(';')) {
    const line = rawLine.trim();
    if (!line.startsWith('v_')) continue;
    const eq = line.indexOf('=');
    if (eq < 0) continue;
    const sym = line.slice(2, eq).trim();
    const body = line.slice(eq + 1).trim().replace(/^"|"$/g, '');
    const f = body.split('~');
    if (f.length < 35) continue;
    out[sym] = {
      symbol: sym,
      name: f[1] || sym,
      market: 'HK',
      last: toNum(f[3]),
      prev_close: toNum(f[4]),
      open: toNum(f[5]),
      high: toNum(f[33]),
      low: toNum(f[34]),
      change: toNum(f[31], 0),
      change_pct: toNum(f[32], 0),
      volume: toNum(f[6], 0),
      amount: toNum(f[37]) ? toNum(f[37]) * 10000 : null,
      bid: toNum(f[9]),
      ask: toNum(f[19]),
      pe: toNum(f[39]),
      mcap_yi: toNum(f[45]),
      time: (f[30] || '').split(' ')[1] || '',
    };
  }
  return out;
}

async function fetchYahooSingle(sym) {
  const yh = sym.startsWith('yh_') ? sym.slice(3) : sym;
  const url = `https://query1.finance.yahoo.com/v8/finance/chart/${encodeURIComponent(yh)}?range=5d&interval=1d`;
  const txt = await fetchText(url);
  const payload = JSON.parse(txt);
  const res = payload?.chart?.result?.[0];
  if (!res) throw new Error(`Yahoo no data for ${yh}`);
  const meta = res.meta || {};
  const q = res.indicators?.quote?.[0] || {};
  const ts = res.timestamp || [];
  const closes = q.close || [];
  const valid = [];
  for (let i = 0; i < ts.length; i++) {
    const c = toNum(closes[i]);
    if (c !== null) valid.push({ idx: i, close: c });
  }
  const last = toNum(meta.regularMarketPrice) ?? (valid.length ? valid[valid.length - 1].close : null);
  let prev = toNum(meta.previousClose);
  if (prev === null && valid.length >= 2) prev = valid[valid.length - 2].close;
  if (prev === null) prev = toNum(meta.chartPreviousClose);
  const lastIdx = valid.length ? valid[valid.length - 1].idx : -1;
  const validChg = last !== null && prev !== null && prev !== 0;
  return {
    symbol: sym,
    name: YAHOO_NAMES[yh] || meta.shortName || yh,
    market: 'US',
    last,
    prev_close: prev,
    open: lastIdx >= 0 ? toNum(q.open?.[lastIdx]) : null,
    high: lastIdx >= 0 ? toNum(q.high?.[lastIdx]) : null,
    low: lastIdx >= 0 ? toNum(q.low?.[lastIdx]) : null,
    change: validChg ? roundN(last - prev, 4) : 0,
    change_pct: validChg ? roundN(((last - prev) / prev) * 100, 2) : 0,
    volume: lastIdx >= 0 ? toNum(q.volume?.[lastIdx], 0) : 0,
    amount: null,
    time: '',
  };
}

async function fetchTencentUsBatch(symbols) {
  if (!symbols.length) return {};
  const mapToUs = new Map();
  const qList = [];
  for (const sym of symbols) {
    const raw = sym.startsWith('yh_') ? sym.slice(3) : sym;
    let tc = '';
    if (raw === '^IXIC') tc = 'usIXIC';
    else if (raw === '^GSPC') tc = 'usINX';
    else if (raw === '^DJI') tc = 'usDJI';
    else if (/^[A-Z.]{1,8}$/.test(raw)) tc = `us${raw.replace('-', '.')}`;
    if (tc) {
      mapToUs.set(tc, sym);
      qList.push(tc);
    }
  }
  if (!qList.length) return {};
  const txt = await fetchText(`https://qt.gtimg.cn/q=${qList.join(',')}`, { encoding: 'gb18030' });
  const out = {};
  for (const rawLine of txt.split(';')) {
    const line = rawLine.trim();
    if (!line.startsWith('v_')) continue;
    const eq = line.indexOf('=');
    if (eq < 0) continue;
    const key = line.slice(2, eq).trim();
    const sym = mapToUs.get(key);
    if (!sym) continue;
    const body = line.slice(eq + 1).trim().replace(/^"|"$/g, '');
    const f = body.split('~');
    if (f.length < 35 || toNum(f[3]) === null) continue;
    const rawTicker = sym.startsWith('yh_') ? sym.slice(3) : sym;
    out[sym] = {
      symbol: sym,
      us_full: f[2] || rawTicker,
      name: YAHOO_NAMES[rawTicker] || f[1] || rawTicker,
      market: 'US',
      last: toNum(f[3]),
      prev_close: toNum(f[4]),
      open: toNum(f[5]),
      high: toNum(f[33]),
      low: toNum(f[34]),
      change: toNum(f[31], 0),
      change_pct: toNum(f[32], 0),
      volume: toNum(f[6], 0),
      amount: toNum(f[37]),
      bid: toNum(f[9]),
      ask: toNum(f[19]),
      pe: toNum(f[39]),
      mcap_yi: toNum(f[45]),
      time: (f[30] || '').split(' ')[1] || '',
    };
  }
  return out;
}

async function fetchSinaFxQuote(sym) {
  if (sym !== 'yh_USDCNH=X') return null;
  const txt = await fetchText('https://hq.sinajs.cn/list=fx_susdcnh', {
    headers: SINA_HEADERS,
    encoding: 'gb18030',
  });
  const m = txt.match(/="([^"]+)"/);
  if (!m) return null;
  const f = m[1].split(',');
  const last = toNum(f[1]);
  const prev = toNum(f[3]);
  if (!last) return null;
  return {
    symbol: sym,
    name: '离岸人民币',
    market: 'FX',
    last,
    prev_close: prev,
    open: toNum(f[5]),
    high: toNum(f[6]),
    low: toNum(f[7]),
    change: prev ? roundN(last - prev, 4) : 0,
    change_pct: prev ? roundN(((last - prev) / prev) * 100, 2) : 0,
    volume: 0,
    amount: null,
    time: f[0] || '',
  };
}

async function fetchQuotesMap(rawSymbols) {
  const normList = [];
  for (const s of rawSymbols || []) {
    try {
      const n = await resolveSymbol(s);
      if (n && !normList.includes(n)) normList.push(n);
    } catch {
      // skip invalid symbol
    }
  }
  const out = {};
  const needSina = [];
  const needHk = [];
  const needUs = [];
  for (const sym of normList) {
    const hit = cacheGet(`q:${sym}`, 2800);
    if (hit) {
      out[sym] = hit;
      continue;
    }
    if (sym.startsWith('hk')) needHk.push(sym);
    else if (sym.startsWith('yh_')) needUs.push(sym);
    else if (!sym.startsWith('op_')) needSina.push(sym);
  }

  await Promise.all([
    (async () => {
      if (!needSina.length) return;
      try {
        const map = await fetchSinaBatch(needSina);
        for (const [k, v] of Object.entries(map)) out[k] = cacheSet(`q:${k}`, v);
      } catch { /* ignore partial failure */ }
    })(),
    (async () => {
      if (!needHk.length) return;
      try {
        const map = await fetchTencentHkBatch(needHk);
        for (const [k, v] of Object.entries(map)) out[k] = cacheSet(`q:${k}`, v);
      } catch { /* ignore partial failure */ }
    })(),
    (async () => {
      if (!needUs.length) return;
      try {
        if (needUs.includes('yh_USDCNH=X')) {
          const fx = await fetchSinaFxQuote('yh_USDCNH=X');
          if (fx) out['yh_USDCNH=X'] = cacheSet('q:yh_USDCNH=X', fx);
        }
        const remUs = needUs.filter((s) => !out[s]);
        if (remUs.length) {
          const usMap = await fetchTencentUsBatch(remUs);
          for (const [k, v] of Object.entries(usMap)) out[k] = cacheSet(`q:${k}`, v);
        }
      } catch { /* fallback to yahoo below */ }
      const stillMissing = needUs.filter((s) => !out[s]);
      await Promise.all(
        stillMissing.map(async (sym) => {
          try {
            out[sym] = cacheSet(`q:${sym}`, await fetchYahooSingle(sym));
          } catch { /* ignore */ }
        })
      );
    })(),
  ]);
  for (const sym of normList) {
    if (!out[sym]) {
      const stale = lastGoodGet(`q:${sym}`);
      if (stale) out[sym] = stale;
    }
  }
  return out;
}

// ------------------------------------------------------------------ Eastmoney SecID, K-Lines, Intraday & Indicators

const emSecidCache = new Map();

async function resolveEmSecid(sym) {
  if (!sym) return null;
  if (emSecidCache.has(sym)) return emSecidCache.get(sym);
  let secid = null;
  if (/^sh\d{6}$/.test(sym)) secid = `1.${sym.slice(2)}`;
  else if (/^(sz|bj)\d{6}$/.test(sym)) secid = `0.${sym.slice(2)}`;
  else if (/^hk\d{5}$/.test(sym)) secid = `116.${sym.slice(2)}`;
  else if (sym === 'hkHSTECH') secid = '124.HSTECH';
  else if (sym === 'hkHSI') secid = '100.HSI';
  else if (sym === 'hkHSCEI') secid = '100.HSCEI';
  else if (sym.startsWith('yh_')) {
    const raw = sym.slice(3).toUpperCase();
    if (raw === '^IXIC') secid = '100.NDX';
    else if (raw === '^GSPC') secid = '100.SPX';
    else if (raw === '^DJI') secid = '100.DJIA';
    else if (/^[A-Z.]{1,8}$/.test(raw)) {
      const probes = ['105', '106', '107'].map(async (mkt) => {
        try {
          const id = `${mkt}.${raw}`;
          const u = `https://push2.eastmoney.com/api/qt/stock/get?fltt=2&invt=2&secid=${id}&fields=f43,f57,f58`;
          const d = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 3500 }));
          if (d?.data && d.data.f43 !== undefined && d.data.f43 !== '-') return id;
        } catch { /* try next */ }
        return null;
      });
      const res = await Promise.all(probes);
      secid = res.find(Boolean) || null;
    }
  }
  if (secid) emSecidCache.set(sym, secid);
  return secid;
}

function normalizePeriodCode(periodOrScale) {
  const s = String(periodOrScale ?? '1D').trim();
  const map = {
    '1': '1d', '1d': '1d', 'intraday': '1d',
    '2': '5d', '5d': '5d',
    '5': '5m', '5m': '5m',
    '15': '15m', '15m': '15m',
    '30': '30m', '30m': '30m',
    '60': '60m', '60m': '60m',
    '240': '1D', '1D': '1D', 'day': '1D',
    '1200': '1W', '1W': '1W', 'week': '1W',
    '7200': '1M', '1M': '1M', 'month': '1M',
    '21600': '1Q', '1Q': '1Q', 'quarter': '1Q',
  };
  return map[s] || '1D';
}

function computeMA(vals, period) {
  const out = new Array(vals.length).fill(null);
  let sum = 0;
  for (let i = 0; i < vals.length; i++) {
    const v = toNum(vals[i], 0);
    sum += v;
    if (i >= period) sum -= toNum(vals[i - period], 0);
    if (i >= period - 1) out[i] = roundN(sum / period, 4);
  }
  return out;
}

function computeEMA(vals, period) {
  const out = new Array(vals.length).fill(null);
  if (!vals.length) return out;
  const k = 2.0 / (period + 1.0);
  let ema = toNum(vals[0], 0);
  out[0] = roundN(ema, 4);
  for (let i = 1; i < vals.length; i++) {
    const v = toNum(vals[i], ema);
    ema = v * k + ema * (1.0 - k);
    out[i] = roundN(ema, 4);
  }
  return out;
}

function enrichTechnicalIndicators(bars) {
  if (!Array.isArray(bars) || !bars.length) return bars;
  const closes = bars.map((b) => toNum(b.close, 0));
  const vols = bars.map((b) => toNum(b.volume, 0));
  const ma5 = computeMA(closes, 5);
  const ma10 = computeMA(closes, 10);
  const ma20 = computeMA(closes, 20);
  const ma60 = computeMA(closes, 60);
  const ema50 = computeEMA(closes, 50);
  const volMa5 = computeMA(vols, 5);
  const volMa10 = computeMA(vols, 10);

  // MACD (12, 26, 9)
  let e12 = closes[0] || 0;
  let e26 = closes[0] || 0;
  let dea = 0;
  for (let i = 0; i < bars.length; i++) {
    const c = closes[i];
    if (i > 0) {
      e12 = (2 * c + 11 * e12) / 13;
      e26 = (2 * c + 25 * e26) / 27;
    }
    const dif = e12 - e26;
    dea = i === 0 ? dif : (2 * dif + 8 * dea) / 10;
    const hist = 2 * (dif - dea);
    bars[i].ma5 = ma5[i];
    bars[i].ma10 = ma10[i];
    bars[i].ma20 = ma20[i];
    bars[i].ma60 = ma60[i];
    bars[i].ema12 = roundN(e12, 4);
    bars[i].ema26 = roundN(e26, 4);
    bars[i].ema50 = ema50[i];
    bars[i].vol_ma5 = volMa5[i];
    bars[i].vol_ma10 = volMa10[i];
    bars[i].macd_dif = roundN(dif, 4);
    bars[i].macd_dea = roundN(dea, 4);
    bars[i].macd_hist = roundN(hist, 4);
  }

  // BOLL (20, 2)
  for (let i = 0; i < bars.length; i++) {
    if (i >= 19 && ma20[i] !== null) {
      const mid = ma20[i];
      let sq = 0;
      for (let j = i - 19; j <= i; j++) {
        const d = closes[j] - mid;
        sq += d * d;
      }
      const sd = Math.sqrt(sq / 20);
      bars[i].boll_mid = roundN(mid, 4);
      bars[i].boll_up = roundN(mid + 2 * sd, 4);
      bars[i].boll_dn = roundN(mid - 2 * sd, 4);
    } else {
      bars[i].boll_mid = null;
      bars[i].boll_up = null;
      bars[i].boll_dn = null;
    }
  }

  // KDJ (9, 3, 3)
  let kVal = 50.0;
  let dVal = 50.0;
  for (let i = 0; i < bars.length; i++) {
    const s = Math.max(0, i - 8);
    let hh = -Infinity;
    let ll = Infinity;
    for (let j = s; j <= i; j++) {
      const hi = toNum(bars[j].high, closes[j]);
      const lo = toNum(bars[j].low, closes[j]);
      if (hi > hh) hh = hi;
      if (lo < ll) ll = lo;
    }
    const rsv = hh > ll ? ((closes[i] - ll) / (hh - ll)) * 100.0 : 50.0;
    kVal = (2.0 * kVal + rsv) / 3.0;
    dVal = (2.0 * dVal + kVal) / 3.0;
    const jVal = 3.0 * kVal - 2.0 * dVal;
    bars[i].kdj_k = roundN(kVal, 2);
    bars[i].kdj_d = roundN(dVal, 2);
    bars[i].kdj_j = roundN(jVal, 2);
  }

  // Wilder RSI (6, 12, 24)
  for (const [n, key] of [[6, 'rsi6'], [12, 'rsi12'], [24, 'rsi24']]) {
    let avgGain = 0;
    let avgLoss = 0;
    bars[0][key] = null;
    for (let i = 1; i < bars.length; i++) {
      const diff = closes[i] - closes[i - 1];
      const gain = diff > 0 ? diff : 0;
      const loss = diff < 0 ? -diff : 0;
      if (i <= n) {
        avgGain += gain / n;
        avgLoss += loss / n;
        bars[i][key] = i === n ? roundN(avgLoss === 0 ? 100 : 100 - 100 / (1 + avgGain / avgLoss), 2) : null;
      } else {
        avgGain = (avgGain * (n - 1) + gain) / n;
        avgLoss = (avgLoss * (n - 1) + loss) / n;
        bars[i][key] = roundN(avgLoss === 0 ? 100 : 100 - 100 / (1 + avgGain / avgLoss), 2);
      }
    }
  }
  return bars;
}

function aggregateDailyBars(dailyBars, period) {
  if (!dailyBars.length || (period !== '1W' && period !== '1M' && period !== '1Q')) return dailyBars;
  const groups = [];
  let curKey = null;
  let cur = null;
  for (const b of dailyBars) {
    const ds = String(b.day || '').slice(0, 10);
    const dt = new Date(`${ds}T00:00:00Z`);
    let key = ds.slice(0, 7);
    if (period === '1W' && !Number.isNaN(dt.getTime())) {
      const dayNum = (dt.getUTCDay() + 6) % 7;
      const mon = new Date(dt.getTime() - dayNum * 86400000);
      key = mon.toISOString().slice(0, 10);
    } else if (period === '1Q') {
      const m = Number(ds.slice(5, 7)) || 1;
      key = `${ds.slice(0, 4)}-Q${Math.floor((m - 1) / 3) + 1}`;
    }
    if (key !== curKey) {
      if (cur) groups.push(cur);
      curKey = key;
      cur = { ...b };
    } else {
      cur.day = b.day;
      cur.high = Math.max(toNum(cur.high, b.close), toNum(b.high, b.close));
      cur.low = Math.min(toNum(cur.low, b.close), toNum(b.low, b.close));
      cur.close = b.close;
      cur.volume = toNum(cur.volume, 0) + toNum(b.volume, 0);
      if (b.amount != null) cur.amount = toNum(cur.amount, 0) + toNum(b.amount, 0);
    }
  }
  if (cur) groups.push(cur);
  return groups;
}

async function fetchF5Snapshot(sym, baseQuote = null) {
  const ckey = `f5:${sym}`;
  const cached = cacheGet(ckey, 2800);
  if (cached) return cached;

  const asks = [];
  const bids = [];
  const out = {
    symbol: sym,
    asks,
    bids,
    weibi: null,
    weicha: null,
    outer_vol: null,
    inner_vol: null,
    vol_ratio: null,
    turnover_pct: null,
    amplitude_pct: null,
    limit_up: null,
    limit_down: null,
    avg_price: null,
    total_cap: null,
    float_cap: null,
    pe_ttm: null,
    pe_dyn: null,
    pb: null,
    roe: null,
    revenue: null,
    rev_yoy: null,
    profit_yoy: null,
    gross_margin: null,
    net_margin: null,
    debt_ratio: null,
    industry: '',
    region: '',
    main_inflow: null,
    super_inflow: null,
    large_inflow: null,
    med_inflow: null,
    small_inflow: null,
    ticks: [],
  };

  const secid = await resolveEmSecid(sym);
  const tCode =
    /^(sh|sz|bj)\d{6}$/.test(sym) || /^hk\d{5}$/.test(sym)
      ? sym
      : sym.startsWith('yh_') && !sym.includes('^') && !sym.includes('=')
        ? `us${sym.slice(3).toUpperCase()}`
        : null;

  await Promise.all([
    (async () => {
      if (!tCode) return;
      try {
        const txt = await fetchText(`https://qt.gtimg.cn/q=${tCode}`, { encoding: 'gbk', timeoutMs: 3500 });
        const m = txt.match(/="([^"]*)"/);
        const f = m ? m[1].split('~') : [];
        if (f.length > 35) {
          let bidSum = 0;
          let askSum = 0;
          for (let lv = 1; lv <= 5; lv++) {
            const bp = toNum(f[7 + lv * 2]);
            const bv = toNum(f[8 + lv * 2], 0);
            const ap = toNum(f[17 + lv * 2]);
            const av = toNum(f[18 + lv * 2], 0);
            if (bp && bp > 0) {
              bids.push({ level: lv, price: bp, vol: bv });
              bidSum += bv;
            }
            if (ap && ap > 0) {
              asks.push({ level: lv, price: ap, vol: av });
              askSum += av;
            }
          }
          asks.sort((a, b) => b.level - a.level);
          if (bidSum + askSum > 0) {
            out.weicha = roundN(bidSum - askSum, 0);
            out.weibi = roundN(((bidSum - askSum) / (bidSum + askSum)) * 100, 2);
          }
          out.outer_vol = toNum(f[7]);
          out.inner_vol = toNum(f[8]);
          if (f.length > 46) {
            out.turnover_pct = toNum(f[38]) ?? out.turnover_pct;
            out.pe_ttm = toNum(f[39]) ?? out.pe_ttm;
            out.amplitude_pct = toNum(f[43]) ?? out.amplitude_pct;
            if (f[44]) out.float_cap = roundN(toNum(f[44], 0) * 1e8, 0);
            if (f[45]) out.total_cap = roundN(toNum(f[45], 0) * 1e8, 0);
            out.pb = toNum(f[46]) ?? out.pb;
          }
          if (/^(sh|sz|bj)\d{6}$/.test(sym)) {
            out.limit_up = toNum(f[47]);
            out.limit_down = toNum(f[48]);
            out.vol_ratio = toNum(f[49]);
          }
        }
      } catch { /* optional */ }
    })(),
    (async () => {
      if (!secid) return;
      try {
        const fields =
          'f43,f44,f45,f46,f47,f48,f49,f50,f51,f52,f57,f58,f60,f71,f84,f85,f92,f116,f117,f127,f128,f137,f140,f143,f146,f149,f161,f162,f163,f164,f167,f168,f169,f170,f171,f173,f183,f184,f185,f186,f187,f188,f191,f192';
        const d = (
          await fetchEmJsonWithMirror(
            `https://push2.eastmoney.com/api/qt/stock/get?fltt=2&invt=2&secid=${secid}&fields=${fields}`,
            { timeoutMs: 4500 }
          )
        )?.data;
        if (d) {
          const v = (x) => (x === '-' || x === undefined || x === null ? null : toNum(x));
          out.avg_price = v(d.f71) ?? out.avg_price;
          out.vol_ratio = v(d.f50) ?? out.vol_ratio;
          out.limit_up = v(d.f51) ?? out.limit_up;
          out.limit_down = v(d.f52) ?? out.limit_down;
          out.outer_vol = v(d.f49) ?? out.outer_vol;
          out.inner_vol = v(d.f161) ?? out.inner_vol;
          out.total_cap = v(d.f116) ?? out.total_cap;
          out.float_cap = v(d.f117) ?? out.float_cap;
          out.pe_dyn = v(d.f162) ?? out.pe_dyn;
          out.pe_ttm = v(d.f164) ?? v(d.f162) ?? out.pe_ttm;
          out.pb = v(d.f167) ?? out.pb;
          out.turnover_pct = v(d.f168) ?? out.turnover_pct;
          out.amplitude_pct = v(d.f171) ?? out.amplitude_pct;
          out.roe = v(d.f173) ?? out.roe;
          out.revenue = v(d.f183) ?? out.revenue;
          out.rev_yoy = v(d.f184) ?? out.rev_yoy;
          out.profit_yoy = v(d.f185) ?? out.profit_yoy;
          out.gross_margin = v(d.f186) ?? out.gross_margin;
          out.net_margin = v(d.f187) ?? out.net_margin;
          out.debt_ratio = v(d.f188) ?? out.debt_ratio;
          if (out.weibi === null) out.weibi = v(d.f191);
          if (out.weicha === null) out.weicha = v(d.f192);
          if (d.f127 && d.f127 !== '-') out.industry = String(d.f127);
          if (d.f128 && d.f128 !== '-') out.region = String(d.f128);
          out.main_inflow = v(d.f137);
          out.super_inflow = v(d.f140);
          out.large_inflow = v(d.f143);
          out.med_inflow = v(d.f146);
          out.small_inflow = v(d.f149);
        }
      } catch { /* optional */ }
    })(),
    (async () => {
      if (!secid) return;
      try {
        const d = (
          await fetchEmJsonWithMirror(
            `https://push2.eastmoney.com/api/qt/stock/details/get?secid=${secid}&fields1=f1,f2,f3,f4&fields2=f51,f52,f53,f54,f55&pos=-22`,
            { timeoutMs: 4200 }
          )
        )?.data;
        if (Array.isArray(d?.details)) {
          out.ticks = d.details
            .slice(-20)
            .reverse()
            .map((s) => {
              const p = String(s).split(',');
              const bs = Number(p[4]);
              return {
                time: p[0] || '',
                price: toNum(p[1]),
                vol: toNum(p[2], 0),
                dir: bs === 2 ? 'B' : bs === 1 ? 'S' : 'N',
              };
            });
        }
      } catch { /* optional */ }
      if (!out.ticks.length && tCode && /^(sh|sz|bj)\d{6}$/.test(sym)) {
        try {
          const mx = JSON.parse(
            await fetchText(
              `https://web.ifzq.gtimg.cn/appstock/app/dealinfo/getMingxiV2?code=${encodeURIComponent(tCode)}&limit=18&direction=1`,
              { timeoutMs: 3200, retries: 1 }
            )
          );
          const arr = mx?.data?.data;
          if (Array.isArray(arr) && arr.length) {
            out.ticks = arr.map((row) => {
              const p = String(row).split('/');
              return {
                time: p[1] || '',
                price: toNum(p[2]),
                vol: toNum(p[4], 0),
                dir: p[6] === 'B' || p[6] === 'S' ? p[6] : 'N',
              };
            });
          }
        } catch { /* optional */ }
      }
    })(),
  ]);

  if (out.industry) {
    out.industry_code = industryBoardCodeMap.get(out.industry) || '';
  }
  const prevF5 = lastGoodGet(ckey);
  if (prevF5) {
    if (!asks.length && prevF5.asks?.length) out.asks = prevF5.asks;
    if (!bids.length && prevF5.bids?.length) out.bids = prevF5.bids;
    if (!out.ticks.length && prevF5.ticks?.length) out.ticks = prevF5.ticks;
    if (!out.industry && prevF5.industry) {
      out.industry = prevF5.industry;
      out.industry_code = prevF5.industry_code || industryBoardCodeMap.get(out.industry) || '';
    }
    if (out.pe_ttm === null && prevF5.pe_ttm !== null) out.pe_ttm = prevF5.pe_ttm;
    if (out.total_cap === null && prevF5.total_cap !== null) out.total_cap = prevF5.total_cap;
  }
  if (!out.asks.length && baseQuote?.ask) out.asks.push({ level: 1, price: baseQuote.ask, vol: 0 });
  if (!out.bids.length && baseQuote?.bid) out.bids.push({ level: 1, price: baseQuote.bid, vol: 0 });
  return cacheSet(ckey, out);
}

function toTencentKlineCode(sym) {
  if (/^(sh|sz|bj)\d{6}$/.test(sym)) return sym;
  if (/^hk\d{5}$/.test(sym)) return sym;
  if (sym === 'hkHSI') return 'hkHSI';
  if (sym === 'hkHSTECH') return 'hkHSTECH';
  if (sym === 'hkHSCEI') return 'hkHSCEI';
  if (sym.startsWith('yh_')) {
    const raw = sym.slice(3).toUpperCase();
    if (raw === '^IXIC') return 'usIXIC';
    if (raw === '^GSPC') return 'usINX';
    if (raw === '^DJI') return 'usDJI';
    if (/^[A-Z]{1,6}$/.test(raw)) return `us${raw}`;
  }
  return null;
}

async function fetchTencentIntradayFallback(sym, ndays = 1) {
  const tCode = toTencentKlineCode(sym);
  if (!tCode) return null;
  const endpoint =
    ndays > 1
      ? `https://web.ifzq.gtimg.cn/appstock/app/day/query?code=${encodeURIComponent(tCode)}`
      : `https://web.ifzq.gtimg.cn/appstock/app/minute/query?code=${encodeURIComponent(tCode)}`;
  const json = JSON.parse(await fetchText(endpoint, { timeoutMs: 5500 }));
  const node = json?.data?.[tCode];
  const qtRow = node?.qt?.[tCode];
  let prevClose = Array.isArray(qtRow) ? toNum(qtRow[4]) : null;
  const bars = [];
  if (ndays > 1) {
    const daysArr = Array.isArray(node?.data) ? node.data.slice().reverse() : [];
    for (const dItem of daysArr) {
      const dateStr = String(dItem?.date || '');
      const mmdd = dateStr.length === 8 ? `${dateStr.slice(4, 6)}-${dateStr.slice(6, 8)}` : dateStr;
      if (prevClose === null && dItem?.prec) prevClose = toNum(dItem.prec);
      let prevVol = 0;
      let cumAmt = 0;
      let cumVol = 0;
      for (const row of dItem?.data || []) {
        const p = String(row).split(' ');
        const hhmm = p[0] ? `${p[0].slice(0, 2)}:${p[0].slice(2, 4)}` : '';
        const px = toNum(p[1]);
        const cVol = toNum(p[2], 0);
        const cAmt = toNum(p[3], 0);
        if (px === null) continue;
        const dVol = Math.max(0, cVol - prevVol);
        prevVol = cVol;
        cumVol += dVol;
        cumAmt = cAmt > 0 ? cAmt : cumAmt + px * dVol;
        bars.push({
          day: mmdd ? `${mmdd} ${hhmm}` : hhmm,
          open: px,
          close: px,
          high: px,
          low: px,
          volume: dVol,
          amount: cAmt,
          avg: cumVol > 0 && cAmt > 0 ? roundN(cAmt / (cumVol * 100), 4) || px : px,
        });
      }
    }
  } else {
    const list = node?.data?.data || [];
    let prevVol = 0;
    for (const row of list) {
      const p = String(row).split(' ');
      const hhmm = p[0] ? `${p[0].slice(0, 2)}:${p[0].slice(2, 4)}` : '';
      const px = toNum(p[1]);
      const cVol = toNum(p[2], 0);
      const cAmt = toNum(p[3], 0);
      if (px === null) continue;
      const dVol = Math.max(0, cVol - prevVol);
      prevVol = cVol;
      const avgPx =
        cVol > 0 && cAmt > 0
          ? tCode.startsWith('sh') || tCode.startsWith('sz') || tCode.startsWith('bj')
            ? cAmt / (cVol * 100)
            : cAmt / cVol
          : px;
      bars.push({
        day: hhmm,
        open: px,
        close: px,
        high: px,
        low: px,
        volume: dVol,
        amount: cAmt,
        avg: avgPx > px * 0.5 && avgPx < px * 1.5 ? roundN(avgPx, 4) : px,
      });
    }
  }
  return bars.length ? { bars, prevClose } : null;
}

async function fetchTencentCandleFallback(sym, pcode, adjMode, fetchLim) {
  let tCode = toTencentKlineCode(sym);
  if (!tCode) return [];
  if (tCode.startsWith('us') && !tCode.includes('.') && !['usIXIC', 'usINX', 'usDJI'].includes(tCode)) {
    try {
      const qm = await fetchTencentUsBatch([sym]);
      if (qm[sym]?.us_full) tCode = `us${qm[sym].us_full}`;
    } catch { /* keep bare code */ }
  }
  const pMap = { '1D': 'day', '1W': 'week', '1M': 'month', '1Q': 'month' };
  const tPer = pMap[pcode];
  if (!tPer) return [];
  const fq =
    adjMode === 'none' || tCode.startsWith('sh000') || tCode.startsWith('sz399') || tCode.startsWith('hkHS')
      ? ''
      : adjMode === 'hfq'
        ? 'hfq'
        : 'qfq';
  const lim = pcode === '1Q' ? Math.min(2000, fetchLim * 3) : Math.min(2000, fetchLim);
  const u = `https://web.ifzq.gtimg.cn/appstock/app/fqkline/get?param=${encodeURIComponent(tCode)},${tPer},,,${lim},${fq}`;
  const json = JSON.parse(await fetchText(u, { timeoutMs: 6000 }));
  const node = json?.data?.[tCode];
  const arr = node?.[`${fq}${tPer}`] || node?.[tPer] || [];
  let rawBars = arr
    .map((r) => ({
      day: String(r[0] || '').slice(0, 10),
      open: toNum(r[1]),
      close: toNum(r[2]),
      high: toNum(r[3]),
      low: toNum(r[4]),
      volume: toNum(r[5], 0),
    }))
    .filter((b) => b.close !== null);
  if (pcode === '1Q' && rawBars.length) {
    rawBars = aggregateDailyBars(rawBars, '1Q');
  }
  return rawBars;
}

async function fetchKline(rawSymbol, { period, scale = 240, days = 360, adj = 'qfq', include_f5 = true, state_dir } = {}) {
  const sym = await resolveSymbol(rawSymbol);
  const effStateDir = state_dir || defaultStateDir;
  const pcode = normalizePeriodCode(period ?? scale);
  const adjMode = ['qfq', 'hfq', 'none'].includes(String(adj)) ? String(adj) : 'qfq';
  const lim = Math.min(2000, Math.max(60, Number(days) || 360));
  const storeLim = Math.max(360, lim);
  const ckey = `k2:${sym}:${pcode}:${adjMode}`;
  const cached = cacheGet(ckey, pcode === '1d' || pcode === '5d' ? 4000 : 12000);
  if (
    cached &&
    Array.isArray(cached.bars) &&
    (cached.bars.length >= lim || cached.exhausted || pcode === '1d' || pcode === '5d')
  ) {
    if (include_f5 && !cached.f5) {
      cached.f5 = await fetchF5Snapshot(sym, cached.quote);
    }
    cached.drawings = loadSymbolDrawings(effStateDir, sym);
    cached.note_dates = scanSymbolOrgNoteDates(effStateDir, sym);
    return cached;
  }

  const secid = await resolveEmSecid(sym);
  let mode = pcode === '1d' || pcode === '5d' ? 'intraday' : 'candle';
  let bars = [];
  let prevClose = null;

  if (mode === 'intraday') {
    const ndays = pcode === '5d' ? 5 : 1;
    if (secid) {
      try {
        const u = `https://push2.eastmoney.com/api/qt/stock/trends2/get?secid=${secid}&fields1=f1,f2,f3,f4,f5,f6,f7,f8,f9,f10,f11,f12,f13&fields2=f51,f52,f53,f54,f55,f56,f57,f58&ndays=${ndays}&iscr=0`;
        const d = (await fetchEmJsonWithMirror(u, { timeoutMs: 5500 }))?.data;
        prevClose = toNum(d?.preClose);
        if (Array.isArray(d?.trends) && d.trends.length) {
          bars = d.trends.map((line) => {
            const p = String(line).split(',');
            const close = toNum(p[2]);
            return {
              day: ndays === 1 ? String(p[0]).slice(11, 16) : String(p[0]).slice(5, 16),
              full_time: p[0],
              open: toNum(p[1], close),
              close,
              high: toNum(p[3], close),
              low: toNum(p[4], close),
              volume: toNum(p[5], 0),
              amount: toNum(p[6], 0),
              avg: toNum(p[7], close),
            };
          });
        }
      } catch { /* fail over to Tencent minute API below */ }
    }
    if (!bars.length) {
      try {
        const tcIntra = await fetchTencentIntradayFallback(sym, ndays);
        if (tcIntra?.bars?.length) {
          bars = tcIntra.bars;
          if (prevClose === null) prevClose = tcIntra.prevClose;
        }
      } catch { /* fall back to 5m candle below */ }
    }
    if (!bars.length) mode = 'candle';
  }

  const kltMap = { '5m': 5, '15m': 15, '30m': 30, '60m': 60, '1D': 101, '1W': 102, '1M': 103, '1Q': 104 };
  const fqtMap = { none: 0, qfq: 1, hfq: 2 };
  if (mode === 'candle' && secid && kltMap[pcode]) {
    try {
      const fetchLim = storeLim + 65;
      const u = `https://push2his.eastmoney.com/api/qt/stock/kline/get?secid=${secid}&fields1=f1,f2,f3,f4,f5,f6&fields2=f51,f52,f53,f54,f55,f56,f57,f58,f59,f60,f61&klt=${kltMap[pcode]}&fqt=${fqtMap[adjMode] ?? 1}&end=20500101&lmt=${fetchLim}`;
      const d = (await fetchEmJsonWithMirror(u, { timeoutMs: 6500 }))?.data;
      if (Array.isArray(d?.klines) && d.klines.length) {
        const rawBars = d.klines
          .map((line) => {
            const p = String(line).split(',');
            return {
              day: pcode.endsWith('m') ? String(p[0]).slice(5, 16) : String(p[0]).slice(0, 10),
              open: toNum(p[1]),
              close: toNum(p[2]),
              high: toNum(p[3]),
              low: toNum(p[4]),
              volume: toNum(p[5], 0),
              amount: toNum(p[6], 0),
              amplitude: toNum(p[7]),
              change_pct: toNum(p[8]),
              change: toNum(p[9]),
              turnover: toNum(p[10]),
            };
          })
          .filter((b) => b.close !== null);
        enrichTechnicalIndicators(rawBars);
        bars = rawBars.slice(-storeLim);
      }
    } catch { /* fail over to Tencent / Sina / Yahoo below */ }
  }

  if (!bars.length && mode === 'candle' && ['1D', '1W', '1M', '1Q'].includes(pcode)) {
    try {
      const tcBars = await fetchTencentCandleFallback(sym, pcode, adjMode, storeLim + 65);
      if (tcBars.length) {
        enrichTechnicalIndicators(tcBars);
        bars = tcBars.slice(-storeLim);
      }
    } catch { /* fall through to Sina / Yahoo */ }
  }

  if (!bars.length) {
    mode = 'candle';
    const isAgg = pcode === '1W' || pcode === '1M' || pcode === '1Q';
    const scMap = { '1d': 5, '5d': 15, '5m': 5, '15m': 15, '30m': 30, '60m': 60 };
    const sc = scMap[pcode] || 240;
    const fetchLim = isAgg ? 800 : storeLim + 65;
    let rawBars = [];
    try {
      if (sym.startsWith('nf_')) {
        const fut = sym.slice(3);
        if (sc === 240) {
          const url = `https://stock2.finance.sina.com.cn/futures/api/jsonp.php/var%20_${fut}=/InnerFuturesNewService.getDailyKLine?symbol=${fut}`;
          const txt = await fetchText(url, { headers: SINA_HEADERS });
          const l = txt.indexOf('[');
          const r = txt.lastIndexOf(']');
          if (l >= 0 && r > l) {
            rawBars = JSON.parse(txt.slice(l, r + 1))
              .slice(-fetchLim)
              .map((x) => ({
                day: x.d,
                open: toNum(x.o),
                high: toNum(x.h),
                low: toNum(x.l),
                close: toNum(x.c),
                volume: toNum(x.v, 0),
              }));
          }
        } else {
          const effSc = [5, 15, 30, 60].includes(sc) ? sc : 15;
          const url = `https://stock2.finance.sina.com.cn/futures/api/jsonp.php/var%20_${fut}_${effSc}/InnerFuturesNewService.getFewMinLine?symbol=${fut}&type=${effSc}`;
          const txt = await fetchText(url, { headers: SINA_HEADERS, encoding: 'gb18030' });
          const l = txt.indexOf('[');
          const r = txt.lastIndexOf(']');
          if (l >= 0 && r > l) {
            rawBars = JSON.parse(txt.slice(l, r + 1))
              .slice(-fetchLim)
              .map((x) => ({
                day: String(x.d || '').slice(5, 16),
                open: toNum(x.o),
                high: toNum(x.h),
                low: toNum(x.l),
                close: toNum(x.c),
                volume: toNum(x.v, 0),
              }));
          }
        }
      } else if (sym.startsWith('yh_') || sym.startsWith('hf_')) {
        const yhMap = { hf_GC: 'GC=F', hf_SI: 'SI=F', hf_CL: 'CL=F', hf_OIL: 'BZ=F', hf_HG: 'HG=F' };
        const yh = sym.startsWith('yh_') ? sym.slice(3) : yhMap[sym] || sym.slice(3);
        const interval = sc === 240 ? '1d' : `${sc}m`;
        const range = sc === 240 ? (isAgg || fetchLim > 520 ? '10y' : '2y') : sc >= 15 ? '1mo' : '5d';
        const url = `https://query1.finance.yahoo.com/v8/finance/chart/${encodeURIComponent(yh)}?range=${range}&interval=${interval}`;
        const payload = JSON.parse(await fetchText(url));
        const res = payload?.chart?.result?.[0];
        if (res) {
          const ts = res.timestamp || [];
          const q = res.indicators?.quote?.[0] || {};
          for (let i = 0; i < ts.length; i++) {
            const o = toNum(q.open?.[i]);
            const h = toNum(q.high?.[i]);
            const l = toNum(q.low?.[i]);
            const c = toNum(q.close?.[i]);
            if (o === null || h === null || l === null || c === null) continue;
            const d = new Date(ts[i] * 1000);
            const dayStr =
              sc === 240
                ? d.toISOString().slice(0, 10)
                : `${d.toISOString().slice(5, 10)} ${d.toISOString().slice(11, 16)}`;
            rawBars.push({ day: dayStr, open: o, high: h, low: l, close: c, volume: toNum(q.volume?.[i], 0) });
          }
        }
      } else {
        const effSc = [5, 15, 30, 60, 240].includes(sc) ? sc : 240;
        const url = `https://quotes.sina.cn/cn/api/json_v2.php/CN_MarketDataService.getKLineData?symbol=${sym}&scale=${effSc}&ma=no&datalen=${fetchLim}`;
        const arr = JSON.parse(await fetchText(url, { headers: SINA_HEADERS })) || [];
        rawBars = arr
          .map((r) => ({
            day: effSc === 240 ? String(r.day).slice(0, 10) : String(r.day).slice(5, 16),
            open: toNum(r.open),
            high: toNum(r.high),
            low: toNum(r.low),
            close: toNum(r.close),
            volume: toNum(r.volume, 0),
          }))
          .filter((b) => b.close !== null);
      }
      if (isAgg) rawBars = aggregateDailyBars(rawBars, pcode);
      enrichTechnicalIndicators(rawBars);
      bars = rawBars.slice(-storeLim);
    } catch { /* fall through to lastGoodCache below */ }
  }

  const [qmap, f5] = await Promise.all([
    fetchQuotesMap([sym]),
    include_f5 ? fetchF5Snapshot(sym) : Promise.resolve(null),
  ]);
  const quote = qmap[sym] || { symbol: sym, name: sym, market: marketTagOf(sym) };
  if (prevClose === null) prevClose = toNum(quote.prev_close);

  if (!bars.length) {
    const stale = lastGoodGet(ckey);
    if (stale?.bars?.length) {
      return {
        ...stale,
        quote: quote?.last ? quote : stale.quote,
        f5: f5 || stale.f5,
        stale: true,
      };
    }
    if (quote?.last) {
      const px = quote.last;
      bars = [
        {
          day: new Date().toISOString().slice(0, 10),
          open: toNum(quote.open, px),
          high: toNum(quote.high, px),
          low: toNum(quote.low, px),
          close: px,
          volume: toNum(quote.volume, 0),
          amount: toNum(quote.amount, 0),
          ma5: px,
          ma10: px,
          ma20: px,
        },
      ];
    }
  }

  return cacheSet(ckey, {
    symbol: sym,
    name: quote.name || sym,
    period: pcode,
    adj: adjMode,
    mode,
    prev_close: prevClose,
    exhausted: mode === 'candle' && bars.length > 0 && bars.length < storeLim - 25,
    bars,
    quote,
    f5,
    drawings: loadSymbolDrawings(effStateDir, sym),
    note_dates: scanSymbolOrgNoteDates(effStateDir, sym),
  });
}

// ------------------------------------------------------------------ Eastmoney Boards, Screener & F9 Research

const CONCEPT_NOISE_RE =
  /(?:^(?:昨日涨停|昨日连板|昨日触板|百元股|低价股|微盘股|融资融券|转融券|沪股通|深股通|HS300|上证50_|上证180_|中证500|深成500|央视50_|标准普尔|富时罗素|MSCI中国|机构重仓|基金重仓|QFII重仓|社保重仓|证金持股|茅指数|宁组合|破净股|AB股|AH股|B股|ST股|权重股|价值股|红利股|红利破净|券商金股|历史新高|GDR)|(?:大盘|中盘|小盘)(?:价值|成长)|风格$|做市商)/;

function cleanBoardName(raw) {
  return String(raw || '').replace(/\s*(?:[ⅠⅡⅢⅣ]+|III|II)\s*$/u, '').trim();
}

function formatShareChange(raw) {
  const s = String(raw ?? '').trim();
  if (!s || s === '不变' || s === '新进') return s || '不变';
  const n = Number(s.replace(/,/g, ''));
  if (!Number.isFinite(n)) return s;
  if (Math.abs(n) < 1) return '不变';
  const sign = n > 0 ? '+' : '';
  if (Math.abs(n) >= 1e8) return `${sign}${(n / 1e8).toFixed(2)}亿`;
  if (Math.abs(n) >= 1e4) return `${sign}${(n / 1e4).toFixed(1)}万`;
  return `${sign}${Math.round(n)}`;
}

async function loadSinaBoardsFallback(kind = 'industry') {
  const isConcept = kind === 'concept';
  const url = isConcept
    ? 'https://money.finance.sina.com.cn/q/view/newFLJK.php?param=class'
    : 'https://vip.stock.finance.sina.com.cn/q/view/newSinaHy.php';
  const txt = await fetchText(url, { headers: SINA_HEADERS, encoding: 'gbk', timeoutMs: 4500 });
  const m = txt.match(/=\s*(\{[\s\S]*\})/);
  if (!m) return [];
  const raw = JSON.parse(m[1]);
  const list = [];
  const seenNames = new Set();
  for (const [code, val] of Object.entries(raw)) {
    const f = String(val).split(',');
    if (f.length < 13) continue;
    const rawName = String(f[1] || '').trim();
    const bname = isConcept ? rawName : cleanBoardName(rawName);
    if (!code || !bname || seenNames.has(bname)) continue;
    if (isConcept && CONCEPT_NOISE_RE.test(bname)) continue;
    const pct = toNum(f[5]);
    if (pct === null) continue;
    seenNames.add(bname);
    sinaBoardCodeMap.set(bname, code);
    if (rawName !== bname) sinaBoardCodeMap.set(rawName, code);
    sinaBoardNameByCode.set(code, bname);
    if (!isConcept && !industryBoardCodeMap.has(bname)) {
      industryBoardCodeMap.set(bname, code);
    }
    const amt = toNum(f[7], 0) / 1e8;
    const leadPct = toNum(f[9], 0);
    const cnt = Math.round(toNum(f[2], 0));
    list.push({
      code,
      name: bname,
      kind,
      change_pct: roundN(pct, 2),
      inflow_yi: 0,
      amount_yi: roundN(Math.max(1.0, amt), 1),
      up_count: pct > 0.15 ? Math.round(cnt * 0.65) : pct < -0.15 ? Math.round(cnt * 0.28) : Math.round(cnt * 0.48),
      down_count: pct > 0.15 ? Math.round(cnt * 0.30) : pct < -0.15 ? Math.round(cnt * 0.67) : Math.round(cnt * 0.47),
      count: cnt,
      leader: f[12] ? `${f[12]} (${leadPct >= 0 ? '+' : ''}${leadPct.toFixed(1)}%)` : '',
      leader_symbol: f[8] ? normalizeSync(f[8]) : '',
    });
  }
  list.sort((a, b) => b.change_pct - a.change_pct);
  return list;
}

async function fetchSectorsAndBreadth(boardKind = 'industry') {
  const kind = boardKind === 'concept' ? 'concept' : 'industry';
  const ckey = `sectors_breadth:${kind}`;
  const cached = cacheGet(ckey, 20000);
  if (cached) return cached;

  let sectors = [];
  let breadth = { up: 0, down: 0, flat: 0, turnover_yi: 0 };
  const fs = kind === 'concept' ? 'm:90+t:3+f:!50' : 'm:90+s:4';
  const pages = kind === 'industry' ? [1, 2] : [1];

  await Promise.all([
    (async () => {
      try {
        const fields = 'f12,f14,f2,f3,f6,f8,f20,f62,f104,f105,f128,f140,f141,f136';
        const pagePayloads = await Promise.all(
          pages.map((pn) =>
            fetchEmJsonWithMirror(
              `https://push2.eastmoney.com/api/qt/clist/get?pn=${pn}&pz=100&po=1&np=1&fltt=2&invt=2&fid=f3&fs=${fs}&fields=${fields}`
            ).catch(() => null)
          )
        );
        const seenCodes = new Set();
        const seenNames = new Set();
        for (const d of pagePayloads) {
          for (const it of d?.data?.diff || []) {
            const pct = toNum(it.f3);
            if (pct === null) continue;
            const bcode = String(it.f12 || '').trim();
            const rawName = String(it.f14 || '').trim();
            const bname = kind === 'industry' ? cleanBoardName(rawName) : rawName;
            if (!bcode || !bname || seenCodes.has(bcode) || seenNames.has(bname)) continue;
            if (kind === 'concept' && CONCEPT_NOISE_RE.test(bname)) continue;
            seenCodes.add(bcode);
            seenNames.add(bname);
            if (kind === 'industry') {
              industryBoardCodeMap.set(bname, bcode);
              if (rawName !== bname) industryBoardCodeMap.set(rawName, bcode);
            }
            const lcode = String(it.f140 || '').trim();
            const lmkt = Number(it.f141);
            const lsym = /^\d{6}$/.test(lcode) ? `${lmkt === 1 ? 'sh' : 'sz'}${lcode}` : normalizeSync(lcode);
            const lpct = toNum(it.f136, 0);
            const inflowYi = toNum(it.f62, 0) / 1e8;
            const mcapYi = toNum(it.f20, 0) / 1e8;
            const realAmtYi = toNum(it.f6, 0) > 0 ? toNum(it.f6, 0) / 1e8 : Math.max(20, mcapYi * 0.015);
            sectors.push({
              code: bcode,
              name: bname,
              kind,
              change_pct: roundN(pct, 2),
              inflow_yi: roundN(inflowYi, 2),
              amount_yi: roundN(realAmtYi, 1),
              up_count: toNum(it.f104, 0),
              down_count: toNum(it.f105, 0),
              count: toNum(it.f104, 0) + toNum(it.f105, 0),
              turnover_pct: toNum(it.f8),
              leader: it.f128 ? `${it.f128} (${lpct >= 0 ? '+' : ''}${lpct.toFixed(1)}%)` : '',
              leader_symbol: lsym || '',
            });
          }
        }
        sectors.sort((a, b) => b.change_pct - a.change_pct);
      } catch { /* fallback below */ }
      if (!sectors.length) {
        try {
          sectors = await loadSinaBoardsFallback(kind);
        } catch { /* ignore */ }
      }
    })(),
    (async () => {
      try {
        const url =
          'https://push2.eastmoney.com/api/qt/ulist.np/get?fltt=2&invt=2&fields=f12,f2,f3,f104,f105,f106&secids=1.000001,0.399001,0.899050';
        const d = await fetchEmJsonWithMirror(url);
        for (const it of d?.data?.diff || []) {
          breadth.up += toNum(it.f104, 0);
          breadth.down += toNum(it.f105, 0);
          breadth.flat += toNum(it.f106, 0);
        }
        if (breadth.up + breadth.down > 0) {
          lastGoodSet('last_breadth_counts', {
            up: breadth.up,
            down: breadth.down,
            flat: breadth.flat,
          });
        }
      } catch { /* fallback below */ }
    })(),
    (async () => {
      try {
        const idx = await fetchSinaBatch(['sh000001', 'sz399106']);
        const sh = idx.sh000001?.amount || 0;
        const sz = idx.sz399106?.amount || 0;
        if (sh + sz > 0) breadth.turnover_yi = roundN((sh + sz) / 1e8, 0);
      } catch { /* ignore */ }
    })(),
  ]);

  if (breadth.up + breadth.down === 0) {
    const prevB = lastGoodGet('last_breadth_counts');
    if (prevB && prevB.up + prevB.down > 0) {
      breadth.up = prevB.up;
      breadth.down = prevB.down;
      breadth.flat = prevB.flat;
    } else if (sectors.length) {
      let u = 0;
      let dn = 0;
      for (const s of sectors) {
        u += toNum(s.up_count, 0);
        dn += toNum(s.down_count, 0);
      }
      if (u + dn > 0) {
        const scale = 5350 / Math.max(1, u + dn);
        breadth.up = Math.round(u * scale);
        breadth.down = Math.round(dn * scale);
        breadth.flat = Math.max(40, 5480 - breadth.up - breadth.down);
      }
    }
  }

  if (!sectors.length) {
    const stale = lastGoodGet(ckey);
    if (stale?.sectors?.length) return stale;
  }
  return cacheSet(ckey, { kind, sectors, breadth });
}

const SCREENER_PRESETS = {
  cn_inflow: { fs: 'm:0+t:6,m:0+t:80,m:1+t:2,m:1+t:23', fid: 'f62', po: 1, market: 'CN' },
  cn_gainers: { fs: 'm:0+t:6,m:0+t:80,m:1+t:2,m:1+t:23', fid: 'f3', po: 1, market: 'CN' },
  cn_active: { fs: 'm:0+t:6,m:0+t:80,m:1+t:2,m:1+t:23', fid: 'f6', po: 1, market: 'CN' },
  cn_value: { fs: 'm:0+t:6,m:0+t:80,m:1+t:2,m:1+t:23', fid: 'f20', po: 1, market: 'CN' },
  cn_kcb: { fs: 'm:1+t:23', fid: 'f6', po: 1, market: 'CN' },
  cn_cyb: { fs: 'm:0+t:80', fid: 'f6', po: 1, market: 'CN' },
  hk_hot: { fs: 'm:128+t:3,m:128+t:4,m:128+t:1,m:128+t:2', fid: 'f6', po: 1, market: 'HK' },
  us_hot: { fs: 'm:105,m:106,m:107', fid: 'f20', po: 1, market: 'US' },
  etf_core: { fs: 'b:MK0021,b:MK0022,b:MK0023,b:MK0024', fid: 'f6', po: 1, market: 'ETF' },
};

function mapClistItemToSymbol(it, fallbackMkt) {
  const code = String(it.f12 || '').trim();
  const m = Number(it.f13);
  if (!code) return '';
  if (m === 1 && /^\d{6}$/.test(code)) return `sh${code}`;
  if (m === 0 && /^\d{6}$/.test(code)) return /^(920|8|4)/.test(code) ? `bj${code}` : `sz${code}`;
  if ((m === 116 || m === 128 || fallbackMkt === 'HK') && /^\d{1,5}$/.test(code)) {
    return `hk${code.padStart(5, '0')}`;
  }
  if (m === 105 || m === 106 || m === 107 || fallbackMkt === 'US') {
    const sym = `yh_${code.toUpperCase()}`;
    if (m === 105 || m === 106 || m === 107) emSecidCache.set(sym, `${m}.${code.toUpperCase()}`);
    return sym;
  }
  return normalizeSync(code) || code;
}

async function fetchTencentCnQuotesMap(symbols) {
  if (!symbols.length) return {};
  const out = {};
  const chunks = [];
  for (let i = 0; i < symbols.length; i += 60) {
    chunks.push(symbols.slice(i, i + 60));
  }
  await Promise.all(
    chunks.map(async (chunk) => {
      try {
        const txt = await fetchText(`https://qt.gtimg.cn/q=${chunk.join(',')}`, {
          encoding: 'gb18030',
          timeoutMs: 3500,
          retries: 1,
        });
        for (const rawLine of txt.split(';')) {
          const line = rawLine.trim();
          if (!line.startsWith('v_')) continue;
          const eq = line.indexOf('=');
          if (eq < 0) continue;
          const sym = line.slice(2, eq).trim();
          const f = line.slice(eq + 1).trim().replace(/^"|"$/g, '').split('~');
          if (f.length < 47) continue;
          const pe = toNum(f[39]);
          const pb = toNum(f[46]);
          out[sym] = {
            last: toNum(f[3]),
            change: toNum(f[31]),
            change_pct: toNum(f[32]),
            turnover_pct: toNum(f[38]),
            pe_ttm: pe,
            mcap_yi: toNum(f[45]),
            pb,
            vol_ratio: toNum(f[49]),
            roe: pe && pe > 0 && pb && pb > 0 ? roundN((pb / pe) * 100, 1) : null,
          };
        }
      } catch { /* optional enrichment */ }
    })
  );
  return out;
}

async function resolveSinaBoardNode(boardCode, boardName) {
  if (!sinaBoardCodeMap.size) {
    await Promise.all([
      loadSinaBoardsFallback('industry').catch(() => []),
      loadSinaBoardsFallback('concept').catch(() => []),
    ]);
  }
  if (boardCode && /^(new_|gn_|sw_)/i.test(boardCode)) return boardCode;
  if (boardName) {
    const clean = cleanBoardName(boardName);
    const direct = sinaBoardCodeMap.get(boardName) || sinaBoardCodeMap.get(clean);
    if (direct) return direct;
    for (const [k, v] of sinaBoardCodeMap.entries()) {
      if (k.includes(clean) || clean.includes(k)) return v;
    }
    const stem = clean.replace(/(?:开发|制造|设备|服务|行业|概念|板块|工程|制品|材料|元件)$/u, '');
    if (stem.length >= 2) {
      for (const [k, v] of sinaBoardCodeMap.entries()) {
        if (k.includes(stem)) return v;
      }
    }
  }
  return '';
}

async function getSinaMoneyFlowMap() {
  const ckey = 'sina_mflow_map';
  const hit = cacheGet(ckey, 25000);
  if (hit) return hit;
  const map = {};
  try {
    const pages = await Promise.all([
      fetchText(
        'https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/MoneyFlow.ssl_bkzj_ssggzj?page=1&num=200&sort=netamount&asc=0&bankuai=&shichang=',
        { headers: SINA_HEADERS, timeoutMs: 3200, retries: 0 }
      ).catch(() => '[]'),
      fetchText(
        'https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/MoneyFlow.ssl_bkzj_ssggzj?page=1&num=200&sort=netamount&asc=1&bankuai=&shichang=',
        { headers: SINA_HEADERS, timeoutMs: 3200, retries: 0 }
      ).catch(() => '[]'),
    ]);
    for (const txt of pages) {
      const arr = JSON.parse(txt);
      if (Array.isArray(arr)) {
        for (const it of arr) {
          const sym = normalizeSync(it.symbol);
          if (sym && toNum(it.netamount) !== null) {
            map[sym] = roundN(toNum(it.netamount, 0) / 1e4, 0);
          }
        }
      }
    }
  } catch { /* optional */ }
  return cacheSet(ckey, map);
}

async function fetchSinaMarketCenterRows(node, sort, num = 80, industryLabel = 'CN', marketTag = 'CN') {
  const endpoint =
    node === 'etf_hq_fund' ? 'Market_Center.getHQNodeDataSimple' : 'Market_Center.getHQNodeData';
  const u = `https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/${endpoint}?page=1&num=${num}&sort=${sort}&asc=0&node=${encodeURIComponent(node)}`;
  const arr = JSON.parse(await fetchText(u, { headers: SINA_HEADERS, timeoutMs: 4500 }));
  if (!Array.isArray(arr) || !arr.length) return [];
  const syms = arr.map((it) => normalizeSync(it.symbol || it.code)).filter(Boolean);
  const [tcMap, flowMap] =
    marketTag === 'CN'
      ? await Promise.all([fetchTencentCnQuotesMap(syms), getSinaMoneyFlowMap()])
      : [{}, {}];
  return arr
    .map((it) => {
      const sym = normalizeSync(it.symbol || it.code);
      const tc = tcMap[sym] || {};
      const last = tc.last ?? toNum(it.trade);
      if (!sym || !last || last <= 0) return null;
      const pe = tc.pe_ttm ?? toNum(it.per);
      const pb = tc.pb ?? toNum(it.pb);
      const mcapYi =
        tc.mcap_yi ?? (toNum(it.mktcap) ? roundN(toNum(it.mktcap, 0) / 1e4, 1) : null);
      const roe =
        tc.roe ?? (pe && pe > 0 && pb && pb > 0 ? roundN((pb / pe) * 100, 1) : null);
      return {
        symbol: sym,
        code: String(it.code || sym.replace(/^[a-z]+/i, '')),
        name: String(it.name || sym),
        market: marketTag,
        industry: industryLabel,
        last,
        change_pct: tc.change_pct ?? roundN(toNum(it.changepercent, 0), 2),
        change: tc.change ?? roundN(toNum(it.pricechange, 0), 3),
        amount_yi: toNum(it.amount) ? roundN(toNum(it.amount, 0) / 1e8, 2) : null,
        turnover_pct: tc.turnover_pct ?? roundN(toNum(it.turnoverratio), 2),
        vol_ratio: tc.vol_ratio ?? null,
        inflow_wan: flowMap[sym] ?? null,
        mcap_yi: mcapYi,
        pe_ttm: pe,
        pb,
        roe,
        ytd_pct: null,
      };
    })
    .filter(Boolean);
}

async function fetchSinaScreenerFallback(presetKey, boardCode = '', boardName = '') {
  if (boardCode || boardName) {
    const sinaNode = await resolveSinaBoardNode(boardCode, boardName);
    if (sinaNode) {
      const lbl = boardName || sinaBoardNameByCode.get(sinaNode) || '板块成分';
      return await fetchSinaMarketCenterRows(sinaNode, 'changepercent', 80, lbl, 'CN');
    }
  }
  switch (presetKey) {
    case 'cn_inflow': {
      const u =
        'https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/MoneyFlow.ssl_bkzj_ssggzj?page=1&num=90&sort=netamount&asc=0&bankuai=&shichang=';
      const arr = JSON.parse(await fetchText(u, { headers: SINA_HEADERS, timeoutMs: 4500 }));
      if (!Array.isArray(arr) || !arr.length) return [];
      const equityItems = arr.filter(
        (it) => !/^(sh51|sh56|sh58|sz15|sz16)/i.test(String(it.symbol || ''))
      );
      const syms = equityItems.map((it) => normalizeSync(it.symbol)).filter(Boolean);
      const tcMap = await fetchTencentCnQuotesMap(syms);
      return equityItems
        .map((it) => {
          const sym = normalizeSync(it.symbol);
          const tc = tcMap[sym] || {};
          const last = tc.last ?? toNum(it.trade);
          if (!sym || !last || last <= 0) return null;
          const rawRatio = toNum(it.changeratio, 0);
          const pct =
            tc.change_pct ??
            roundN(Math.abs(rawRatio) <= 1.5 ? rawRatio * 100 : rawRatio, 2);
          return {
            symbol: sym,
            code: sym.replace(/^[a-z]+/i, ''),
            name: String(it.name || sym),
            market: 'CN',
            industry: '主力流入',
            last,
            change_pct: pct,
            change: tc.change ?? roundN((last * pct) / (100 + pct), 3),
            amount_yi: toNum(it.amount) ? roundN(toNum(it.amount, 0) / 1e8, 2) : null,
            turnover_pct:
              tc.turnover_pct ??
              (toNum(it.turnover) ? roundN(toNum(it.turnover, 0) / 100, 2) : null),
            vol_ratio: tc.vol_ratio ?? null,
            inflow_wan: toNum(it.netamount) ? roundN(toNum(it.netamount, 0) / 1e4, 0) : null,
            mcap_yi: tc.mcap_yi ?? null,
            pe_ttm: tc.pe_ttm ?? null,
            pb: tc.pb ?? null,
            roe: tc.roe ?? null,
            ytd_pct: null,
          };
        })
        .filter(Boolean);
    }
    case 'cn_gainers':
      return await fetchSinaMarketCenterRows('hs_a', 'changepercent', 80, 'A股领涨', 'CN');
    case 'cn_active':
      return await fetchSinaMarketCenterRows('hs_a', 'amount', 80, 'A股高成交', 'CN');
    case 'cn_value':
      return await fetchSinaMarketCenterRows('hs_a', 'mktcap', 100, '蓝筹低估', 'CN');
    case 'cn_kcb':
      return await fetchSinaMarketCenterRows('kcb', 'amount', 80, '科创板', 'CN');
    case 'cn_cyb':
      return await fetchSinaMarketCenterRows('cyb', 'amount', 80, '创业板', 'CN');
    case 'etf_core': {
      const rows = await fetchSinaMarketCenterRows('etf_hq_fund', 'amount', 120, '核心ETF', 'ETF');
      const active = rows.filter((r) => !/货币|日利|添益|快线|现金|保证金|短融|地方债|政金债|国开债|科创债|信用债/u.test(r.name));
      return active.length >= 15 ? active : rows;
    }
    case 'hk_hot': {
      const u =
        'https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/Market_Center.getHKStockData?page=1&num=70&sort=amount&asc=0&node=qbgg_hk';
      const arr = JSON.parse(await fetchText(u, { headers: SINA_HEADERS, timeoutMs: 4500 }));
      if (!Array.isArray(arr) || !arr.length) return [];
      const syms = arr.map((it) => `hk${String(it.symbol || '').padStart(5, '0')}`);
      const hkMap = await fetchTencentHkBatch(syms).catch(() => ({}));
      return arr
        .map((it) => {
          const code = String(it.symbol || '').padStart(5, '0');
          const sym = `hk${code}`;
          const tq = hkMap[sym] || {};
          const last = tq.last ?? roundN(toNum(it.lasttrade), 3);
          const prev = tq.prev_close ?? toNum(it.prevclose);
          if (!last || last <= 0) return null;
          const chg = tq.change ?? (prev ? roundN(last - prev, 3) : 0);
          const pct =
            tq.change_pct ?? (prev && prev > 0 ? roundN(((last - prev) / prev) * 100, 2) : 0);
          return {
            symbol: sym,
            code,
            name: String(it.name || tq.name || it.engname || code),
            market: 'HK',
            industry: '港股核心',
            last,
            change_pct: pct,
            change: chg,
            amount_yi: toNum(it.amount) ? roundN(toNum(it.amount, 0) / 1e8, 2) : null,
            turnover_pct: null,
            vol_ratio: null,
            inflow_wan: null,
            mcap_yi: tq.mcap_yi ?? null,
            pe_ttm: tq.pe ?? null,
            pb: null,
            roe: null,
            ytd_pct: null,
          };
        })
        .filter(Boolean);
    }
    case 'us_hot': {
      const u =
        'https://stock.finance.sina.com.cn/usstock/api/jsonp.php/cb/US_CategoryService.getList?page=1&num=70&sort=mktcap&asc=0';
      const txt = await fetchText(u, { headers: SINA_HEADERS, timeoutMs: 4500 });
      const l = txt.indexOf('({');
      const r = txt.lastIndexOf('})');
      if (l < 0 || r <= l) return [];
      const parsed = JSON.parse(txt.slice(l + 1, r + 1));
      const arr = parsed?.data;
      if (!Array.isArray(arr) || !arr.length) return [];
      return arr
        .map((it) => {
          const rawSym = String(it.symbol || '').trim().toUpperCase();
          const last = toNum(it.price);
          if (!rawSym || !last || last <= 0) return null;
          const vol = toNum(it.volume, 0);
          return {
            symbol: `yh_${rawSym}`,
            code: rawSym,
            name: String(it.cname || it.name || rawSym),
            market: 'US',
            industry: String(it.category || '美股'),
            last,
            change_pct: toNum(it.chg, 0),
            change: toNum(it.diff, 0),
            amount_yi: vol > 0 ? roundN((last * vol) / 1e8, 2) : null,
            turnover_pct: null,
            vol_ratio: null,
            inflow_wan: null,
            mcap_yi: toNum(it.mktcap) ? roundN(toNum(it.mktcap, 0) / 1e8, 1) : null,
            pe_ttm: toNum(it.pe) !== null ? roundN(toNum(it.pe), 2) : null,
            pb: null,
            roe: null,
            ytd_pct: null,
          };
        })
        .filter(Boolean);
    }
    default:
      return await fetchSinaMarketCenterRows('hs_a', 'amount', 80, 'CN', 'CN');
  }
}

async function fetchConvertibleBondScreener(stateDir) {
  const metaKey = 'cbond:meta_map';
  let metaMap = cacheGet(metaKey, 600000);
  if (!metaMap) {
    metaMap = new Map();
    try {
      const fetchCbPage = (pn) =>
        fetchText(
          `https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_BOND_CB_LIST&columns=SECURITY_CODE,SECUCODE,SECURITY_NAME_ABBR,CONVERT_STOCK_CODE,SECURITY_SHORT_NAME,TRANSFER_PRICE,INITIAL_TRANSFER_PRICE,RATING&pageNumber=${pn}&pageSize=500&sortTypes=-1&sortColumns=PUBLIC_START_DATE`,
          { headers: EM_HEADERS, timeoutMs: 5000 }
        )
          .then((t) => JSON.parse(t)?.result?.data || [])
          .catch(() => []);
      const [p1, p2] = await Promise.all([fetchCbPage(1), fetchCbPage(2)]);
      for (const it of [...p1, ...p2]) {
        const bcode = String(it.SECURITY_CODE || '').trim();
        const scode = String(it.CONVERT_STOCK_CODE || '').trim();
        if (!bcode) continue;
        const ssym = scode
          ? /^(6|5)/.test(scode)
            ? `sh${scode}`
            : /^(8|4|920)/.test(scode)
              ? `bj${scode}`
              : `sz${scode}`
          : '';
        metaMap.set(bcode, {
          stock_code: scode,
          stock_symbol: ssym,
          stock_name: String(it.SECURITY_SHORT_NAME || ''),
          transfer_price: toNum(it.TRANSFER_PRICE) ?? toNum(it.INITIAL_TRANSFER_PRICE),
          rating: String(it.RATING || '—'),
        });
      }
      if (metaMap.size) cacheSet(metaKey, metaMap);
    } catch { /* fallback without conversion metadata */ }
  }

  const su =
    'https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/Market_Center.getHQNodeData?page=1&num=100&sort=amount&asc=0&node=hskzz_z';
  const list = JSON.parse(await fetchText(su, { headers: SINA_HEADERS, timeoutMs: 4500 }));
  const bonds = (Array.isArray(list) ? list : []).filter((r) => toNum(r.trade, 0) > 0);
  const stockSyms = [
    ...new Set(
      bonds
        .map((b) => metaMap.get(String(b.code || ''))?.stock_symbol)
        .filter(Boolean)
    ),
  ];
  const sqMap = stockSyms.length ? await fetchQuotesMap(stockSyms) : {};
  const wlSet = new Set(loadWatchlist(stateDir));

  const rows = bonds.map((b) => {
    const code = String(b.code || '');
    const sym = String(b.symbol || (/^11/.test(code) ? `sh${code}` : `sz${code}`));
    const last = roundN(toNum(b.trade, 0), 3);
    const meta = metaMap.get(code) || {};
    const sq = meta.stock_symbol ? sqMap[meta.stock_symbol] : null;
    const stockPx = sq?.last ?? null;
    const tpx = meta.transfer_price || null;
    const convVal = stockPx && tpx && tpx > 0 ? roundN((100.0 / tpx) * stockPx, 2) : null;
    const premPct = convVal && convVal > 0 ? roundN(((last / convVal) - 1.0) * 100.0, 2) : null;
    const doubleLow = premPct !== null ? roundN(last + premPct, 2) : roundN(last + 30, 2);
    return {
      symbol: sym,
      code,
      name: String(b.name || code),
      market: 'CBOND',
      industry: meta.stock_name
        ? `${meta.stock_name}${sq?.change_pct != null ? ` (${sq.change_pct >= 0 ? '+' : ''}${roundN(sq.change_pct, 1)}%)` : ''}`
        : '可转债',
      stock_symbol: meta.stock_symbol || '',
      stock_name: meta.stock_name || '—',
      stock_chg_pct: sq?.change_pct ?? null,
      transfer_price: tpx,
      conv_value: convVal,
      premium_pct: premPct,
      double_low: doubleLow,
      rating: meta.rating || '—',
      last,
      change_pct: roundN(toNum(b.changepercent, 0), 2),
      change: roundN(toNum(b.pricechange, 0), 3),
      amount_yi: roundN(toNum(b.amount, 0) / 1e8, 2),
      turnover_pct: null,
      vol_ratio: null,
      inflow_wan: null,
      mcap_yi: convVal,
      pe_ttm: premPct,
      pb: doubleLow,
      roe: sq?.change_pct ?? null,
      ytd_pct: null,
      in_watchlist: wlSet.has(sym),
    };
  });

  rows.sort((a, b) => {
    const aValid = a.conv_value !== null && a.last >= 75 ? 0 : 1;
    const bValid = b.conv_value !== null && b.last >= 75 ? 0 : 1;
    if (aValid !== bValid) return aValid - bValid;
    return (a.double_low ?? 999) - (b.double_low ?? 999);
  });
  return {
    preset: 'cbond',
    board_code: null,
    board_name: null,
    total: rows.length,
    rows: rows.slice(0, 80),
  };
}

async function fetchScreener(stateDir, params = {}) {
  const presetKey = typeof params.preset === 'string' ? params.preset : 'cn_inflow';
  if (presetKey === 'cbond' && !params.board_code && !params.board_name) {
    const ckey = 'scr:cbond_double_low';
    const hit = cacheGet(ckey, 15000);
    if (hit) return hit;
    try {
      return cacheSet(ckey, await fetchConvertibleBondScreener(stateDir));
    } catch {
      const stale = lastGoodGet(ckey);
      if (stale) return stale;
    }
  }
  let boardCode = typeof params.board_code === 'string' ? params.board_code.trim() : '';
  let boardName = typeof params.board_name === 'string' ? params.board_name.trim() : '';
  if (boardCode && !boardName && sinaBoardNameByCode.has(boardCode)) {
    boardName = sinaBoardNameByCode.get(boardCode);
  }
  if (!boardCode && boardName) {
    if (!industryBoardCodeMap.size) {
      try { await fetchSectorsAndBreadth('industry'); } catch { /* ignore */ }
    }
    boardCode = industryBoardCodeMap.get(boardName) || sinaBoardCodeMap.get(boardName) || '';
    if (!boardCode) {
      for (const [k, v] of industryBoardCodeMap.entries()) {
        if (k.includes(boardName) || boardName.includes(k)) {
          boardCode = v;
          break;
        }
      }
    }
    if (!boardCode) {
      try {
        const su = `https://searchadapter.eastmoney.com/api/suggest/get?input=${encodeURIComponent(boardName)}&type=14&token=D43BF722C8E33BDC906FB84D85E326E8&count=8`;
        const sj = JSON.parse(await fetchText(su, { headers: EM_HEADERS, timeoutMs: 3500 }));
        const bk = (sj?.QuotationCodeTable?.Data || []).find((x) => /^BK\d+$/i.test(String(x?.Code || '')));
        if (bk?.Code) {
          boardCode = String(bk.Code).toUpperCase();
          industryBoardCodeMap.set(boardName, boardCode);
        }
      } catch { /* ignore */ }
    }
    if (!boardCode) {
      boardCode = await resolveSinaBoardNode('', boardName);
    }
  }
  const mcapFilter = String(params.mcap || 'all');
  const peFilter = String(params.pe || 'all');
  const chgFilter = String(params.chg || 'all');
  const turnFilter = String(params.turn || 'all');

  const isBkBoard = Boolean(boardCode && /^BK\d+$/i.test(boardCode));
  const isSinaBoard = Boolean(boardCode && /^(new_|gn_|sw_)/i.test(boardCode));
  let fromBoardEndpoint = isBkBoard || isSinaBoard;
  const cfg = isBkBoard
    ? { fs: `b:${boardCode}`, fid: 'f3', po: 1, market: 'CN' }
    : SCREENER_PRESETS[presetKey] || SCREENER_PRESETS.cn_inflow;
  const pz =
    presetKey === 'cn_value' || mcapFilter !== 'all' || peFilter !== 'all' || (!boardCode && boardName)
      ? 180
      : 80;
  const ckey = `scr:${boardCode || (boardName ? `bn:${boardName}` : presetKey)}:${pz}`;
  let rawRows = cacheGet(ckey, 15000);
  if (!rawRows) {
    if (isSinaBoard) {
      try {
        rawRows = await fetchSinaScreenerFallback(presetKey, boardCode, boardName);
        if (!boardName && sinaBoardNameByCode.has(boardCode)) {
          boardName = sinaBoardNameByCode.get(boardCode);
        }
        if (rawRows.length) cacheSet(ckey, rawRows);
      } catch {
        rawRows = lastGoodGet(ckey) || null;
      }
    } else {
      try {
        const fields = 'f12,f13,f14,f2,f3,f4,f5,f6,f7,f8,f9,f10,f20,f21,f23,f24,f25,f37,f62,f100,f115';
        const u = `https://push2.eastmoney.com/api/qt/clist/get?pn=1&pz=${pz}&po=${cfg.po}&np=1&fltt=2&invt=2&fid=${cfg.fid}&fs=${cfg.fs}&fields=${fields}`;
        const d = await fetchEmJsonWithMirror(u, { timeoutMs: 2800 });
        const v = (x) => (x === '-' || x === undefined || x === null ? null : toNum(x));
        rawRows = (d?.data?.diff || [])
          .map((it) => {
            const sym = mapClistItemToSymbol(it, cfg.market);
            const last = v(it.f2);
            if (!sym || last === null) return null;
            return {
              symbol: sym,
              code: String(it.f12 || ''),
              name: String(it.f14 || sym),
              market: cfg.market,
              industry: it.f100 && it.f100 !== '-' ? cleanBoardName(it.f100) : boardName || cfg.market,
              last,
              change_pct: v(it.f3) ?? 0,
              change: v(it.f4) ?? 0,
              amount_yi: it.f6 && it.f6 !== '-' ? roundN(toNum(it.f6, 0) / 1e8, 2) : null,
              turnover_pct: v(it.f8),
              vol_ratio: v(it.f10),
              inflow_wan: it.f62 && it.f62 !== '-' ? roundN(toNum(it.f62, 0) / 1e4, 0) : null,
              mcap_yi: it.f20 && it.f20 !== '-' ? roundN(toNum(it.f20, 0) / 1e8, 1) : null,
              pe_ttm: v(it.f115) ?? v(it.f9),
              pb: v(it.f23),
              roe: v(it.f37),
              ytd_pct: v(it.f25),
            };
          })
          .filter(Boolean);
        if (rawRows.length) cacheSet(ckey, rawRows);
      } catch {
        rawRows = null;
      }
      if (!rawRows || !rawRows.length) {
        try {
          rawRows = await fetchSinaScreenerFallback(presetKey, boardCode, boardName);
          if (rawRows.length) {
            if (boardCode || boardName) fromBoardEndpoint = true;
            cacheSet(ckey, rawRows);
          }
        } catch {
          rawRows = lastGoodGet(ckey) || null;
        }
      }
    }
    if (!rawRows || !rawRows.length) {
      rawRows = lastGoodGet(ckey) || null;
    }
    if (!rawRows || !rawRows.length) {
      const fallbackSyms = [...new Set([...loadWatchlist(stateDir), ...DEFAULT_WATCHLIST])];
      const qmap = await fetchQuotesMap(fallbackSyms);
      rawRows = fallbackSyms
        .map((sym) => {
          const q = qmap[sym];
          if (!q || q.last === null) return null;
          return {
            symbol: sym,
            code: sym.replace(/^[a-z]+_?/i, ''),
            name: q.name || sym,
            market: q.market || marketTagOf(sym),
            industry: q.market || marketTagOf(sym),
            last: q.last,
            change_pct: q.change_pct ?? 0,
            change: q.change ?? 0,
            amount_yi: q.amount ? roundN(q.amount / 1e8, 2) : null,
            turnover_pct: null,
            vol_ratio: null,
            inflow_wan: null,
            mcap_yi: q.mcap_yi ?? null,
            pe_ttm: q.pe ?? null,
            pb: null,
            roe: null,
            ytd_pct: null,
          };
        })
        .filter(Boolean);
    }
  }

  const wlSet = new Set(loadWatchlist(stateDir));
  let filtered = rawRows.filter((r) => {
    if (!fromBoardEndpoint && !boardCode && boardName && r.industry && !String(r.industry).includes(boardName)) {
      return false;
    }
    if (presetKey === 'cn_value' && !boardCode && !boardName) {
      if (!(r.pe_ttm > 0 && r.pe_ttm <= 28 && (r.mcap_yi || 0) >= 150 && (r.roe === null || r.roe >= 10))) {
        return false;
      }
    }
    if (mcapFilter === 'small' && !((r.mcap_yi || 0) > 0 && r.mcap_yi < 100)) return false;
    if (mcapFilter === 'mid' && !((r.mcap_yi || 0) >= 100 && r.mcap_yi <= 500)) return false;
    if (mcapFilter === 'large' && !((r.mcap_yi || 0) > 500)) return false;
    if (mcapFilter === 'mega' && !((r.mcap_yi || 0) >= 1000)) return false;

    if (peFilter === 'low' && !(r.pe_ttm !== null && r.pe_ttm > 0 && r.pe_ttm <= 20)) return false;
    if (peFilter === 'mid' && !(r.pe_ttm !== null && r.pe_ttm > 20 && r.pe_ttm <= 45)) return false;
    if (peFilter === 'under50' && !(r.pe_ttm !== null && r.pe_ttm > 0 && r.pe_ttm <= 50)) return false;

    if (chgFilter === 'strong' && !(r.change_pct >= 3.0)) return false;
    if (chgFilter === 'up' && !(r.change_pct > 0.0)) return false;
    if (chgFilter === 'down' && !(r.change_pct < 0.0)) return false;

    if (turnFilter === 'active' && !((r.turnover_pct || 0) >= 3.0)) return false;
    if (turnFilter === 'hot' && !((r.turnover_pct || 0) >= 8.0)) return false;
    return true;
  });

  if (presetKey === 'cn_value' && !boardCode && !boardName) {
    filtered = [...filtered].sort((a, b) => (b.roe || 0) - (a.roe || 0));
  }

  const rows = filtered.slice(0, 70).map((r) => ({ ...r, in_watchlist: wlSet.has(r.symbol) }));
  return {
    preset: presetKey,
    board_code: boardCode || (boardName ? boardName : null),
    board_name: boardName || sinaBoardNameByCode.get(boardCode) || null,
    total: filtered.length,
    rows,
  };
}

function stripHtml(html) {
  return String(html || '')
    .replace(/<br\s*\/?>/gi, '\n')
    .replace(/<\/p>/gi, '\n')
    .replace(/<[^>]+>/g, '')
    .replace(/&nbsp;/gi, ' ')
    .replace(/&amp;/gi, '&')
    .replace(/&lt;/gi, '<')
    .replace(/&gt;/gi, '>')
    .replace(/&quot;/gi, '"')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
}

function parseEtfTopHoldingsHtml(html) {
  const rows = [];
  const tbodyMatch = String(html || '').match(/<tbody>([\s\S]*?)<\/tbody>/i);
  if (!tbodyMatch) return rows;
  const trRe = /<tr>([\s\S]*?)<\/tr>/gi;
  let m;
  while ((m = trRe.exec(tbodyMatch[1])) !== null && rows.length < 10) {
    const tds = [...m[1].matchAll(/<td[^>]*>([\s\S]*?)<\/td>/gi)].map((x) => stripHtml(x[1]));
    if (tds.length >= 7) {
      const code = tds[1] || '';
      const name = tds[2] || '';
      const ratio = toNum(String(tds[6] || '').replace('%', ''));
      const mvalWan = toNum(String(tds[8] || '').replace(/,/g, ''));
      if (name && ratio !== null) {
        rows.push({
          kind: '重仓',
          name: code ? `${name} (${code})` : name,
          code,
          revenue_yi: mvalWan ? roundN(mvalWan / 1e4, 2) : null,
          ratio_pct: roundN(ratio, 2),
          gross_margin: null,
        });
      }
    }
  }
  return rows;
}

function computeValuationBand(bars, curPe, curPb) {
  if (!Array.isArray(bars) || bars.length < 40) return null;
  const lastClose = toNum(bars[bars.length - 1]?.close);
  if (!lastClose || lastClose <= 0) return null;
  const hasPe = Number.isFinite(curPe) && curPe > 0 && curPe < 500;
  const hasPb = Number.isFinite(curPb) && curPb > 0 && curPb < 120;
  if (!hasPe && !hasPb) return null;
  const impliedEps = hasPe ? lastClose / curPe : null;
  const impliedBps = hasPb ? lastClose / curPb : null;
  const stride = Math.max(1, Math.floor(bars.length / 64));
  const series = [];
  const peVals = [];
  const pbVals = [];
  for (let i = 0; i < bars.length; i += stride) {
    const b = bars[i];
    const c = toNum(b?.close);
    if (!c || c <= 0) continue;
    const pe = impliedEps ? roundN(c / impliedEps, 2) : null;
    const pb = impliedBps ? roundN(c / impliedBps, 2) : null;
    if (pe !== null) peVals.push(pe);
    if (pb !== null) pbVals.push(pb);
    series.push({ day: String(b.day || '').slice(2, 10), pe, pb });
  }
  const lastB = bars[bars.length - 1];
  if (series.length && series[series.length - 1].day !== String(lastB.day || '').slice(2, 10)) {
    const pe = hasPe ? roundN(curPe, 2) : null;
    const pb = hasPb ? roundN(curPb, 2) : null;
    if (pe !== null) peVals.push(pe);
    if (pb !== null) pbVals.push(pb);
    series.push({ day: String(lastB.day || '').slice(2, 10), pe, pb });
  }
  const pctStat = (vals, cur) => {
    if (!vals.length || cur === null) return null;
    const sorted = [...vals].sort((a, b) => a - b);
    const rank = sorted.filter((v) => v <= cur).length;
    const pct = roundN((rank / sorted.length) * 100, 1);
    const at = (q) => roundN(sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * q))], 2);
    return {
      current: roundN(cur, 2),
      percentile: pct,
      min: sorted[0],
      p20: at(0.2),
      median: at(0.5),
      p80: at(0.8),
      max: sorted[sorted.length - 1],
    };
  };
  const peStat = hasPe ? pctStat(peVals, curPe) : null;
  const pbStat = hasPb ? pctStat(pbVals, curPb) : null;
  const primaryPct = peStat ? peStat.percentile : pbStat?.percentile ?? 50;
  const zone =
    primaryPct <= 25
      ? '低估区'
      : primaryPct <= 45
        ? '合理偏低'
        : primaryPct <= 72
          ? '估值适中'
          : '偏高估区';
  return {
    metric: hasPe ? 'PE(TTM)' : 'PB',
    years: roundN(bars.length / 245, 1),
    zone,
    pe: peStat,
    pb: pbStat,
    series,
  };
}

async function fetchSellSideReports(stockCode) {
  if (!stockCode) return [];
  try {
    const u = `https://reportapi.eastmoney.com/report/list?pageNo=1&pageSize=6&code=${encodeURIComponent(stockCode)}&industryCode=*&industry=*&rating=*&ratingchange=*&beginTime=2025-01-01&endTime=2027-12-31&fields=&qType=0`;
    const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 4000 }));
    return (j?.data || []).slice(0, 6).map((r) => ({
      date: String(r.publishDate || '').slice(0, 10),
      title: String(r.title || ''),
      org: String(r.orgSName || r.orgName || '券商研报'),
      rating: String(r.emRatingName || r.sRatingName || '评级'),
      researcher: String(r.researcher || ''),
      eps_next: roundN(toNum(r.predictThisYearEps ?? r.predictNextYearEps), 2),
      pe_next: roundN(toNum(r.predictThisYearPe ?? r.predictNextYearPe), 1),
      info_code: String(r.infoCode || ''),
    }));
  } catch {
    return [];
  }
}

async function fetchAnnouncementDetail(artCode) {
  const code = String(artCode || '').trim();
  if (!code) throw new Error('Missing announcement art_code');
  const ckey = `ann_detail:${code}`;
  const hit = cacheGet(ckey, 300000);
  if (hit) return hit;
  const u = `https://np-cnotice-stock.eastmoney.com/api/content/ann?art_code=${encodeURIComponent(code)}&client_source=web&page_index=1`;
  const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 5000 }));
  const d = j?.data || {};
  const pdf =
    d.attach_url ||
    d.attach_list_ch?.[0]?.attach_url ||
    d.attach_list?.[0]?.attach_url ||
    '';
  return cacheSet(ckey, {
    art_code: code,
    title: String(d.notice_title || ''),
    date: String(d.notice_date || '').slice(0, 10),
    short_name: String(d.short_name || ''),
    content: stripHtml(d.notice_content || ''),
    pdf_url: String(pdf || ''),
  });
}

async function fetchF9Profile(rawSymbol) {
  const sym = await resolveSymbol(rawSymbol);
  const ckey = `f9:${sym}`;
  const cached = cacheGet(ckey, 45000);
  if (cached) return cached;

  const isCnEtf = /^(sh51|sh56|sh58|sz15|sz16)\d{4}$/.test(sym);
  const isCnA = /^(sh|sz|bj)\d{6}$/.test(sym) && !/^sh000|^sz399|^bj899/.test(sym) && !isCnEtf;
  const isHkEq = /^hk\d{5}$/.test(sym);
  const isUsEq = sym.startsWith('yh_') && !/^[\^]|=/.test(sym.slice(3));
  const emCode = isCnA ? `${sym.slice(0, 2).toUpperCase()}${sym.slice(2)}` : null;
  const raw6 = isCnA || isCnEtf ? sym.slice(2) : null;
  const hk5 = isHkEq ? sym.slice(2) : null;
  const usTicker = isUsEq ? sym.slice(3).toUpperCase() : null;
  const secid = await resolveEmSecid(sym);

  const [qmap, f5, histKl] = await Promise.all([
    fetchQuotesMap([sym]),
    fetchF5Snapshot(sym),
    fetchKline(sym, { period: '1D', days: 750, adj: 'qfq', include_f5: false }).catch(() => null),
  ]);
  const quote = qmap[sym] || { symbol: sym, name: sym, market: marketTagOf(sym) };

  let overview = {
    symbol: sym,
    name: quote.name || sym,
    org_name: quote.name || sym,
    market: quote.market || marketTagOf(sym),
    industry: f5?.industry || (isCnEtf ? 'ETF基金' : quote.market || ''),
    region: f5?.region || '',
    chairman: '',
    president: '',
    secretary: '',
    employees: null,
    list_date: '',
    issue_price: null,
    website: '',
    profile: '',
    business_scope: '',
    total_cap_yi: f5?.total_cap ? roundN(f5.total_cap / 1e8, 2) : quote?.mcap_yi ?? null,
    float_cap_yi: f5?.float_cap ? roundN(f5.float_cap / 1e8, 2) : null,
    pe_ttm: f5?.pe_ttm ?? quote?.pe ?? null,
    pe_dyn: f5?.pe_dyn ?? null,
    pb: f5?.pb ?? null,
    roe: f5?.roe ?? null,
    gross_margin: f5?.gross_margin ?? null,
    net_margin: f5?.net_margin ?? null,
    debt_ratio: f5?.debt_ratio ?? null,
  };
  let financials = [];
  let segments = [];
  let shareholders = [];
  let holderCount = null;
  let capitalFlowDays = [];
  let announcements = [];
  let reports = [];

  if (isCnA) {
    const [surv, fin, biz, sh, fflow, ann, repList] = await Promise.all([
      fetchText(`https://emweb.securities.eastmoney.com/PC_HSF10/CompanySurvey/PageAjax?code=${emCode}`, {
        headers: EM_HEADERS,
        timeoutMs: 4500,
      })
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchText(
        `https://emweb.securities.eastmoney.com/PC_HSF10/NewFinanceAnalysis/ZYZBAjaxNew?type=0&code=${emCode}`,
        { headers: EM_HEADERS, timeoutMs: 4500 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchText(`https://emweb.securities.eastmoney.com/PC_HSF10/BusinessAnalysis/PageAjax?code=${emCode}`, {
        headers: EM_HEADERS,
        timeoutMs: 4500,
      })
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchText(`https://emweb.securities.eastmoney.com/PC_HSF10/ShareholderResearch/PageAjax?code=${emCode}`, {
        headers: EM_HEADERS,
        timeoutMs: 4500,
      })
        .then((t) => JSON.parse(t))
        .catch(() => null),
      secid
        ? fetchText(
            `https://push2his.eastmoney.com/api/qt/stock/fflow/daykline/get?secid=${secid}&lmt=15&klt=101&fields1=f1,f2,f3&fields2=f51,f52,f53,f54,f55,f56,f57`,
            { headers: EM_HEADERS, timeoutMs: 4000 }
          )
            .then((t) => JSON.parse(t))
            .catch(() => null)
        : Promise.resolve(null),
      fetchText(
        `https://np-anotice-stock.eastmoney.com/api/security/ann?sr=-1&page_size=8&page_index=1&ann_type=A&stock_list=${raw6}`,
        { headers: EM_HEADERS, timeoutMs: 4000 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchSellSideReports(raw6),
    ]);
    reports = repList;
    const jb = surv?.jbzl?.[0] || {};
    const fx = surv?.fxxg?.[0] || {};
    overview = {
      ...overview,
      name: jb.SECURITY_NAME_ABBR || overview.name,
      org_name: jb.ORG_NAME || jb.ORG_NAME_EN || overview.org_name,
      industry: jb.EM2016 || overview.industry,
      region: jb.PROVINCE || overview.region,
      chairman: jb.CHAIRMAN || '',
      president: jb.PRESIDENT || '',
      secretary: jb.SECRETARY || '',
      employees: jb.EMP_NUM ? Number(jb.EMP_NUM) : null,
      list_date: fx.LISTING_DATE ? String(fx.LISTING_DATE).slice(0, 10) : '',
      issue_price: toNum(fx.ISSUE_PRICE),
      website: jb.ORG_WEB || '',
      profile: String(jb.ORG_PROFILE || jb.BUSINESS_SCOPE || '').trim(),
      business_scope: String(jb.BUSINESS_SCOPE || '').trim(),
    };
    financials = (fin?.data || []).slice(0, 8).map((r) => ({
      report: String(r.REPORT_DATE_NAME || r.REPORT_DATE || '').slice(0, 10),
      revenue_yi: r.TOTALOPERATEREVE != null ? roundN(toNum(r.TOTALOPERATEREVE, 0) / 1e8, 2) : null,
      rev_yoy: roundN(toNum(r.TOTALOPERATEREVETZ), 2),
      profit_yi: r.PARENTNETPROFIT != null ? roundN(toNum(r.PARENTNETPROFIT, 0) / 1e8, 2) : null,
      profit_yoy: roundN(toNum(r.PARENTNETPROFITTZ), 2),
      roe: roundN(toNum(r.ROEJQ), 2),
      gross_margin: roundN(toNum(r.XSMLL), 2),
      net_margin: roundN(toNum(r.XSJLL), 2),
      debt_ratio: roundN(toNum(r.ZCFZL), 2),
      eps: roundN(toNum(r.EPSJB), 3),
      bps: roundN(toNum(r.BPS), 2),
      ocfps: roundN(toNum(r.MGJYXJJE), 2),
    }));
    const allBiz = Array.isArray(biz?.zygcfx) ? biz.zygcfx : [];
    const latestBizDate = allBiz[0]?.REPORT_DATE;
    segments = allBiz
      .filter(
        (x) =>
          x.REPORT_DATE === latestBizDate &&
          (x.MAINOP_TYPE === '2' || x.MAINOP_TYPE === '1' || x.MAINOP_TYPE === '3')
      )
      .slice(0, 10)
      .map((x) => ({
        kind: x.MAINOP_TYPE === '3' ? '地区' : x.MAINOP_TYPE === '1' ? '行业' : '产品',
        name: String(x.ITEM_NAME || ''),
        revenue_yi:
          x.MAIN_BUSINESS_INCOME != null ? roundN(toNum(x.MAIN_BUSINESS_INCOME, 0) / 1e8, 2) : null,
        ratio_pct: x.MBI_RATIO != null ? roundN(toNum(x.MBI_RATIO, 0) * 100, 2) : null,
        gross_margin:
          x.GROSS_RPOFIT_RATIO != null ? roundN(toNum(x.GROSS_RPOFIT_RATIO, 0) * 100, 2) : null,
      }));
    const rawSh = Array.isArray(sh?.sdltgd) ? sh.sdltgd : [];
    shareholders = rawSh.slice(0, 10).map((x, idx) => ({
      rank: Number(x.HOLDER_RANK || idx + 1),
      name: String(x.HOLDER_NAME || ''),
      type: String(x.SHARES_TYPE || x.HOLDER_TYPE || ''),
      shares_wan: x.HOLD_NUM != null ? roundN(toNum(x.HOLD_NUM, 0) / 1e4, 1) : null,
      ratio_pct: roundN(toNum(x.FREE_HOLDNUM_RATIO), 2),
      change: formatShareChange(x.HOLD_NUM_CHANGE),
    }));
    const gdrs0 = sh?.gdrs?.[0];
    holderCount = gdrs0
      ? {
          date: String(gdrs0.END_DATE || '').slice(0, 10),
          holders: toNum(gdrs0.HOLDER_TOTAL_NUM),
          change_pct: roundN(toNum(gdrs0.TOTAL_NUM_RATIO), 2),
          avg_focus: String(gdrs0.HOLD_FOCUS || ''),
        }
      : null;
    capitalFlowDays = (fflow?.data?.klines || []).map((line) => {
      const p = String(line).split(',');
      return {
        day: String(p[0] || '').slice(5, 10),
        main_wan: roundN(toNum(p[1], 0) / 1e4, 0),
        small_wan: roundN(toNum(p[2], 0) / 1e4, 0),
        med_wan: roundN(toNum(p[3], 0) / 1e4, 0),
        large_wan: roundN(toNum(p[4], 0) / 1e4, 0),
        super_wan: roundN(toNum(p[5], 0) / 1e4, 0),
        main_pct: toNum(p[6], 0),
      };
    });
    if (!capitalFlowDays.length) {
      try {
        const cfArr = JSON.parse(
          await fetchText(
            `https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/MoneyFlow.ssl_qsfx_lscjfb?page=1&num=15&sort=opendate&asc=0&daima=${encodeURIComponent(sym)}`,
            { headers: SINA_HEADERS, timeoutMs: 3500, retries: 1 }
          )
        );
        if (Array.isArray(cfArr) && cfArr.length) {
          capitalFlowDays = cfArr
            .slice(0, 15)
            .reverse()
            .map((it) => {
              const sup = toNum(it.r0_net, 0) / 1e4;
              const lrg = toNum(it.r1_net, 0) / 1e4;
              const med = toNum(it.r2_net, 0) / 1e4;
              const sml = toNum(it.r3_net, 0) / 1e4;
              return {
                day: String(it.opendate || '').slice(5, 10),
                main_wan: roundN(sup + lrg, 0),
                super_wan: roundN(sup, 0),
                large_wan: roundN(lrg, 0),
                med_wan: roundN(med, 0),
                small_wan: roundN(sml, 0),
                main_pct: roundN(toNum(it.ratioamount, 0) * 100, 2),
              };
            });
        }
      } catch { /* optional */ }
    }
    announcements = (ann?.data?.list || []).slice(0, 8).map((a) => ({
      date: String(a.notice_date || '').slice(0, 10),
      title: String(a.title || ''),
      code: String(a.art_code || ''),
      column: a.columns?.[0]?.column_name || '公告',
      url: a.art_code ? `https://data.eastmoney.com/notices/detail/${raw6}/${a.art_code}.html` : '',
    }));
  } else if (isHkEq) {
    const [hkProf, hkFin, hkSh, hkAnn] = await Promise.all([
      fetchText(`https://emweb.securities.eastmoney.com/PC_HKF10/CompanyProfile/PageAjax?code=${hk5}`, {
        headers: EM_HEADERS,
        timeoutMs: 4500,
      })
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchText(
        `https://datacenter.eastmoney.com/securities/api/data/v1/get?reportName=RPT_HKF10_FN_MAININDICATOR&columns=ALL&filter=(SECURITY_CODE%3D%22${hk5}%22)&pageNumber=1&pageSize=8&sortTypes=-1&sortColumns=STD_REPORT_DATE&source=F10&client=PC`,
        { headers: EM_HEADERS, timeoutMs: 4500 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchText(
        `https://datacenter.eastmoney.com/securities/api/data/v1/get?reportName=RPT_HKF10_EQUITYCHG_HOLDER&columns=ALL&filter=(SECUCODE%3D%22${hk5}.HK%22)&pageNumber=1&pageSize=10&source=F10&client=PC`,
        { headers: EM_HEADERS, timeoutMs: 4500 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchText(
        `https://np-anotice-stock.eastmoney.com/api/security/ann?sr=-1&page_size=8&page_index=1&ann_type=H&stock_list=${hk5}`,
        { headers: EM_HEADERS, timeoutMs: 4000 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
    ]);
    const gszl = hkProf?.gszl || {};
    const zqzl = hkProf?.zqzl || {};
    overview = {
      ...overview,
      org_name: gszl.gsmc || gszl.ywmc || overview.org_name,
      industry: gszl.sshy || overview.industry || '港股主板',
      region: gszl.zcd || '中国香港',
      chairman: gszl.dsz || '',
      secretary: gszl.gsms || '',
      employees: toNum(String(gszl.gyrs || '').replace(/,/g, '')),
      list_date: zqzl.ssrq ? String(zqzl.ssrq).split(' ')[0].replace(/\//g, '-') : '',
      website: gszl.gswz || '',
      profile: String(gszl.gsjj || '').trim(),
    };
    financials = (hkFin?.result?.data || []).slice(0, 8).map((r) => ({
      report: String(r.REPORT_TYPE || String(r.STD_REPORT_DATE || '').slice(0, 10)).replace(/^20/, ''),
      revenue_yi: r.OPERATE_INCOME != null ? roundN(toNum(r.OPERATE_INCOME, 0) / 1e8, 2) : null,
      rev_yoy: roundN(toNum(r.OPERATE_INCOME_YOY), 2),
      profit_yi: r.HOLDER_PROFIT != null ? roundN(toNum(r.HOLDER_PROFIT, 0) / 1e8, 2) : null,
      profit_yoy: roundN(toNum(r.HOLDER_PROFIT_YOY), 2),
      roe: roundN(toNum(r.ROE_AVG ?? r.ROE_YEARLY), 2),
      gross_margin: roundN(toNum(r.GROSS_PROFIT_RATIO), 2),
      net_margin: roundN(toNum(r.NET_PROFIT_RATIO), 2),
      debt_ratio: roundN(toNum(r.DEBT_ASSET_RATIO), 2),
      eps: roundN(toNum(r.BASIC_EPS), 3),
      bps: roundN(toNum(r.BPS), 2),
      ocfps: roundN(toNum(r.PER_NETCASH_OPERATE), 2),
    }));
    const latestFin0 = hkFin?.result?.data?.[0];
    if (latestFin0) {
      if (!overview.total_cap_yi && latestFin0.TOTAL_MARKET_CAP) {
        overview.total_cap_yi = roundN(toNum(latestFin0.TOTAL_MARKET_CAP, 0) / 1e8, 1);
      }
      if (!overview.float_cap_yi && latestFin0.HKSK_MARKET_CAP) {
        overview.float_cap_yi = roundN(toNum(latestFin0.HKSK_MARKET_CAP, 0) / 1e8, 1);
      }
      overview.pe_ttm = overview.pe_ttm ?? roundN(toNum(latestFin0.PE_TTM), 2);
      overview.pb = overview.pb ?? roundN(toNum(latestFin0.PB_TTM), 2);
    }
    const seenHolders = new Set();
    for (const h of hkSh?.result?.data || []) {
      const hname = String(h.HOLDER_NAME || '').trim();
      if (!hname || seenHolders.has(hname)) continue;
      seenHolders.add(hname);
      shareholders.push({
        rank: shareholders.length + 1,
        name: hname,
        type: String(h.EQUITY_TYPE || h.SHARES_TYPE || '主要股东'),
        shares_wan: h.TOTAL_SHARES != null ? roundN(toNum(h.TOTAL_SHARES, 0) / 1e4, 1) : null,
        ratio_pct: roundN(toNum(h.TOTAL_SHARES_RATIO), 2),
        change: h.SHARES_CHG_RATIO ? `${h.SHARES_CHG_RATIO > 0 ? '+' : ''}${roundN(toNum(h.SHARES_CHG_RATIO), 2)}%` : '不变',
      });
      if (shareholders.length >= 10) break;
    }
    announcements = (hkAnn?.data?.list || []).slice(0, 8).map((a) => ({
      date: String(a.notice_date || '').slice(0, 10),
      title: String(a.title || ''),
      code: String(a.art_code || ''),
      column: a.columns?.[0]?.column_name || '港股公告',
      url: a.art_code ? `https://data.eastmoney.com/notices/detail/${hk5}/${a.art_code}.html` : '',
    }));
  } else if (isUsEq) {
    const [usOrg, usFin, yhSearch] = await Promise.all([
      fetchText(
        `https://datacenter.eastmoney.com/securities/api/data/v1/get?reportName=RPT_USF10_INFO_ORGPROFILE&columns=ALL&filter=(SECURITY_CODE%3D%22${encodeURIComponent(usTicker)}%22)&pageNumber=1&pageSize=1&source=SECURITIES&client=PC`,
        { headers: EM_HEADERS, timeoutMs: 4500 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchText(
        `https://datacenter.eastmoney.com/securities/api/data/v1/get?reportName=RPT_USF10_DATA_MAININDICATOR&columns=ALL&filter=(SECURITY_CODE%3D%22${encodeURIComponent(usTicker)}%22)&pageNumber=1&pageSize=8&sortTypes=-1&sortColumns=REPORT_DATE&source=SECURITIES&client=PC`,
        { headers: EM_HEADERS, timeoutMs: 4500 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchText(
        `https://query2.finance.yahoo.com/v1/finance/search?q=${encodeURIComponent(usTicker)}&quotesCount=0&newsCount=8`,
        { timeoutMs: 4000 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
    ]);
    const org0 = usOrg?.result?.data?.[0] || {};
    const finRows = usFin?.result?.data || [];
    const uf0 = finRows[0] || {};
    overview = {
      ...overview,
      name: org0.SECURITY_NAME_ABBR || overview.name,
      org_name: org0.ORG_NAME || org0.ORG_EN_ABBR || overview.org_name,
      industry: org0.BELONG_INDUSTRY || overview.industry || '美股核心',
      region: org0.BELONG_MARKET || '美股市场',
      chairman: org0.CHAIRMAN || '',
      employees: toNum(org0.EMP_NUM),
      list_date: String(org0.LISTING_DATE || org0.FOUND_DATE || '').slice(0, 10),
      website: org0.ORG_WEB || '',
      profile: String(org0.ORG_PROFILE || org0.MAIN_BUSINESS || '').trim(),
      total_cap_yi:
        uf0.TOTAL_MARKET_CAP != null
          ? roundN(toNum(uf0.TOTAL_MARKET_CAP, 0) / 1e8, 1)
          : overview.total_cap_yi,
      pe_ttm: overview.pe_ttm ?? roundN(toNum(uf0.PE_TTM), 2),
      pb: overview.pb ?? roundN(toNum(uf0.PB), 2),
      gross_margin: overview.gross_margin ?? roundN(toNum(uf0.SALE_GPR), 2),
      net_margin: overview.net_margin ?? roundN(toNum(uf0.SALE_NPR), 2),
    };
    financials = finRows.slice(0, 8).map((r) => ({
      report: String(r.REPORT_DATE || '').slice(0, 10),
      revenue_yi: r.TURNOVER != null ? roundN(toNum(r.TURNOVER, 0) / 1e8, 2) : null,
      rev_yoy: roundN(toNum(r.TURNOVER_YOY), 2),
      profit_yi: r.HOLDER_PROFIT != null ? roundN(toNum(r.HOLDER_PROFIT, 0) / 1e8, 2) : null,
      profit_yoy: roundN(toNum(r.HOLDER_PROFIT_YOY), 2),
      roe:
        toNum(r.PE_TTM) > 0 && toNum(r.PB) > 0
          ? roundN((toNum(r.PB) / toNum(r.PE_TTM)) * 100, 2)
          : null,
      gross_margin: roundN(toNum(r.SALE_GPR), 2),
      net_margin: roundN(toNum(r.SALE_NPR), 2),
      debt_ratio: roundN(toNum(r.DEBT_ASSET_RATIO), 2),
      eps: roundN(toNum(r.RATIO_EPS_TTM), 3),
      bps: roundN(toNum(r.BVPS), 2),
      ocfps: null,
    }));
    announcements = (yhSearch?.news || []).slice(0, 8).map((n) => ({
      date: n.providerPublishTime
        ? new Date(n.providerPublishTime * 1000).toISOString().slice(0, 10)
        : '',
      title: String(n.title || ''),
      code: '',
      column: String(n.publisher || '美股资讯'),
      url: String(n.link || ''),
    }));
  } else if (isCnEtf && raw6) {
    try {
      const etfHtml = await fetchText(
        `https://fundf10.eastmoney.com/FundArchivesDatas.aspx?type=jjcc&code=${raw6}&topline=10`,
        { headers: { 'User-Agent': UA, Referer: 'https://fundf10.eastmoney.com/' }, timeoutMs: 4500 }
      );
      segments = parseEtfTopHoldingsHtml(etfHtml);
      const titleM = etfHtml.match(/title='([^']+)'/i);
      if (titleM?.[1]) overview.org_name = titleM[1];
      overview.profile = `交易所交易开放式指数基金（ETF，代码 ${raw6}），下方列出最新季度披露的前十大重仓成分股及占净值比例。`;
    } catch { /* optional */ }
  }

  if (financials.length) {
    const latestFin = financials[0];
    if (overview.roe === null && latestFin.roe !== null) overview.roe = latestFin.roe;
    if (overview.gross_margin === null && latestFin.gross_margin !== null) {
      overview.gross_margin = latestFin.gross_margin;
    }
    if (overview.net_margin === null && latestFin.net_margin !== null) {
      overview.net_margin = latestFin.net_margin;
    }
    if (overview.debt_ratio === null && latestFin.debt_ratio !== null) {
      overview.debt_ratio = latestFin.debt_ratio;
    }
  }
  if (!overview.total_cap_yi && quote?.mcap_yi) {
    overview.total_cap_yi = quote.mcap_yi;
  }
  if (overview.pe_ttm === null && quote?.pe !== undefined && quote?.pe !== null) {
    overview.pe_ttm = quote.pe;
  }
  if (overview.roe === null && overview.pe_ttm > 0 && overview.pb > 0) {
    overview.roe = roundN((overview.pb / overview.pe_ttm) * 100, 2);
  }

  const valuationBand = computeValuationBand(histKl?.bars || [], overview.pe_ttm, overview.pb);

  let peers = [];
  try {
    if (isCnA && emCode) {
      const ia = JSON.parse(
        await fetchText(
          `https://emweb.securities.eastmoney.com/PC_HSF10/IndustryAnalysis/PageAjax?code=${emCode}`,
          { headers: EM_HEADERS, timeoutMs: 4500 }
        )
      );
      const gzMap = new Map();
      const dbMap = new Map();
      for (const g of ia?.gzbj || []) gzMap.set(String(g.CORRE_SECURITY_CODE || ''), g);
      for (const d of ia?.dbfxbj || []) dbMap.set(String(d.CORRE_SECURITY_CODE || ''), d);
      const avgG = gzMap.get('行业平均');
      const avgD = dbMap.get('行业平均') || dbMap.get('行业中值');
      const capMap = new Map();
      for (const s of [...(ia?.gsgm || []), ...(ia?.gsgm_zsz || []), ...(ia?.gsgm_yysr || [])]) {
        const k = String(s.CORRE_SECURITY_CODE || '');
        if (k && !capMap.has(k)) capMap.set(k, s);
        else if (k) capMap.set(k, { ...capMap.get(k), ...s });
      }
      const seenPeers = new Set();
      const rawCandidates = [
        ...(ia?.gsgm || []),
        ...(ia?.gsgm_zsz || []),
        ...(ia?.gzbj || []),
      ];
      for (const r of rawCandidates) {
        const ccode = String(r.CORRE_SECURITY_CODE || '');
        const cname = String(r.CORRE_SECURITY_NAME || ccode);
        const csec = String(r.CORRE_SECUCODE || '');
        if (!ccode || seenPeers.has(ccode) || cname === '行业平均' || cname === '行业中值') continue;
        seenPeers.add(ccode);
        const psym = csec.endsWith('.SH')
          ? `sh${ccode}`
          : /^(6)/.test(ccode)
            ? `sh${ccode}`
            : /^(8|4|920)/.test(ccode)
              ? `bj${ccode}`
              : `sz${ccode}`;
        const gm = capMap.get(ccode) || r;
        const gz = gzMap.get(ccode) || {};
        const db = dbMap.get(ccode) || {};
        peers.push({
          symbol: psym,
          code: ccode,
          name: cname,
          rank: toNum(gm.TOTAL_CAP_RANK) ?? peers.length + 1,
          mcap_yi: gm.TOTAL_CAP != null ? roundN(toNum(gm.TOTAL_CAP, 0) / 1e8, 1) : null,
          rev_yi: gm.TOTAL_OPERATEINCOME != null ? roundN(toNum(gm.TOTAL_OPERATEINCOME, 0) / 1e8, 2) : null,
          profit_yi: gm.NETPROFIT != null ? roundN(toNum(gm.NETPROFIT, 0) / 1e8, 2) : null,
          pe_ttm: roundN(toNum(gz.PE_TTM ?? gz.PE), 2),
          pe_fwd: roundN(toNum(gz.PE_1Y), 2),
          pb: roundN(toNum(gz.PB_MRQ ?? gz.PB), 2),
          peg: roundN(toNum(gz.PEG), 2),
          roe: roundN(toNum(db.ROEPJ_L1 ?? db.ROE_AVG), 2),
          is_self: psym === sym,
          is_avg: false,
        });
        if (peers.length >= 8) break;
      }
      const needTqSyms = peers
        .filter((p) => p.symbol && (p.pe_ttm == null || p.pb == null || p.mcap_yi == null))
        .map((p) => p.symbol);
      if (needTqSyms.length) {
        const tqMap = await fetchTencentCnQuotesMap(needTqSyms);
        for (const p of peers) {
          const q = tqMap[p.symbol];
          if (!q) continue;
          if (p.mcap_yi == null && q.mcap_yi != null) p.mcap_yi = roundN(q.mcap_yi, 1);
          if (p.pe_ttm == null && q.pe_ttm != null) p.pe_ttm = roundN(q.pe_ttm, 2);
          if (p.pb == null && q.pb != null) p.pb = roundN(q.pb, 2);
          if (p.roe == null && q.roe != null) p.roe = roundN(q.roe, 2);
        }
      }
      if (avgG && peers.length) {
        peers.push({
          symbol: '',
          code: 'AVG',
          name: '行业均值基准',
          rank: null,
          mcap_yi: ia?.gsgm_hypj?.[0]?.TOTAL_CAP
            ? roundN(toNum(ia.gsgm_hypj[0].TOTAL_CAP, 0) / 1e8, 1)
            : null,
          rev_yi: ia?.gsgm_hypj?.[0]?.TOTAL_OPERATEINCOME
            ? roundN(toNum(ia.gsgm_hypj[0].TOTAL_OPERATEINCOME, 0) / 1e8, 2)
            : null,
          profit_yi: ia?.gsgm_hypj?.[0]?.NETPROFIT
            ? roundN(toNum(ia.gsgm_hypj[0].NETPROFIT, 0) / 1e8, 2)
            : null,
          pe_ttm: roundN(toNum(avgG.PE_TTM), 2),
          pe_fwd: roundN(toNum(avgG.PE_1Y), 2),
          pb: roundN(toNum(avgG.PB_MRQ ?? avgG.PB), 2),
          peg: roundN(toNum(avgG.PEG), 2),
          roe: roundN(toNum(avgD?.ROEPJ_L1 ?? avgD?.ROE_AVG), 2),
          is_self: false,
          is_avg: true,
        });
      }
    } else if (isHkEq || isUsEq) {
      const peerScr = await fetchScreener(stateDir, {
        preset: isHkEq ? 'hk_hot' : 'us_hot',
      });
      peers = (peerScr?.rows || []).slice(0, 8).map((r, idx) => ({
        symbol: r.symbol,
        code: r.code,
        name: r.name,
        rank: idx + 1,
        mcap_yi: r.mcap_yi,
        rev_yi: null,
        profit_yi: null,
        pe_ttm: r.pe_ttm,
        pe_fwd: null,
        pb: r.pb,
        peg: null,
        roe: r.roe,
        is_self: r.symbol === sym,
        is_avg: false,
      }));
    }
  } catch { /* optional peer table */ }

  const out = {
    symbol: sym,
    quote,
    f5,
    overview,
    valuation_band: valuationBand,
    financials,
    segments,
    shareholders,
    holder_count: holderCount,
    capital_flow_days: capitalFlowDays,
    announcements,
    reports,
    peers,
  };
  if (!financials.length && !segments.length && !shareholders.length && !valuationBand) {
    const stale = lastGoodGet(ckey);
    if (stale?.financials?.length) {
      return { ...stale, quote, f5: f5 || stale.f5 };
    }
  }
  return cacheSet(ckey, out);
}

// ------------------------------------------------------------------ Market Review: 7x24 Telegraph, Limit-Up Ladder & Dragon-Tiger List

function formatIntTime(raw) {
  const s = String(raw || '').padStart(6, '0');
  if (s.length < 5) return '';
  return `${s.slice(0, 2)}:${s.slice(2, 4)}:${s.slice(4, 6)}`;
}

async function fetchTelegraphFeed() {
  const ckey = 'review:telegraph';
  const hit = cacheGet(ckey, 12000);
  if (hit) return hit;
  let items = [];
  try {
    const u =
      'https://np-weblist.eastmoney.com/comm/web/getFastNewsList?client=web&biz=web_724&fastColumn=102&sortEnd=&pageSize=40&req_trace=1';
    const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 4500 }));
    for (const it of j?.data?.fastNewsList || []) {
      const raw = String(it.summary || it.title || '').trim();
      if (!raw) continue;
      const bm = raw.match(/^【([^】]+)】([\s\S]*)$/);
      const title = bm ? bm[1].trim() : String(it.title || raw.slice(0, 36)).trim();
      const body = bm ? bm[2].trim() : raw;
      const showTime = String(it.showTime || '');
      const related = [];
      for (const st of it.stockList || []) {
        const sc = normalizeSync(st.code || st);
        if (sc && !related.includes(sc)) related.push(sc);
      }
      if (!related.length) {
        const cm = raw.match(/\b(60\d{4}|00\d{4}|30\d{4}|688\d{3})\b/);
        if (cm) related.push(normalizeSync(cm[1]));
      }
      const imp =
        Number(it.titleColor) > 0 ||
        /央行|降准|降息|证监会|国务院|美联储|涨停|突破|业绩|暴增|回购|重组|算力|半导体|人工智能/u.test(title);
      items.push({
        id: String(it.code || it.realSort || items.length),
        time: showTime.length >= 19 ? showTime.slice(11, 19) : showTime.slice(-8),
        date: showTime.slice(0, 10),
        title,
        body,
        important: imp,
        symbol: related[0] || '',
        related_symbols: related.slice(0, 3),
        source: '东财7×24',
      });
    }
  } catch { /* fallback to Sina 7x24 below */ }

  if (!items.length) {
    try {
      const u =
        'https://zhibo.sina.com.cn/api/zhibo/feed?page=1&page_size=40&zhibo_id=152&tag_id=0&dire=f&dpc=1';
      const j = JSON.parse(await fetchText(u, { headers: SINA_HEADERS, timeoutMs: 4500 }));
      for (const it of j?.result?.data?.feed?.list || []) {
        const raw = stripHtml(it.rich_text || '');
        if (!raw) continue;
        const bm = raw.match(/^【([^】]+)】([\s\S]*)$/);
        const title = bm ? bm[1].trim() : raw.slice(0, 38);
        const body = bm ? bm[2].trim() : raw;
        const ct = String(it.create_time || '');
        const imp =
          Number(it.is_focus) > 0 ||
          /央行|降准|降息|证监会|美联储|业绩|回购|重组|重大/u.test(raw);
        items.push({
          id: String(it.id || items.length),
          time: ct.length >= 19 ? ct.slice(11, 19) : ct,
          date: ct.slice(0, 10),
          title,
          body,
          important: imp,
          symbol: '',
          related_symbols: [],
          source: '新浪全球快讯',
        });
      }
    } catch { /* optional */ }
  }
  if (!items.length) {
    const stale = lastGoodGet(ckey);
    if (stale) return stale;
  }
  return cacheSet(ckey, { kind: 'telegraph', count: items.length, items });
}

async function fetchLimitUpReview() {
  const ckey = 'review:limitup';
  const hit = cacheGet(ckey, 20000);
  if (hit) return hit;

  let qdate = '';
  let ztPool = [];
  for (let back = 0; back <= 7; back++) {
    const d = new Date(Date.now() - back * 86400000);
    const wd = d.getDay();
    if (wd === 0 || wd === 6) continue;
    const ds = `${d.getFullYear()}${String(d.getMonth() + 1).padStart(2, '0')}${String(d.getDate()).padStart(2, '0')}`;
    try {
      const u = `https://push2ex.eastmoney.com/getTopicZTPool?ut=7eea3edcaed734bea9cbfc24409ed989&dpt=wz.ztzt&Pageindex=0&pagesize=120&sort=lbc%3Adesc&date=${ds}`;
      const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 4000 }));
      const pool = j?.data?.pool;
      if (Array.isArray(pool) && pool.length > 0) {
        qdate = ds;
        ztPool = pool;
        break;
      }
    } catch { /* try previous trading day */ }
  }

  let zbCount = 0;
  let dtCount = 0;
  if (qdate) {
    const [zbJ, dtJ] = await Promise.all([
      fetchText(
        `https://push2ex.eastmoney.com/getTopicZBPool?ut=7eea3edcaed734bea9cbfc24409ed989&dpt=wz.ztzt&Pageindex=0&pagesize=20&sort=fbt%3Aasc&date=${qdate}`,
        { headers: EM_HEADERS, timeoutMs: 3500 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchText(
        `https://push2ex.eastmoney.com/getTopicDTPool?ut=7eea3edcaed734bea9cbfc24409ed989&dpt=wz.ztzt&Pageindex=0&pagesize=20&sort=fund%3Aasc&date=${qdate}`,
        { headers: EM_HEADERS, timeoutMs: 3500 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
    ]);
    zbCount = Number(zbJ?.data?.tc || zbJ?.data?.pool?.length || 0);
    dtCount = Number(dtJ?.data?.tc || dtJ?.data?.pool?.length || 0);
  }

  const rows = ztPool.map((it) => {
    const code = String(it.c || '');
    const m = Number(it.m);
    const sym = m === 1 ? `sh${code}` : /^(920|8|4)/.test(code) ? `bj${code}` : `sz${code}`;
    const pxRaw = toNum(it.p, 0);
    const last = pxRaw > 500 ? roundN(pxRaw / 1000, 2) : pxRaw;
    const zttj = it.zttj;
    const stat =
      zttj && zttj.days && zttj.ct ? `${zttj.days}天${zttj.ct}板` : `${Number(it.lbc || 1)}板`;
    return {
      symbol: sym,
      code,
      name: String(it.n || code),
      last,
      change_pct: roundN(toNum(it.zdp, 10), 2),
      boards: Number(it.lbc || 1),
      stat,
      first_seal: formatIntTime(it.fbt),
      last_seal: formatIntTime(it.lbt),
      open_count: Number(it.zbc || 0),
      seal_yi: roundN(toNum(it.fund, 0) / 1e8, 2),
      amount_yi: roundN(toNum(it.amount, 0) / 1e8, 2),
      mcap_yi: roundN(toNum(it.ltsz, 0) / 1e8, 1),
      turnover_pct: roundN(toNum(it.hs, 0), 2),
      theme: String(it.hybk || '题材'),
    };
  });

  rows.sort((a, b) => b.boards - a.boards || (a.first_seal || '99').localeCompare(b.first_seal || '99'));
  const maxBoards = rows.reduce((mx, r) => Math.max(mx, r.boards), 0);
  const ladderMap = new Map();
  for (const r of rows) {
    if (r.boards >= 2) {
      const arr = ladderMap.get(r.boards) || [];
      arr.push({ symbol: r.symbol, name: r.name, code: r.code, theme: r.theme, stat: r.stat });
      ladderMap.set(r.boards, arr);
    }
  }
  const ladder = [...ladderMap.entries()]
    .sort((a, b) => b[0] - a[0])
    .map(([boards, items]) => ({ boards, count: items.length, items: items.slice(0, 12) }));

  const ztCount = rows.length;
  const sealRate = ztCount + zbCount > 0 ? roundN((ztCount / (ztCount + zbCount)) * 100, 1) : 0;
  const fmtDate = qdate ? `${qdate.slice(0, 4)}-${qdate.slice(4, 6)}-${qdate.slice(6, 8)}` : '';
  return cacheSet(ckey, {
    kind: 'limitup',
    date: fmtDate,
    zt_count: ztCount,
    dt_count: dtCount,
    zb_count: zbCount,
    seal_rate_pct: sealRate,
    max_boards: maxBoards,
    ladder,
    rows,
  });
}

async function fetchLhbReview() {
  const ckey = 'review:lhb';
  const hit = cacheGet(ckey, 30000);
  if (hit) return hit;
  const u =
    'https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_DAILYBILLBOARD_DETAILSNEW&columns=SECURITY_CODE,SECUCODE,SECURITY_NAME_ABBR,TRADE_DATE,EXPLAIN,CLOSE_PRICE,CHANGE_RATE,BILLBOARD_NET_AMT,BILLBOARD_BUY_AMT,BILLBOARD_SELL_AMT,ACCUM_AMOUNT,DEAL_NET_RATIO&pageNumber=1&pageSize=70&sortTypes=-1,-1&sortColumns=TRADE_DATE,BILLBOARD_NET_AMT&source=WEB&client=WEB';
  const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 5000 }));
  const seen = new Set();
  const rows = [];
  for (const it of j?.result?.data || []) {
    const sec = String(it.SECUCODE || '');
    const dt = String(it.TRADE_DATE || '').slice(0, 10);
    const dedup = `${sec}:${dt}`;
    if (!sec || seen.has(dedup)) continue;
    seen.add(dedup);
    const code = String(it.SECURITY_CODE || sec.split('.')[0]);
    const sym = sec.endsWith('.SH')
      ? `sh${code}`
      : sec.endsWith('.BJ')
        ? `bj${code}`
        : `sz${code}`;
    const explain = String(it.EXPLAIN || '');
    rows.push({
      symbol: sym,
      code,
      name: String(it.SECURITY_NAME_ABBR || code),
      date: dt,
      last: toNum(it.CLOSE_PRICE),
      change_pct: roundN(toNum(it.CHANGE_RATE, 0), 2),
      net_wan: roundN(toNum(it.BILLBOARD_NET_AMT, 0) / 1e4, 0),
      buy_wan: roundN(toNum(it.BILLBOARD_BUY_AMT, 0) / 1e4, 0),
      sell_wan: roundN(toNum(it.BILLBOARD_SELL_AMT, 0) / 1e4, 0),
      net_ratio_pct: roundN(toNum(it.DEAL_NET_RATIO, 0), 2),
      reason: explain,
      has_inst: /机构/u.test(explain),
    });
  }
  return cacheSet(ckey, {
    kind: 'lhb',
    date: rows[0]?.date || '',
    count: rows.length,
    rows,
  });
}

const RADAR_TYPE_MAP = {
  8201: { label: '火箭发射', bull: true },
  8202: { label: '快速反弹', bull: true },
  8193: { label: '大笔买入', bull: true },
  4:    { label: '封涨停板', bull: true },
  32:   { label: '打开跌停', bull: true },
  64:   { label: '有大买盘', bull: true },
  8207: { label: '竞价上涨', bull: true },
  8209: { label: '高开5日线', bull: true },
  8211: { label: '向上缺口', bull: true },
  8213: { label: '60日新高', bull: true },
  8215: { label: '60日大幅上涨', bull: true },
  8204: { label: '加速下跌', bull: false },
  8203: { label: '高台跳水', bull: false },
  8194: { label: '大笔卖出', bull: false },
  8:    { label: '封跌停板', bull: false },
  16:   { label: '打开涨停', bull: false },
  128:  { label: '有大卖盘', bull: false },
  8208: { label: '竞价下跌', bull: false },
  8212: { label: '向下缺口', bull: false },
  8214: { label: '60日新低', bull: false },
};

async function fetchMarketRadar(filterSym = '') {
  const ckey = 'review:radar';
  let base = cacheGet(ckey, 6000);
  if (!base) {
    const types = Object.keys(RADAR_TYPE_MAP).join(',');
    const u = `https://push2ex.eastmoney.com/getAllStockChanges?type=${types}&ut=7eea3edcaed734bea9cbfc24409ed989&pageindex=0&pagesize=64&dpt=wzchanges`;
    const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 4000 }));
    const items = (j?.data?.allstock || []).map((it, idx) => {
      const code = String(it.c || '');
      const m = Number(it.m);
      const sym = m === 1 ? `sh${code}` : /^(920|8|4)/.test(code) ? `bj${code}` : `sz${code}`;
      const meta = RADAR_TYPE_MAP[Number(it.t)] || { label: '盘口异动', bull: true };
      const parts = String(it.i || '').split(',');
      const v0 = toNum(parts[0]);
      const v1 = toNum(parts[1]);
      const v2 = toNum(parts[2]);
      let detail = '';
      if (Number(it.t) === 8193 || Number(it.t) === 8194 || Number(it.t) === 64 || Number(it.t) === 128) {
        const hands = v0 ? Math.round(v0 / 100) : null;
        detail = hands ? `${hands}手 · 价${v1 ?? ''}` : '';
      } else if (v1 !== null && Math.abs(v1) < 1.0) {
        detail = `${v1 >= 0 ? '+' : ''}${roundN(v1 * 100, 2)}%`;
      } else if (v0 !== null) {
        detail = `${roundN(v0, 2)}`;
      }
      if (v2 !== null && !detail) detail = `${roundN(v2, 2)}`;
      return {
        id: `${code}-${it.tm}-${idx}`,
        time: formatIntTime(it.tm),
        symbol: sym,
        code,
        name: String(it.n || code),
        tag: meta.label,
        bull: meta.bull,
        detail,
      };
    });
    base = cacheSet(ckey, { kind: 'radar', count: items.length, items });
  }
  if (filterSym) {
    const clean = String(filterSym).toLowerCase();
    const matched = base.items.filter((x) => x.symbol.toLowerCase() === clean);
    return { ...base, symbol_items: matched };
  }
  return base;
}

async function fetchMarginReview() {
  const ckey = 'review:margin';
  const hit = cacheGet(ckey, 60000);
  if (hit) return hit;
  const u =
    'https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPTA_RZRQ_LSHJ&columns=DIM_DATE,RZYE,RQYE,RZRQYE,RZJME&pageNumber=1&pageSize=45&sortTypes=-1&sortColumns=DIM_DATE';
  const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 5000 }));
  const rows = [];
  for (const it of j?.result?.data || []) {
    const tot = toNum(it.RZRQYE);
    const rz = toNum(it.RZYE);
    if (!tot || !rz) continue;
    rows.push({
      date: String(it.DIM_DATE || '').slice(0, 10),
      day: String(it.DIM_DATE || '').slice(5, 10),
      total_yi: roundN(tot / 1e8, 1),
      rz_yi: roundN(rz / 1e8, 1),
      rq_yi: roundN(toNum(it.RQYE, 0) / 1e8, 2),
      net_buy_yi: roundN(toNum(it.RZJME, 0) / 1e8, 2),
    });
  }
  const latest = rows[0] || {};
  return cacheSet(ckey, {
    kind: 'margin',
    date: latest.date || '',
    total_yi: latest.total_yi || 0,
    rz_yi: latest.rz_yi || 0,
    rq_yi: latest.rq_yi || 0,
    net_buy_yi: latest.net_buy_yi || 0,
    rows,
  });
}

async function fetchCapitalReview() {
  const ckey = 'review:capital';
  const hit = cacheGet(ckey, 45000);
  if (hit) return hit;
  const [blkJ, incJ] = await Promise.all([
    fetchText(
      'https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_DATA_BLOCKTRADE&columns=TRADE_DATE,SECURITY_CODE,SECUCODE,SECURITY_NAME_ABBR,CHANGE_RATE,CLOSE_PRICE,DEAL_PRICE,PREMIUM_RATIO,DEAL_VOLUME,DEAL_AMT,BUYER_NAME,SELLER_NAME&pageNumber=1&pageSize=35&sortTypes=-1,-1&sortColumns=TRADE_DATE,DEAL_AMT',
      { headers: EM_HEADERS, timeoutMs: 5000 }
    )
      .then((t) => JSON.parse(t))
      .catch(() => null),
    fetchText(
      'https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_SHARE_HOLDER_INCREASE&columns=SECURITY_CODE,SECURITY_NAME_ABBR,HOLDER_NAME,DIRECTION,CHANGE_NUM_SYMBOL,AFTER_CHANGE_RATE,NOTICE_DATE&pageNumber=1&pageSize=35&sortTypes=-1&sortColumns=NOTICE_DATE',
      { headers: EM_HEADERS, timeoutMs: 5000 }
    )
      .then((t) => JSON.parse(t))
      .catch(() => null),
  ]);
  const blockRows = (blkJ?.result?.data || []).map((it, idx) => {
    const code = String(it.SECURITY_CODE || '');
    const sec = String(it.SECUCODE || '');
    const sym = sec.endsWith('.SH') ? `sh${code}` : sec.endsWith('.BJ') ? `bj${code}` : `sz${code}`;
    return {
      id: `blk-${code}-${idx}`,
      date: String(it.TRADE_DATE || '').slice(0, 10),
      symbol: sym,
      code,
      name: String(it.SECURITY_NAME_ABBR || code),
      close: roundN(toNum(it.CLOSE_PRICE), 2),
      deal_price: roundN(toNum(it.DEAL_PRICE), 2),
      premium_pct: roundN(toNum(it.PREMIUM_RATIO, 0) * 100, 2),
      amt_wan: roundN(toNum(it.DEAL_AMT, 0) / 1e4, 0),
      buyer: String(it.BUYER_NAME || '—'),
      seller: String(it.SELLER_NAME || '—'),
    };
  });
  const holderRows = (incJ?.result?.data || []).map((it, idx) => {
    const code = String(it.SECURITY_CODE || '');
    const sec = String(it.SECUCODE || '');
    const sym = sec.endsWith('.SH')
      ? `sh${code}`
      : /^(6)/.test(code)
        ? `sh${code}`
        : /^(8|4|920)/.test(code)
          ? `bj${code}`
          : `sz${code}`;
    return {
      id: `inc-${code}-${idx}`,
      date: String(it.NOTICE_DATE || '').slice(0, 10),
      symbol: sym,
      code,
      name: String(it.SECURITY_NAME_ABBR || code),
      holder: String(it.HOLDER_NAME || '重要股东'),
      direction: String(it.DIRECTION || '变动'),
      change_shares: String(it.CHANGE_NUM_SYMBOL || '—'),
      after_pct: roundN(toNum(it.AFTER_CHANGE_RATE), 2),
    };
  });
  return cacheSet(ckey, {
    kind: 'capital',
    date: blockRows[0]?.date || holderRows[0]?.date || '',
    block_rows: blockRows,
    holder_rows: holderRows,
  });
}

async function fetchCalendarReview() {
  const ckey = 'review:calendar';
  const hit = cacheGet(ckey, 60000);
  if (hit) return hit;
  const u =
    'https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_PUBLIC_OP_NEWPREDICT&columns=SECURITY_CODE,SECUCODE,SECURITY_NAME_ABBR,NOTICE_DATE,REPORT_DATE,PREDICT_FINANCE,PREDICT_AMT_LOWER,PREDICT_AMT_UPPER,ADD_AMP_LOWER,ADD_AMP_UPPER,PREDICT_CONTENT,PREDICT_TYPE&pageNumber=1&pageSize=60&sortTypes=-1&sortColumns=NOTICE_DATE';
  const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 5000 }));
  const seen = new Set();
  const rows = [];
  for (const it of j?.result?.data || []) {
    const sec = String(it.SECUCODE || '');
    if (!sec || seen.has(sec)) continue;
    seen.add(sec);
    const code = String(it.SECURITY_CODE || sec.split('.')[0]);
    const sym = sec.endsWith('.SH') ? `sh${code}` : sec.endsWith('.BJ') ? `bj${code}` : `sz${code}`;
    const lo = toNum(it.ADD_AMP_LOWER);
    const hi = toNum(it.ADD_AMP_UPPER);
    const midPct = lo !== null && hi !== null ? roundN(0.5 * (lo + hi), 1) : lo ?? hi ?? null;
    const amtLo = it.PREDICT_AMT_LOWER != null ? roundN(toNum(it.PREDICT_AMT_LOWER, 0) / 1e8, 2) : null;
    const amtHi = it.PREDICT_AMT_UPPER != null ? roundN(toNum(it.PREDICT_AMT_UPPER, 0) / 1e8, 2) : null;
    rows.push({
      symbol: sym,
      code,
      name: String(it.SECURITY_NAME_ABBR || code),
      notice_date: String(it.NOTICE_DATE || '').slice(0, 10),
      report_period: String(it.REPORT_DATE || '').slice(0, 10),
      predict_type: String(it.PREDICT_TYPE || '预告'),
      yoy_pct: midPct,
      yoy_range:
        lo !== null && hi !== null
          ? `${lo >= 0 ? '+' : ''}${roundN(lo, 1)}% ~ ${hi >= 0 ? '+' : ''}${roundN(hi, 1)}%`
          : midPct !== null
            ? `${midPct >= 0 ? '+' : ''}${midPct}%`
            : '—',
      profit_range_yi:
        amtLo !== null && amtHi !== null ? `${amtLo} ~ ${amtHi}亿` : amtLo !== null ? `${amtLo}亿` : '—',
      summary: String(it.PREDICT_CONTENT || '').trim(),
    });
  }
  return cacheSet(ckey, {
    kind: 'calendar',
    date: rows[0]?.notice_date || '',
    count: rows.length,
    rows,
  });
}

async function fetchMacroReview() {
  const ckey = 'review:macro';
  const hit = cacheGet(ckey, 35000);
  if (hit) return hit;

  const [trJ, glJ, hsgtJ] = await Promise.all([
    fetchText(
      'https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPTA_WEB_TREASURYYIELD&columns=ALL&pageNumber=1&pageSize=35&sortTypes=-1&sortColumns=SOLAR_DATE',
      { headers: EM_HEADERS, timeoutMs: 5000 }
    )
      .then((t) => JSON.parse(t))
      .catch(() => null),
    fetchText(
      'https://push2.eastmoney.com/api/qt/ulist.np/get?fltt=2&fields=f12,f13,f14,f2,f3,f4,f15,f16,f18&secids=100.UDI,133.USDCNH,133.EURUSD,133.USDJPY,101.GC00Y,101.SI00Y,102.CL00Y,100.SPX,100.NDX,100.HSI',
      { headers: EM_HEADERS, timeoutMs: 4500 }
    )
      .then((t) => JSON.parse(t))
      .catch(() => null),
    fetchText(
      'https://push2.eastmoney.com/api/qt/kamt/get?fields1=f1,f2,f3,f4&fields2=f51,f52,f53,f54,f56,f58,f59,f60,f62,f63',
      { headers: EM_HEADERS, timeoutMs: 4500 }
    )
      .then((t) => JSON.parse(t))
      .catch(() => null),
  ]);

  const trData = Array.isArray(trJ?.result?.data) ? trJ.result.data : [];
  const latestCn = trData.find((r) => toNum(r.EMM00166466) !== null) || {};
  const latestUs = trData.find((r) => toNum(r.EMG00001310) !== null) || {};
  const cn10y = roundN(toNum(latestCn.EMM00166466), 4);
  const cn2y = roundN(toNum(latestCn.EMM00588704), 4);
  const cn30y = roundN(toNum(latestCn.EMM00166469), 4);
  const us10y = roundN(toNum(latestUs.EMG00001310), 3);
  const us2y = roundN(toNum(latestUs.EMG00001306), 3);
  const us30y = roundN(toNum(latestUs.EMG00001312), 3);
  const spreadBp =
    cn10y !== null && us10y !== null ? Math.round((us10y - cn10y) * 100) : null;

  let lastUs10 = us10y;
  const yieldSeries = [];
  for (const r of [...trData].reverse()) {
    const c10 = toNum(r.EMM00166466);
    const u10 = toNum(r.EMG00001310);
    if (u10 !== null) lastUs10 = u10;
    if (c10 === null && lastUs10 === null) continue;
    yieldSeries.push({
      date: String(r.SOLAR_DATE || '').slice(0, 10),
      day: String(r.SOLAR_DATE || '').slice(5, 10),
      cn10y: c10 !== null ? roundN(c10, 4) : cn10y,
      us10y: lastUs10 !== null ? roundN(lastUs10, 3) : us10y,
      spread_bp:
        c10 !== null && lastUs10 !== null ? Math.round((lastUs10 - c10) * 100) : spreadBp,
    });
  }

  const catMap = {
    UDI: { cat: '汇率与美元', sym: '' },
    USDCNH: { cat: '汇率与美元', sym: 'yh_USDCNH=X' },
    EURUSD: { cat: '汇率与美元', sym: '' },
    USDJPY: { cat: '汇率与美元', sym: '' },
    GC00Y: { cat: '大宗与避险', sym: 'hf_GC' },
    SI00Y: { cat: '大宗与避险', sym: 'hf_SI' },
    CL00Y: { cat: '大宗与避险', sym: 'hf_CL' },
    SPX: { cat: '全球股指', sym: 'yh_^GSPC' },
    NDX: { cat: '全球股指', sym: 'yh_^IXIC' },
    HSI: { cat: '全球股指', sym: 'hkHSI' },
  };
  const assets = (glJ?.data?.diff || [])
    .filter((it) => Number.isFinite(toNum(it.f2)))
    .map((it) => {
      const code = String(it.f12 || '');
      const meta = catMap[code] || { cat: '宏观资产', sym: '' };
      return {
        code,
        symbol: meta.sym,
        category: meta.cat,
        name: String(it.f14 || code),
        last: roundN(toNum(it.f2), 4),
        change: roundN(toNum(it.f4), 4),
        change_pct: roundN(toNum(it.f3), 2),
        high: roundN(toNum(it.f15), 4),
        low: roundN(toNum(it.f16), 4),
      };
    });

  const hd = hsgtJ?.data || {};
  const northTurnYi = roundN(
    (toNum(hd?.hk2sh?.buySellAmt, 0) + toNum(hd?.hk2sz?.buySellAmt, 0)) / 1e4,
    2
  );
  const southNetYi = roundN(
    (toNum(hd?.sh2hk?.netBuyAmt, 0) + toNum(hd?.sz2hk?.netBuyAmt, 0)) / 1e4,
    2
  );
  const southTurnYi = roundN(
    (toNum(hd?.sh2hk?.buySellAmt, 0) + toNum(hd?.sz2hk?.buySellAmt, 0)) / 1e4,
    2
  );

  return cacheSet(ckey, {
    kind: 'macro',
    date: String(latestCn.SOLAR_DATE || hd?.sh2hk?.date2 || '').slice(0, 10),
    cn2y,
    cn10y,
    cn30y,
    us2y,
    us10y,
    us30y,
    spread_bp: spreadBp,
    north_turnover_yi: northTurnYi,
    south_net_yi: southNetYi,
    south_turnover_yi: southTurnYi,
    yield_series: yieldSeries,
    assets,
  });
}

async function fetchReviewDispatch(kind = 'telegraph') {
  if (kind === 'limitup') return await fetchLimitUpReview();
  if (kind === 'lhb') return await fetchLhbReview();
  if (kind === 'radar') return await fetchMarketRadar();
  if (kind === 'margin') return await fetchMarginReview();
  if (kind === 'capital') return await fetchCapitalReview();
  if (kind === 'calendar') return await fetchCalendarReview();
  if (kind === 'macro') return await fetchMacroReview();
  return await fetchTelegraphFeed();
}

// ------------------------------------------------------------------ Options Math (Black-76 / BS)

function erfApprox(x) {
  const sign = x >= 0 ? 1 : -1;
  const a = Math.abs(x);
  const t = 1.0 / (1.0 + 0.3275911 * a);
  const y =
    1.0 -
    (((((1.061405429 * t - 1.453152027) * t + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t) *
      Math.exp(-a * a);
  return sign * y;
}

function normCdf(x) {
  return 0.5 * (1.0 + erfApprox(x / Math.SQRT2));
}

function normPdf(x) {
  return Math.exp(-0.5 * x * x) / Math.sqrt(2.0 * Math.PI);
}

function bsGreeks(S, K, T, r, sigma, side) {
  if (!(S > 0 && K > 0 && T > 0 && sigma > 0.001)) {
    return { delta: null, gamma: null, theta: null, vega: null };
  }
  const sqrtT = Math.sqrt(T);
  const d1 = (Math.log(S / K) + (r + 0.5 * sigma * sigma) * T) / (sigma * sqrtT);
  const d2 = d1 - sigma * sqrtT;
  const pdf1 = normPdf(d1);
  const delta = side === 'C' ? normCdf(d1) : normCdf(d1) - 1.0;
  const gamma = pdf1 / (S * sigma * sqrtT);
  const vega = (S * pdf1 * sqrtT) / 100.0;
  const thetaAnnual =
    side === 'C'
      ? -(S * pdf1 * sigma) / (2 * sqrtT) - r * K * Math.exp(-r * T) * normCdf(d2)
      : -(S * pdf1 * sigma) / (2 * sqrtT) + r * K * Math.exp(-r * T) * normCdf(-d2);
  return {
    delta: roundN(delta, 4),
    gamma: roundN(gamma, 4),
    theta: roundN(thetaAnnual / 365.0, 4),
    vega: roundN(vega, 4),
  };
}

function bsPrice(S, K, T, r, sigma, side) {
  const sqrtT = Math.sqrt(T);
  const d1 = (Math.log(S / K) + (r + 0.5 * sigma * sigma) * T) / (sigma * sqrtT);
  const d2 = d1 - sigma * sqrtT;
  const df = Math.exp(-r * T);
  return side === 'C' ? S * normCdf(d1) - K * df * normCdf(d2) : K * df * normCdf(-d2) - S * normCdf(-d1);
}

function solveImpliedVol(price, S, K, T, side, r = 0.02) {
  if (!(price > 0 && S > 0 && K > 0 && T > 0)) return null;
  const intrinsic = side === 'C' ? Math.max(0, S - K * Math.exp(-r * T)) : Math.max(0, K * Math.exp(-r * T) - S);
  if (price <= intrinsic + 1e-5) return null;
  let lo = 0.01;
  let hi = 4.0;
  if (bsPrice(S, K, T, r, hi, side) < price) return null;
  for (let i = 0; i < 48; i++) {
    const mid = 0.5 * (lo + hi);
    if (bsPrice(S, K, T, r, mid, side) < price) lo = mid;
    else hi = mid;
  }
  return roundN(0.5 * (lo + hi) * 100, 2);
}

// ------------------------------------------------------------------ Multi-Market Options Chains

const ETF_OPTION_TARGETS = {
  '510050': { cate: '50ETF', name: '华夏上证50ETF期权', spotSym: 'sh510050', mult: 10000 },
  '510300': { cate: '300ETF', name: '华泰柏瑞沪深300ETF期权', spotSym: 'sh510300', mult: 10000 },
  '159919': { cate: '300ETF', name: '嘉实沪深300ETF期权(深)', spotSym: 'sz159919', mult: 10000 },
  '510500': { cate: '500ETF', name: '南方中证500ETF期权', spotSym: 'sh510500', mult: 10000 },
  '159922': { cate: '500ETF', name: '嘉实中证500ETF期权(深)', spotSym: 'sz159922', mult: 10000 },
  '159915': { cate: '300ETF', name: '易方达创业板ETF期权', spotSym: 'sz159915', mult: 10000 },
  '588000': { cate: '科创50', name: '华夏科创50ETF期权', spotSym: 'sh588000', mult: 10000 },
  '588080': { cate: '科创板50', name: '易方达科创50ETF期权', spotSym: 'sh588080', mult: 10000 },
  '159901': { cate: '300ETF', name: '易方达深证100ETF期权', spotSym: 'sz159901', mult: 10000 },
};

const CFFEX_OPTION_TARGETS = {
  io: { name: '沪深300股指期权 (IO)', spotSym: 'sh000300', mult: 100 },
  mo: { name: '中证1000股指期权 (MO)', spotSym: 'sh000852', mult: 100 },
  ho: { name: '上证50股指期权 (HO)', spotSym: 'sh000016', mult: 100 },
};

const SHFE_OPTION_TARGETS = {
  au: { name: '沪金期权', shfeName: '黄金期权', futPrefix: 'nf_AU', mult: 1000 },
  ag: { name: '沪银期权', shfeName: '白银期权', futPrefix: 'nf_AG', mult: 15 },
  cu: { name: '沪铜期权', shfeName: '铜期权', futPrefix: 'nf_CU', mult: 5 },
  al: { name: '沪铝期权', shfeName: '铝期权', futPrefix: 'nf_AL', mult: 5 },
  rb: { name: '螺纹钢期权', shfeName: '螺纹钢期权', futPrefix: 'nf_RB', mult: 10 },
  sc: { name: '原油期权', shfeName: '原油期权', futPrefix: 'nf_SC', mult: 1000 },
};

const OPTION_PRESETS = [
  { id: '510050', label: '50ETF', group: 'CN-ETF' },
  { id: '510300', label: '300ETF沪', group: 'CN-ETF' },
  { id: '159919', label: '300ETF深', group: 'CN-ETF' },
  { id: '510500', label: '500ETF沪', group: 'CN-ETF' },
  { id: '159922', label: '500ETF深', group: 'CN-ETF' },
  { id: '159915', label: '创业板ETF', group: 'CN-ETF' },
  { id: '588000', label: '科创50', group: 'CN-ETF' },
  { id: '588080', label: '科创50易', group: 'CN-ETF' },
  { id: '159901', label: '深100ETF', group: 'CN-ETF' },
  { id: 'io', label: 'IO沪深300', group: 'CN-IDX' },
  { id: 'mo', label: 'MO中证1000', group: 'CN-IDX' },
  { id: 'ho', label: 'HO上证50', group: 'CN-IDX' },
  { id: 'au', label: 'AU沪金', group: 'CN-CMD' },
  { id: 'ag', label: 'AG沪银', group: 'CN-CMD' },
  { id: 'cu', label: 'CU沪铜', group: 'CN-CMD' },
  { id: 'al', label: 'AL沪铝', group: 'CN-CMD' },
  { id: 'rb', label: 'RB螺纹', group: 'CN-CMD' },
  { id: 'sc', label: 'SC原油', group: 'CN-CMD' },
  { id: 'SPY', label: 'SPY标普', group: 'US' },
  { id: 'QQQ', label: 'QQQ纳指', group: 'US' },
  { id: 'NVDA', label: 'NVDA', group: 'US' },
  { id: 'AAPL', label: 'AAPL', group: 'US' },
  { id: 'TSLA', label: 'TSLA', group: 'US' },
  { id: 'MSFT', label: 'MSFT', group: 'US' },
  { id: 'AMD', label: 'AMD', group: 'US' },
  { id: 'META', label: 'META', group: 'US' },
];

let yahooCrumbState = { cookie: '', crumb: '', ts: 0 };

async function getYahooCrumb() {
  if (yahooCrumbState.crumb && Date.now() - yahooCrumbState.ts < 20 * 60 * 1000) {
    return yahooCrumbState;
  }
  const r0 = await fetch('https://fc.yahoo.com', { redirect: 'manual', headers: { 'User-Agent': UA } });
  const rawCookies = r0.headers.getSetCookie ? r0.headers.getSetCookie() : [r0.headers.get('set-cookie') || ''];
  const cookie = rawCookies.map((c) => c.split(';')[0]).filter(Boolean).join('; ');
  const r1 = await fetch('https://query2.finance.yahoo.com/v1/test/getcrumb', {
    headers: { 'User-Agent': UA, Cookie: cookie },
  });
  if (!r1.ok) throw new Error(`Yahoo crumb HTTP ${r1.status}`);
  const crumb = (await r1.text()).trim();
  yahooCrumbState = { cookie, crumb, ts: Date.now() };
  return yahooCrumbState;
}

async function fetchEtfOptionChain(code, reqExpiry) {
  const cfg = ETF_OPTION_TARGETS[code];
  const metaUrl = `https://stock.finance.sina.com.cn/futures/api/openapi.php/StockOptionService.getStockName?exchange=null&cate=${encodeURIComponent(cfg.cate)}`;
  const metaJson = JSON.parse(await fetchText(metaUrl, { headers: SINA_HEADERS }));
  const months = [...new Set((metaJson?.result?.data?.contractMonth || []).filter(Boolean))];
  if (!months.length) throw new Error(`${cfg.name} 暂无可用期权月份`);
  const expiry = reqExpiry && months.includes(reqExpiry) ? reqExpiry : months[0];
  const ym = expiry.replace('-', '').slice(2); // 2027-01 -> 2701

  const listTxt = await fetchText(`https://hq.sinajs.cn/list=OP_UP_${code}${ym},OP_DOWN_${code}${ym}`, {
    headers: SINA_HEADERS,
    encoding: 'gb18030',
  });
  const callIds = ((listTxt.match(/hq_str_OP_UP_[^=]+="([^"]*)"/) || [])[1] || '')
    .split(',')
    .filter((x) => x.startsWith('CON_OP_'));
  const putIds = ((listTxt.match(/hq_str_OP_DOWN_[^=]+="([^"]*)"/) || [])[1] || '')
    .split(',')
    .filter((x) => x.startsWith('CON_OP_'));
  const allOp = [...new Set([...callIds, ...putIds])];
  const allQuery = [...allOp, ...allOp.map((x) => x.replace('CON_OP_', 'CON_SO_')), cfg.spotSym];

  const chunks = [];
  for (let i = 0; i < allQuery.length; i += 70) {
    chunks.push(allQuery.slice(i, i + 70));
  }
  const rawTexts = await Promise.all(
    chunks.map((ch) =>
      fetchText(`https://hq.sinajs.cn/list=${ch.join(',')}`, { headers: SINA_HEADERS, encoding: 'gb18030' })
    )
  );
  const fullTxt = rawTexts.join('\n');
  const kv = {};
  const re = /var hq_str_([^=]+)="([^"]*)";/g;
  let m;
  while ((m = re.exec(fullTxt)) !== null) kv[m[1].trim()] = m[2];

  const spotRow = kv[cfg.spotSym] ? parseSinaRow(cfg.spotSym, kv[cfg.spotSym].split(',')) : null;
  const spot = spotRow?.last || null;
  const callSet = new Set(callIds);
  const byStrike = new Map();
  let daysLeft = 30;

  for (const opId of allOp) {
    const opRaw = kv[opId];
    if (!opRaw) continue;
    const f = opRaw.split(',');
    const sf = (kv[opId.replace('CON_OP_', 'CON_SO_')] || '').split(',');
    const strike = toNum(f[7]);
    if (strike === null) continue;
    // Skip adjusted 'A' contracts if standard 'M' contract already exists at same strike
    const flag = f[43] || '';
    const side = callSet.has(opId) ? 'C' : 'P';
    const key = strike.toFixed(4);
    const row = byStrike.get(key) || { strike };
    if (row[`${side}_code`] && flag === 'A') continue;
    if (toNum(f[47]) !== null) daysLeft = Math.max(1, toNum(f[47]));
    const lastPx = toNum(f[2]);
    const T = Math.max(1, daysLeft) / 365.0;
    const solvedIv = spot && lastPx ? solveImpliedVol(lastPx, spot, strike, T, side, 0.02) : null;
    row[`${side}_code`] = `op_${opId.slice(7)}`;
    row[`${side}_name`] = f[37] || opId;
    row[`${side}_last`] = lastPx;
    row[`${side}_bid`] = toNum(f[1]);
    row[`${side}_ask`] = toNum(f[3]);
    row[`${side}_chg_pct`] = toNum(f[6], 0);
    row[`${side}_oi`] = toNum(f[5], 0);
    row[`${side}_vol`] = toNum(f[41], 0);
    row[`${side}_iv`] = solvedIv;
    row[`${side}_delta`] = toNum(sf[5]);
    row[`${side}_gamma`] = toNum(sf[6]);
    row[`${side}_theta`] = toNum(sf[7]);
    row[`${side}_vega`] = toNum(sf[8]);
    byStrike.set(key, row);
  }

  const rows = [...byStrike.values()].sort((a, b) => a.strike - b.strike);
  return finalizeOptionChain({
    underlying: code,
    name: cfg.name,
    market: 'CN-ETF',
    multiplier: cfg.mult,
    spot,
    expiries: months,
    expiry,
    days_left: daysLeft,
    rows,
  });
}

async function fetchCffexOptionChain(prefix, reqExpiry) {
  const cfg = CFFEX_OPTION_TARGETS[prefix];
  const html = await fetchText(`https://stock.finance.sina.com.cn/futures/view/optionsCffexDP.php/${prefix}/cffex`, {
    headers: SINA_HEADERS,
  });
  const re = new RegExp(`\\b${prefix}\\d{4}\\b`, 'gi');
  const months = [...new Set((html.match(re) || []).map((x) => x.toLowerCase()))];
  if (!months.length) throw new Error(`${cfg.name} 未获取到合约月份`);
  const expiry = reqExpiry && months.includes(reqExpiry.toLowerCase()) ? reqExpiry.toLowerCase() : months[0];

  const url = `https://stock.finance.sina.com.cn/futures/api/openapi.php/OptionService.getOptionData?type=futures&product=${prefix}&exchange=cffex&pinzhong=${expiry}`;
  const txt = await fetchText(url, { headers: SINA_HEADERS });
  const obj = JSON.parse(txt.slice(txt.indexOf('{'), txt.lastIndexOf('}') + 1));
  const data = obj?.result?.data || {};
  const qmap = await fetchQuotesMap([cfg.spotSym]);
  const spot = qmap[cfg.spotSym]?.last || null;

  const yy = 2000 + Number(expiry.slice(2, 4));
  const mm = Number(expiry.slice(4, 6));
  const d1 = new Date(yy, mm - 1, 1);
  const firstFri = 1 + ((5 - d1.getDay() + 7) % 7);
  const expDate = new Date(yy, mm - 1, firstFri + 14);
  const daysLeft = Math.max(1, Math.round((expDate.getTime() - Date.now()) / 86400000));
  const T = daysLeft / 365.0;

  const byStrike = new Map();
  for (const [side, arr] of [
    ['C', data.up || []],
    ['P', data.down || []],
  ]) {
    for (const r of arr) {
      const symTag = String(r[8] || r[7] || '').trim();
      const mStrike = symTag.match(/[CP](\d+(?:\.\d+)?)$/i);
      const strike = (r.length >= 9 ? toNum(r[7]) : null) ?? (mStrike ? Number(mStrike[1]) : null);
      if (strike === null) continue;
      const last = toNum(r[2]);
      const chgPct = roundN(toNum(r[6], 0), 2);
      const refPx = last ?? (toNum(r[1]) !== null && toNum(r[3]) !== null ? 0.5 * (toNum(r[1]) + toNum(r[3])) : null);
      const iv = spot && refPx ? solveImpliedVol(refPx, spot, strike, T, side, 0.02) : null;
      const g = spot && iv ? bsGreeks(spot, strike, T, 0.02, iv / 100.0, side) : {};
      const row = byStrike.get(strike) || { strike };
      row[`${side}_code`] = `op_${expiry}${side}${strike}`;
      row[`${side}_name`] = `${expiry.toUpperCase()}-${side}-${strike}`;
      row[`${side}_last`] = last;
      row[`${side}_bid`] = toNum(r[1]);
      row[`${side}_ask`] = toNum(r[3]);
      row[`${side}_chg_pct`] = chgPct;
      row[`${side}_oi`] = toNum(r[5], 0);
      row[`${side}_vol`] = toNum(r[0], 0);
      row[`${side}_iv`] = iv;
      row[`${side}_delta`] = g.delta ?? null;
      row[`${side}_gamma`] = g.gamma ?? null;
      row[`${side}_theta`] = g.theta ?? null;
      row[`${side}_vega`] = g.vega ?? null;
      byStrike.set(strike, row);
    }
  }
  return finalizeOptionChain({
    underlying: prefix,
    name: cfg.name,
    market: 'CN-IDX',
    multiplier: cfg.mult,
    spot,
    expiries: months,
    expiry,
    days_left: daysLeft,
    rows: [...byStrike.values()].sort((a, b) => a.strike - b.strike),
  });
}

async function fetchShfeOptionChain(prefix, reqExpiry) {
  const cfg = SHFE_OPTION_TARGETS[prefix];
  let insts = null;
  let tradeDay = '';
  const d = new Date();
  for (let tries = 0; tries < 10; tries++) {
    const wd = d.getDay();
    if (wd !== 0 && wd !== 6) {
      const ds = `${d.getFullYear()}${String(d.getMonth() + 1).padStart(2, '0')}${String(d.getDate()).padStart(2, '0')}`;
      try {
        const raw = JSON.parse(
          await fetchText(`https://www.shfe.com.cn/data/tradedata/option/dailydata/kx${ds}.dat`, {
            headers: SHFE_HEADERS,
          })
        );
        const list = (raw?.o_curinstrument || []).filter(
          (r) => String(r.PRODUCTNAME || '').trim() === cfg.shfeName && toNum(r.CLOSEPRICE, 0) > 0
        );
        if (list.length > 0) {
          insts = raw.o_curinstrument;
          tradeDay = ds;
          break;
        }
      } catch { /* try prior day */ }
    }
    d.setDate(d.getDate() - 1);
  }
  if (!insts) throw new Error(`${cfg.name} 最近交易日无结算数据`);

  const monthCounts = new Map();
  const parsed = [];
  for (const r of insts) {
    if (String(r.PRODUCTNAME || '').trim() !== cfg.shfeName) continue;
    const id = String(r.INSTRUMENTID || '').trim();
    const m = id.match(/^([a-z]+)(\d{4})([CP])(\d+(?:\.\d+)?)$/i);
    if (!m) continue;
    const mon = `${m[1].toLowerCase()}${m[2]}`;
    monthCounts.set(mon, (monthCounts.get(mon) || 0) + toNum(r.OPENINTEREST, 0));
    parsed.push({ mon, side: m[3].toUpperCase(), strike: Number(m[4]), raw: r, id });
  }
  const months = [...monthCounts.entries()].sort((a, b) => b[1] - a[1]).map((e) => e[0]).slice(0, 6);
  const expiry = reqExpiry && months.includes(reqExpiry.toLowerCase()) ? reqExpiry.toLowerCase() : months[0];
  const futSym = `${cfg.futPrefix}${expiry.slice(2).toUpperCase()}`;
  const qmap = await fetchQuotesMap([futSym]);
  const spot = qmap[futSym]?.last || null;
  const T = 30 / 365.0;

  const byStrike = new Map();
  for (const it of parsed) {
    if (it.mon !== expiry) continue;
    const row = byStrike.get(it.strike) || { strike: it.strike };
    const last = toNum(it.raw.CLOSEPRICE) || toNum(it.raw.SETTLEMENTPRICE);
    const iv = spot && last ? solveImpliedVol(last, spot, it.strike, T, it.side, 0.02) : null;
    row[`${it.side}_code`] = `op_${it.id}`;
    row[`${it.side}_name`] = it.id.toUpperCase();
    row[`${it.side}_last`] = last;
    row[`${it.side}_bid`] = toNum(it.raw.SETTLEMENTPRICE);
    row[`${it.side}_ask`] = last;
    row[`${it.side}_chg_pct`] = 0;
    row[`${it.side}_oi`] = toNum(it.raw.OPENINTEREST, 0);
    row[`${it.side}_vol`] = toNum(it.raw.VOLUME, 0);
    row[`${it.side}_iv`] = iv;
    row[`${it.side}_delta`] = toNum(it.raw.DELTA);
    byStrike.set(it.strike, row);
  }
  return finalizeOptionChain({
    underlying: prefix,
    name: `${cfg.name} (${tradeDay})`,
    market: 'CN-CMD',
    multiplier: cfg.mult,
    spot,
    expiries: months,
    expiry,
    days_left: 30,
    rows: [...byStrike.values()].sort((a, b) => a.strike - b.strike),
  });
}

const US_ETF_SET = new Set(['SPY', 'QQQ', 'IWM', 'DIA', 'TLT', 'GLD', 'SLV', 'SOXX', 'SMH', 'XLF', 'XLE', 'FXI', 'KWEB']);

function parseNasdaqNum(v) {
  if (v === null || v === undefined) return null;
  const s = String(v).replace(/[$,%\s,]/g, '');
  if (!s || s === '--' || s === 'N/A') return null;
  const n = Number(s);
  return Number.isFinite(n) ? n : null;
}

async function fetchNasdaqOptionChain(ticker, reqExpiry) {
  const sym = ticker.replace(/^yh_/i, '').toUpperCase();
  let asset = US_ETF_SET.has(sym) ? 'etf' : 'stocks';
  const headers = {
    Accept: 'application/json, text/plain, */*',
    Origin: 'https://www.nasdaq.com',
    Referer: 'https://www.nasdaq.com/',
  };
  const todayIso = new Date().toISOString().slice(0, 10);
  const farIso = new Date(Date.now() + 760 * 86400000).toISOString().slice(0, 10);
  const expKey = `nq_exps:${sym}`;
  let knownExpiries = cacheGet(expKey, 300000);

  let url =
    reqExpiry && /^\d{4}-\d{2}-\d{2}$/.test(reqExpiry)
      ? `https://api.nasdaq.com/api/quote/${encodeURIComponent(sym)}/option-chain?assetclass=${asset}&limit=400&fromdate=${reqExpiry}&todate=${reqExpiry}&money=all`
      : `https://api.nasdaq.com/api/quote/${encodeURIComponent(sym)}/option-chain?assetclass=${asset}&limit=1200&fromdate=${todayIso}&todate=${farIso}&money=all`;
  let payload = JSON.parse(await fetchText(url, { headers, timeoutMs: 6000 }));
  if (!payload?.data?.table?.rows?.length && asset === 'stocks') {
    asset = 'etf';
    url = url.replace('assetclass=stocks', 'assetclass=etf');
    payload = JSON.parse(await fetchText(url, { headers, timeoutMs: 6000 }));
  }
  const data = payload?.data;
  const rawRows = data?.table?.rows || [];
  if (!rawRows.length) throw new Error(`Nasdaq 无 ${sym} 期权链数据`);

  const qmap = await fetchQuotesMap([`yh_${sym}`]);
  let spot = qmap[`yh_${sym}`]?.last ?? null;
  if (!spot && data?.lastTrade) {
    const m = String(data.lastTrade).match(/\$([0-9.,]+)/);
    if (m) spot = parseNasdaqNum(m[1]);
  }

  const groups = new Map();
  let curGroup = '';
  for (const r of rawRows) {
    if (r.expirygroup) {
      const dt = new Date(r.expirygroup + ' UTC');
      curGroup = !Number.isNaN(dt.getTime()) ? dt.toISOString().slice(0, 10) : r.expirygroup;
      if (!groups.has(curGroup)) groups.set(curGroup, []);
      continue;
    }
    const strike = parseNasdaqNum(r.strike);
    if (strike === null || !curGroup) continue;
    if (!groups.has(curGroup)) groups.set(curGroup, []);
    groups.get(curGroup).push({ ...r, strikeNum: strike });
  }
  const parsedExps = [...groups.keys()];
  if (!reqExpiry && parsedExps.length > 1) {
    knownExpiries = cacheSet(expKey, parsedExps);
  }
  const expiries = knownExpiries && knownExpiries.length >= parsedExps.length ? knownExpiries : parsedExps;
  const expiry = reqExpiry && groups.has(reqExpiry) ? reqExpiry : parsedExps[0] || expiries[0] || '';
  let selectedRows = groups.get(expiry) || [];
  if (!reqExpiry && expiry && selectedRows.length < 18) {
    try {
      const fullFirst = JSON.parse(
        await fetchText(
          `https://api.nasdaq.com/api/quote/${encodeURIComponent(sym)}/option-chain?assetclass=${asset}&limit=400&fromdate=${expiry}&todate=${expiry}&money=all`,
          { headers, timeoutMs: 4500 }
        )
      );
      const frows = (fullFirst?.data?.table?.rows || [])
        .filter((r) => !r.expirygroup && parseNasdaqNum(r.strike) !== null)
        .map((r) => ({ ...r, strikeNum: parseNasdaqNum(r.strike) }));
      if (frows.length > selectedRows.length) selectedRows = frows;
    } catch { /* keep initial slice */ }
  }
  const expMs = Date.parse(expiry);
  const daysLeft = Number.isFinite(expMs) ? Math.max(1, Math.round((expMs - Date.now()) / 86400000)) : 14;
  const T = daysLeft / 365.0;

  const byStrike = new Map();
  for (const r of selectedRows) {
    const strike = r.strikeNum;
    const cLast = parseNasdaqNum(r.c_Last);
    const cBid = parseNasdaqNum(r.c_Bid);
    const cAsk = parseNasdaqNum(r.c_Ask);
    const cChg = parseNasdaqNum(r.c_Change) || 0;
    const cRef = cLast ?? (cBid !== null && cAsk !== null ? 0.5 * (cBid + cAsk) : null);
    const cIv = spot && cRef ? solveImpliedVol(cRef, spot, strike, T, 'C', 0.045) : null;
    const cG = spot && cIv ? bsGreeks(spot, strike, T, 0.045, cIv / 100.0, 'C') : {};

    const pLast = parseNasdaqNum(r.p_Last);
    const pBid = parseNasdaqNum(r.p_Bid);
    const pAsk = parseNasdaqNum(r.p_Ask);
    const pChg = parseNasdaqNum(r.p_Change) || 0;
    const pRef = pLast ?? (pBid !== null && pAsk !== null ? 0.5 * (pBid + pAsk) : null);
    const pIv = spot && pRef ? solveImpliedVol(pRef, spot, strike, T, 'P', 0.045) : null;
    const pG = spot && pIv ? bsGreeks(spot, strike, T, 0.045, pIv / 100.0, 'P') : {};

    const cPrev = cLast && cLast - cChg > 0 ? cLast - cChg : null;
    const pPrev = pLast && pLast - pChg > 0 ? pLast - pChg : null;

    byStrike.set(strike, {
      strike,
      C_code: `op_${sym}_${expiry}_C_${strike}`,
      C_name: `${sym} ${expiry} C${strike}`,
      C_last: cLast,
      C_bid: cBid,
      C_ask: cAsk,
      C_chg_pct: cPrev ? roundN((cChg / cPrev) * 100, 2) : 0,
      C_oi: parseNasdaqNum(r.c_Openinterest) || 0,
      C_vol: parseNasdaqNum(r.c_Volume) || 0,
      C_iv: cIv,
      C_delta: cG.delta ?? null,
      C_gamma: cG.gamma ?? null,
      C_theta: cG.theta ?? null,
      C_vega: cG.vega ?? null,
      P_code: `op_${sym}_${expiry}_P_${strike}`,
      P_name: `${sym} ${expiry} P${strike}`,
      P_last: pLast,
      P_bid: pBid,
      P_ask: pAsk,
      P_chg_pct: pPrev ? roundN((pChg / pPrev) * 100, 2) : 0,
      P_oi: parseNasdaqNum(r.p_Openinterest) || 0,
      P_vol: parseNasdaqNum(r.p_Volume) || 0,
      P_iv: pIv,
      P_delta: pG.delta ?? null,
      P_gamma: pG.gamma ?? null,
      P_theta: pG.theta ?? null,
      P_vega: pG.vega ?? null,
    });
  }

  return finalizeOptionChain({
    underlying: sym,
    name: `${YAHOO_NAMES[sym] || sym} (${sym})`,
    market: 'US',
    multiplier: 100,
    spot,
    expiries: expiries.slice(0, 12),
    expiry,
    days_left: daysLeft,
    rows: [...byStrike.values()].sort((a, b) => a.strike - b.strike),
  });
}

async function fetchUsOptionChainWithFallback(ticker, reqExpiry) {
  try {
    return await fetchNasdaqOptionChain(ticker, reqExpiry);
  } catch {
    return await fetchYahooOptionChain(ticker, reqExpiry);
  }
}

async function fetchYahooOptionChain(ticker, reqExpiry) {
  const sym = ticker.replace(/^yh_/i, '').toUpperCase();
  const { cookie, crumb } = await getYahooCrumb();
  const baseUrl = `https://query2.finance.yahoo.com/v7/finance/options/${encodeURIComponent(sym)}?crumb=${encodeURIComponent(crumb)}`;
  const first = JSON.parse(await fetchText(baseUrl, { headers: { Cookie: cookie } }));
  let res = first?.optionChain?.result?.[0];
  if (!res) throw new Error(`Yahoo 无 ${sym} 期权链数据`);
  const expTimestamps = res.expirationDates || [];
  const expMap = new Map();
  for (const ts of expTimestamps) {
    const ds = new Date(ts * 1000).toISOString().slice(0, 10);
    expMap.set(ds, ts);
  }
  const expiries = [...expMap.keys()];
  const expiry = reqExpiry && expMap.has(reqExpiry) ? reqExpiry : expiries[0] || '';
  if (expiry && expiries[0] && expiry !== expiries[0]) {
    const second = JSON.parse(
      await fetchText(`${baseUrl}&date=${expMap.get(expiry)}`, { headers: { Cookie: cookie } })
    );
    res = second?.optionChain?.result?.[0] || res;
  }

  const spot = toNum(res.quote?.regularMarketPrice);
  const opt = res.options?.[0] || {};
  const expTs = expMap.get(expiry) || Math.floor(Date.now() / 1000) + 86400 * 14;
  const daysLeft = Math.max(1, Math.round((expTs * 1000 - Date.now()) / 86400000));
  const T = daysLeft / 365.0;

  const byStrike = new Map();
  for (const [side, arr] of [
    ['C', opt.calls || []],
    ['P', opt.puts || []],
  ]) {
    for (const c of arr) {
      const strike = toNum(c.strike);
      if (strike === null) continue;
      const ivFrac = toNum(c.impliedVolatility);
      const g = spot && ivFrac ? bsGreeks(spot, strike, T, 0.045, ivFrac, side) : {};
      const row = byStrike.get(strike) || { strike };
      row[`${side}_code`] = `op_${c.contractSymbol}`;
      row[`${side}_name`] = c.contractSymbol;
      row[`${side}_last`] = toNum(c.lastPrice);
      row[`${side}_bid`] = toNum(c.bid);
      row[`${side}_ask`] = toNum(c.ask);
      row[`${side}_chg_pct`] = roundN(toNum(c.percentChange, 0), 2);
      row[`${side}_oi`] = toNum(c.openInterest, 0);
      row[`${side}_vol`] = toNum(c.volume, 0);
      row[`${side}_iv`] = ivFrac !== null ? roundN(ivFrac * 100, 2) : null;
      row[`${side}_delta`] = g.delta ?? null;
      row[`${side}_gamma`] = g.gamma ?? null;
      row[`${side}_theta`] = g.theta ?? null;
      row[`${side}_vega`] = g.vega ?? null;
      byStrike.set(strike, row);
    }
  }
  return finalizeOptionChain({
    underlying: sym,
    name: `${YAHOO_NAMES[sym] || res.quote?.shortName || sym} (${sym})`,
    market: 'US',
    multiplier: 100,
    spot,
    expiries: expiries.slice(0, 12),
    expiry,
    days_left: daysLeft,
    rows: [...byStrike.values()].sort((a, b) => a.strike - b.strike),
  });
}

function finalizeOptionChain(payload) {
  const { spot, rows, days_left: daysLeft = 30, market = 'CN-ETF' } = payload;
  const rRate = market === 'US' ? 0.043 : 0.02;
  const T = Math.max(1, Number(daysLeft || 30)) / 365.0;
  let atmStrike = null;
  let atmIndex = 0;
  let minDist = Infinity;
  rows.forEach((r, idx) => {
    if (spot !== null) {
      const dist = Math.abs(r.strike - spot);
      if (dist < minDist) {
        minDist = dist;
        atmStrike = r.strike;
        atmIndex = idx;
      }
    }
  });
  if (atmStrike === null && rows.length) {
    atmIndex = Math.floor(rows.length / 2);
    atmStrike = rows[atmIndex].strike;
  }

  let atmIv = null;
  let totalCallOi = 0;
  let totalPutOi = 0;
  let totalCallVol = 0;
  let totalPutVol = 0;
  let call25Iv = null;
  let put25Iv = null;
  let bestC25 = Infinity;
  let bestP25 = Infinity;

  for (const r of rows) {
    const K = r.strike;
    r.is_atm = atmStrike !== null && Math.abs(K - atmStrike) < 1e-6;
    totalCallOi += r.C_oi || 0;
    totalPutOi += r.P_oi || 0;
    totalCallVol += r.C_vol || 0;
    totalPutVol += r.P_vol || 0;

    for (const side of ['C', 'P']) {
      const px = toNum(r[`${side}_last`]);
      const bid = toNum(r[`${side}_bid`]);
      const ask = toNum(r[`${side}_ask`]);
      const effPx = px ?? (bid !== null && ask !== null && (bid > 0 || ask > 0) ? roundN(0.5 * (bid + ask), 4) : null);
      if (r[`${side}_last`] === null && effPx !== null) r[`${side}_last`] = effPx;
      let iv = toNum(r[`${side}_iv`]);
      if (iv === null && spot && effPx && effPx > 0) {
        iv = solveImpliedVol(effPx, spot, K, T, side, rRate);
        r[`${side}_iv`] = iv;
      }
      const curDel = toNum(r[`${side}_delta`]);
      if (spot && iv && iv > 0 && (curDel == null || Math.abs(curDel) < 1e-6 || r[`${side}_gamma`] == null || r[`${side}_theta`] == null)) {
        const g = bsGreeks(spot, K, T, rRate, iv / 100.0, side);
        if (curDel == null || Math.abs(curDel) < 1e-6) r[`${side}_delta`] = g.delta;
        if (!toNum(r[`${side}_gamma`])) r[`${side}_gamma`] = g.gamma;
        if (!toNum(r[`${side}_theta`])) r[`${side}_theta`] = g.theta;
        if (!toNum(r[`${side}_vega`])) r[`${side}_vega`] = g.vega;
      }
      const intr = spot !== null ? roundN(side === 'C' ? Math.max(0, spot - K) : Math.max(0, K - spot), 4) : null;
      const tval = effPx !== null && intr !== null ? roundN(Math.max(0, effPx - intr), 4) : null;
      const theo =
        spot && iv && iv > 0 ? roundN(bsPrice(spot, K, T, rRate, iv / 100.0, side), 4) : effPx;
      const be = effPx !== null ? roundN(side === 'C' ? K + effPx : K - effPx, 4) : null;
      const premPct =
        spot && spot > 0 && effPx !== null
          ? roundN((side === 'C' ? (K + effPx - spot) / spot : (spot - (K - effPx)) / spot) * 100.0, 2)
          : null;
      const del = toNum(r[`${side}_delta`]);
      const lev =
        spot && effPx && effPx > 1e-4 && del !== null
          ? roundN(Math.min(99.9, (spot / effPx) * Math.abs(del)), 2)
          : null;

      r[`${side}_itm`] = spot !== null ? (side === 'C' ? K < spot : K > spot) : false;
      r[`${side}_intrinsic`] = intr;
      r[`${side}_time_val`] = tval;
      r[`${side}_theo`] = theo;
      r[`${side}_breakeven`] = be;
      r[`${side}_premium_pct`] = premPct;
      r[`${side}_leverage`] = lev;

      if (del !== null && iv !== null && iv > 0) {
        if (side === 'C') {
          const d = Math.abs(del - 0.25);
          if (d < bestC25) {
            bestC25 = d;
            call25Iv = iv;
          }
        } else {
          const d = Math.abs(Math.abs(del) - 0.25);
          if (d < bestP25) {
            bestP25 = d;
            put25Iv = iv;
          }
        }
      }
    }

    if (r.is_atm) {
      atmIv = r.C_iv ?? r.P_iv ?? null;
    }
  }

  // Solve Max Pain Strike (minimizing aggregate intrinsic payout at expiration)
  let maxPain = atmStrike;
  if (rows.length > 2 && totalCallOi + totalPutOi > 0) {
    let minPayout = Infinity;
    for (const cand of rows) {
      const Sexp = cand.strike;
      let payout = 0;
      for (const r of rows) {
        if (Sexp > r.strike) payout += (r.C_oi || 0) * (Sexp - r.strike);
        else if (Sexp < r.strike) payout += (r.P_oi || 0) * (r.strike - Sexp);
      }
      if (payout < minPayout) {
        minPayout = payout;
        maxPain = Sexp;
      }
    }
  }

  return {
    ...payload,
    expiries: (payload.expiries || []).slice(0, 18),
    atm_strike: atmStrike,
    atm_index: atmIndex,
    atm_iv: atmIv,
    max_pain: maxPain,
    total_call_oi: totalCallOi,
    total_put_oi: totalPutOi,
    total_call_vol: totalCallVol,
    total_put_vol: totalPutVol,
    pcr_oi: totalCallOi > 0 ? roundN(totalPutOi / totalCallOi, 2) : null,
    pcr_vol: totalCallVol > 0 ? roundN(totalPutVol / totalCallVol, 2) : null,
    skew_25d: put25Iv !== null && call25Iv !== null ? roundN(put25Iv - call25Iv, 2) : null,
    total_strikes: rows.length,
    presets: OPTION_PRESETS,
    rows,
  };
}

async function fetchOptionContractKline(params = {}) {
  const code = String(params.code || '').trim();
  const underlying = String(params.underlying || '510050').trim();
  const side = String(params.side || 'C').toUpperCase() === 'P' ? 'P' : 'C';
  const strike = toNum(params.strike, 0);
  const expiry = String(params.expiry || '');
  const iv = Math.max(8.0, toNum(params.iv, 22.0)) / 100.0;
  const daysLeft = Math.max(1, toNum(params.days_left, 30));
  const ckey = `opt_kl:${code || `${underlying}:${expiry}:${side}:${strike}`}`;
  const hit = cacheGet(ckey, 20000);
  if (hit) return hit;

  // 1. SSE / SZSE ETF Option Real Daily K-Line (`CON_OP_1000xxxx` / `CON_OP_9000xxxx`)
  const mSina = code.match(/^op_([19]00\d+)$/);
  if (mSina) {
    try {
      const u = `https://stock.finance.sina.com.cn/futures/api/openapi.php/StockOptionDaylineService.getSymbolInfo?symbol=CON_OP_${mSina[1]}`;
      const j = JSON.parse(await fetchText(u, { headers: SINA_HEADERS, timeoutMs: 4500 }));
      const raw = j?.result?.data || [];
      const seen = new Set();
      const bars = [];
      for (const r of raw) {
        if (!r.d || seen.has(r.d)) continue;
        seen.add(r.d);
        const c = toNum(r.c);
        if (c === null) continue;
        bars.push({
          day: String(r.d),
          open: toNum(r.o, c),
          high: toNum(r.h, c),
          low: toNum(r.l, c),
          close: c,
          volume: toNum(r.v, 0),
        });
      }
      if (bars.length >= 2) {
        return cacheSet(ckey, {
          code,
          source: 'exchange',
          bars: enrichTechnicalIndicators(bars.slice(-90)),
        });
      }
    } catch { /* fallback below */ }
  }

  // 2. US Option Real Daily K-Line via OCC Symbol on Yahoo Chart
  if (/^[A-Za-z^]+$/.test(underlying) && /^\d{4}-\d{2}-\d{2}$/.test(expiry) && strike > 0) {
    try {
      const sym = underlying.toUpperCase();
      const yymmdd = expiry.slice(2).replace(/-/g, '');
      const strike8 = String(Math.round(strike * 1000)).padStart(8, '0');
      const occ = `${sym}${yymmdd}${side}${strike8}`;
      const u = `https://query1.finance.yahoo.com/v8/finance/chart/${encodeURIComponent(occ)}?range=3mo&interval=1d`;
      const j = JSON.parse(await fetchText(u, { timeoutMs: 4500 }));
      const res = j?.chart?.result?.[0];
      const ts = res?.timestamp || [];
      const q = res?.indicators?.quote?.[0] || {};
      const bars = [];
      for (let i = 0; i < ts.length; i++) {
        const c = toNum(q.close?.[i]);
        if (c === null) continue;
        bars.push({
          day: new Date(ts[i] * 1000).toISOString().slice(0, 10),
          open: roundN(toNum(q.open?.[i], c), 3),
          high: roundN(toNum(q.high?.[i], c), 3),
          low: roundN(toNum(q.low?.[i], c), 3),
          close: roundN(c, 3),
          volume: toNum(q.volume?.[i], 0),
        });
      }
      if (bars.length >= 2) {
        return cacheSet(ckey, {
          code: `op_${occ}`,
          source: 'exchange',
          bars: enrichTechnicalIndicators(bars.slice(-90)),
        });
      }
    } catch { /* fallback to BS spot projection */ }
  }

  // 3. Historical Spot-Projected Theoretical Black-Scholes K-Line (for CFFEX / Commodity / Illiquid strikes)
  const lo = underlying.toLowerCase();
  const spotSym =
    ETF_OPTION_TARGETS[lo]?.spotSym ||
    CFFEX_OPTION_TARGETS[lo]?.spotSym ||
    (SHFE_OPTION_TARGETS[lo] ? `${SHFE_OPTION_TARGETS[lo].futPrefix}0` : `yh_${underlying.toUpperCase()}`);
  const rRate = spotSym.startsWith('yh_') ? 0.043 : 0.02;
  const spotKl = await fetchKlines(spotSym, '1D', 'qfq', 65);
  const sbars = (spotKl?.bars || []).slice(-60);
  const n = sbars.length;
  const bars = sbars.map((sb, i) => {
    const remDays = Math.max(1, daysLeft + (n - 1 - i));
    const Ti = remDays / 365.0;
    const pO = roundN(bsPrice(sb.open, strike, Ti, rRate, iv, side), 4);
    const pC = roundN(bsPrice(sb.close, strike, Ti, rRate, iv, side), 4);
    const pA = roundN(bsPrice(sb.high, strike, Ti, rRate, iv, side), 4);
    const pB = roundN(bsPrice(sb.low, strike, Ti, rRate, iv, side), 4);
    return {
      day: sb.day,
      open: pO,
      high: Math.max(pO, pC, pA, pB),
      low: Math.min(pO, pC, pA, pB),
      close: pC,
      volume: sb.volume || 0,
    };
  });
  return cacheSet(ckey, {
    code,
    source: 'bs_model',
    bars: enrichTechnicalIndicators(bars),
  });
}

async function fetchOptionChainDispatch(target, expiry) {
  const raw = String(target || '510050').trim();
  const lo = raw.toLowerCase().replace(/^(sh|sz)/, '');
  const ckey = `opt:${lo}:${expiry || ''}`;
  const cached = cacheGet(ckey, 8000);
  if (cached) return cached;

  let res;
  try {
    if (ETF_OPTION_TARGETS[lo]) res = await fetchEtfOptionChain(lo, expiry);
    else if (CFFEX_OPTION_TARGETS[lo]) res = await fetchCffexOptionChain(lo, expiry);
    else if (SHFE_OPTION_TARGETS[lo]) res = await fetchShfeOptionChain(lo, expiry);
    else res = await fetchUsOptionChainWithFallback(raw, expiry);
    return cacheSet(ckey, res);
  } catch (err) {
    const stale = lastGoodGet(ckey);
    if (stale) return stale;
    throw err;
  }
}

// ------------------------------------------------------------------ Watchlist, Portfolio & LongPort Bridge

const DEFAULT_WATCHLIST = [
  'sh000016', 'sh000300', 'sh000852',
  'sh601899', 'sh600030', 'sh601857', 'sh601088', 'sz159870', 'sh512880',
  'hk00700', 'hk01810', 'hk09988',
  'yh_NVDA', 'yh_AAPL', 'yh_TSLA', 'hf_GC',
];

function stateFiles(stateDir) {
  return {
    watchlist: path.join(stateDir, 'watchlist.json'),
    groups: path.join(stateDir, 'watchlist_groups.json'),
    alerts: path.join(stateDir, 'alerts.json'),
    drawings: path.join(stateDir, 'drawings.json'),
    notesJson: path.join(stateDir, 'notes.json'),
    notesDir: path.join(stateDir, 'notes'),
    realHoldings: path.join(stateDir, 'real_holdings.json'),
    ledger: path.join(stateDir, 'ledger.json'),
    broker: path.join(stateDir, 'broker.json'),
  };
}

function loadWatchlistGroups(stateDir) {
  const { groups } = stateFiles(stateDir);
  const existing = readJsonSafe(groups, null);
  if (Array.isArray(existing?.groups)) return existing.groups;
  const wl = loadWatchlist(stateDir);
  const seeded = [
    {
      id: 'core',
      name: '核心持仓',
      symbols: wl.filter((s) => /^(sh6|sz0|sz3|hk00700)/.test(s)).slice(0, 6),
    },
    {
      id: 'global',
      name: '海外科技',
      symbols: wl.filter((s) => /^(hk|yh_)/.test(s)).slice(0, 6),
    },
  ];
  writeJsonAtomic(groups, { groups: seeded });
  return seeded;
}

function saveWatchlistGroups(stateDir, groupsList) {
  const clean = (Array.isArray(groupsList) ? groupsList : [])
    .map((g) => ({
      id: String(g.id || `g_${Date.now()}`).trim(),
      name: String(g.name || '自选分组').trim(),
      symbols: [...new Set((g.symbols || []).map((s) => normalizeSync(s) || s).filter(Boolean))],
    }))
    .filter((g) => g.id && g.name);
  writeJsonAtomic(stateFiles(stateDir).groups, { groups: clean });
  return clean;
}

function loadAlerts(stateDir) {
  const data = readJsonSafe(stateFiles(stateDir).alerts, { alerts: [] });
  return Array.isArray(data?.alerts) ? data.alerts : [];
}

function saveAlerts(stateDir, list) {
  const clean = Array.isArray(list) ? list : [];
  writeJsonAtomic(stateFiles(stateDir).alerts, { alerts: clean });
  return clean;
}

function evaluateAlertsAgainstQuotes(stateDir, quotesMap) {
  const alerts = loadAlerts(stateDir);
  if (!alerts.length) return { alerts, newly_triggered: [] };
  const newly = [];
  let dirty = false;
  const hhmmss = new Date().toTimeString().slice(0, 8);
  for (const a of alerts) {
    if (!a.enabled || a.triggered) continue;
    const q = quotesMap[a.symbol];
    if (!q || !Number.isFinite(q.last)) continue;
    const th = toNum(a.threshold);
    if (th === null) continue;
    let hit = false;
    let curVal = q.last;
    if (a.kind === 'price_above' && q.last >= th) hit = true;
    else if (a.kind === 'price_below' && q.last <= th) hit = true;
    else if (a.kind === 'pct_above' && Number.isFinite(q.change_pct) && q.change_pct >= th) {
      hit = true;
      curVal = q.change_pct;
    } else if (a.kind === 'pct_below' && Number.isFinite(q.change_pct) && q.change_pct <= th) {
      hit = true;
      curVal = q.change_pct;
    }
    if (hit) {
      a.triggered = true;
      a.triggered_at = hhmmss;
      a.triggered_val = curVal;
      if (!a.name && q.name) a.name = q.name;
      newly.push({ ...a });
      dirty = true;
    }
  }
  if (dirty) saveAlerts(stateDir, alerts);
  return { alerts, newly_triggered: newly };
}

function loadAllDrawings(stateDir) {
  const data = readJsonSafe(stateFiles(stateDir).drawings, { by_symbol: {} });
  return data?.by_symbol && typeof data.by_symbol === 'object' ? data.by_symbol : {};
}

function loadSymbolDrawings(stateDir, sym) {
  const all = loadAllDrawings(stateDir);
  return Array.isArray(all[sym]) ? all[sym] : [];
}

function saveSymbolDrawings(stateDir, sym, lines) {
  const all = loadAllDrawings(stateDir);
  all[sym] = Array.isArray(lines) ? lines : [];
  writeJsonAtomic(stateFiles(stateDir).drawings, { by_symbol: all });
  return all[sym];
}

function loadAllNotes(stateDir) {
  const data = readJsonSafe(stateFiles(stateDir).notesJson, { by_symbol: {} });
  return data?.by_symbol && typeof data.by_symbol === 'object' ? data.by_symbol : {};
}

function loadSymbolNotes(stateDir, sym) {
  const all = loadAllNotes(stateDir);
  return Array.isArray(all[sym]) ? all[sym] : [];
}

function saveSymbolNotes(stateDir, sym, items) {
  const all = loadAllNotes(stateDir);
  all[sym] = Array.isArray(items) ? items : [];
  writeJsonAtomic(stateFiles(stateDir).notesJson, { by_symbol: all });
  return all[sym];
}

function scanSymbolOrgNoteDates(stateDir, sym) {
  const dates = new Set();
  for (const n of loadSymbolNotes(stateDir, sym)) {
    if (n?.date && /^20\d{2}-\d{2}-\d{2}$/.test(String(n.date))) {
      dates.add(String(n.date));
    }
  }
  try {
    const { notesDir } = stateFiles(stateDir);
    const f = path.join(notesDir, `${sym}.org`);
    if (fs.existsSync(f)) {
      const txt = fs.readFileSync(f, 'utf8');
      for (const m of txt.matchAll(/(20\d{2}-\d{2}-\d{2})/g)) {
        dates.add(m[1]);
      }
    }
  } catch { /* optional */ }
  return [...dates].sort();
}

function loadRealHoldingsRaw(stateDir) {
  const f = stateFiles(stateDir).realHoldings;
  const existing = readJsonSafe(f, null);
  if (Array.isArray(existing?.items)) return existing.items;
  return [];
}

function saveRealHoldingsRaw(stateDir, items) {
  const clean = (Array.isArray(items) ? items : [])
    .map((it) => ({
      symbol: normalizeSync(it.symbol) || String(it.symbol || '').trim(),
      name: String(it.name || '').trim(),
      qty: roundN(toNum(it.qty, 0), 4),
      cost: roundN(toNum(it.cost, 0), 4),
      note: String(it.note || '').trim(),
    }))
    .filter((it) => it.symbol && it.qty > 0 && it.cost >= 0);
  writeJsonAtomic(stateFiles(stateDir).realHoldings, { items: clean });
  return clean;
}

async function buildRealHoldingsSnapshot(stateDir) {
  const raw = loadRealHoldingsRaw(stateDir);
  if (!raw.length) {
    return {
      count: 0,
      total_value_cny: 0,
      total_cost_cny: 0,
      today_pnl_cny: 0,
      today_pct: 0,
      total_pnl_cny: 0,
      total_return_pct: 0,
      top_weight_pct: 0,
      fx_usdcny: 7.18,
      fx_hkdcny: 0.92,
      items: [],
      industries: [],
    };
  }
  const syms = [...new Set([...raw.map((r) => r.symbol), 'yh_USDCNH=X'])];
  const qmap = await fetchQuotesMap(syms).catch(() => ({}));
  const usdRate = toNum(qmap['yh_USDCNH=X']?.last) || 7.18;
  const hkdRate = roundN(usdRate / 7.78, 4);

  let totalValCny = 0;
  let totalCostCny = 0;
  let todayPnlCny = 0;
  const enriched = raw.map((it) => {
    const q = qmap[it.symbol] || {};
    const mkt = q.market || marketTagOf(it.symbol);
    const currency = mkt === 'US' ? 'USD' : mkt === 'HK' ? 'HKD' : 'CNY';
    const fx = currency === 'USD' ? usdRate : currency === 'HKD' ? hkdRate : 1.0;
    const last = toNum(q.last) ?? it.cost;
    const prev = toNum(q.prev_close) ?? last;
    const chgPct = toNum(q.change_pct) ?? (prev > 0 ? ((last - prev) / prev) * 100 : 0);
    const valNative = last * it.qty;
    const costNative = it.cost * it.qty;
    const valCny = valNative * fx;
    const costCny = costNative * fx;
    const dayPnlCny = (last - prev) * it.qty * fx;
    const totPnlCny = valCny - costCny;
    const retPct = costNative > 0 ? ((valNative - costNative) / costNative) * 100 : 0;
    totalValCny += valCny;
    totalCostCny += costCny;
    todayPnlCny += dayPnlCny;
    return {
      symbol: it.symbol,
      code: it.symbol.replace(/^(sh|sz|bj|hk|yh_|hf_|nf_)/i, ''),
      name: q.name || it.name || it.symbol,
      market: mkt,
      currency,
      fx: roundN(fx, 4),
      qty: it.qty,
      cost: it.cost,
      last: roundN(last, 4),
      change_pct: roundN(chgPct, 2),
      value_cny: roundN(valCny, 2),
      cost_cny: roundN(costCny, 2),
      today_pnl_cny: roundN(dayPnlCny, 2),
      pnl_cny: roundN(totPnlCny, 2),
      pnl_pct: roundN(retPct, 2),
      note: it.note || '',
    };
  });

  enriched.sort((a, b) => b.value_cny - a.value_cny);
  let topWeight = 0;
  const mktBuckets = new Map();
  for (const row of enriched) {
    row.weight_pct = totalValCny > 0 ? roundN((row.value_cny / totalValCny) * 100, 1) : 0;
    if (row.weight_pct > topWeight) topWeight = row.weight_pct;
    const bkey = row.market === 'US' ? '美股资产' : row.market === 'HK' ? '港股资产' : '沪深A股/ETF';
    mktBuckets.set(bkey, (mktBuckets.get(bkey) || 0) + row.value_cny);
  }
  const industries = [...mktBuckets.entries()]
    .map(([name, val]) => ({
      name,
      value_cny: roundN(val, 2),
      weight_pct: totalValCny > 0 ? roundN((val / totalValCny) * 100, 1) : 0,
    }))
    .sort((a, b) => b.value_cny - a.value_cny);

  const prevValCny = totalValCny - todayPnlCny;
  return {
    count: enriched.length,
    total_value_cny: roundN(totalValCny, 2),
    total_cost_cny: roundN(totalCostCny, 2),
    today_pnl_cny: roundN(todayPnlCny, 2),
    today_pct: prevValCny > 0 ? roundN((todayPnlCny / prevValCny) * 100, 2) : 0,
    total_pnl_cny: roundN(totalValCny - totalCostCny, 2),
    total_return_pct:
      totalCostCny > 0 ? roundN(((totalValCny - totalCostCny) / totalCostCny) * 100, 2) : 0,
    top_weight_pct: topWeight,
    fx_usdcny: roundN(usdRate, 4),
    fx_hkdcny: roundN(hkdRate, 4),
    items: enriched,
    industries,
  };
}

async function fetchMultiStockPk(stateDir, params = {}) {
  const rawList = Array.isArray(params.symbols) && params.symbols.length
    ? params.symbols
    : ['sh601899', 'sh600547', 'sh600489'];
  const resolved = [];
  for (const r of rawList) {
    try {
      const s = await resolveSymbol(r);
      if (s && !resolved.includes(s)) resolved.push(s);
    } catch { /* skip */ }
    if (resolved.length >= 4) break;
  }
  if (!resolved.length) resolved.push('sh601899');
  const days = Math.max(40, Math.min(750, Number(params.days) || 250));

  const [qmap, klines, f9s] = await Promise.all([
    fetchQuotesMap(resolved).catch(() => ({})),
    Promise.all(
      resolved.map((s) =>
        fetchKline(s, { period: '1D', adj: 'qfq', days, state_dir: stateDir }).catch(() => ({
          symbol: s,
          bars: [],
        }))
      )
    ),
    Promise.all(resolved.map((s) => fetchF9Profile(s).catch(() => null))),
  ]);

  const series = [];
  const rows = [];
  for (let i = 0; i < resolved.length; i++) {
    const sym = resolved[i];
    const q = qmap[sym] || {};
    const kl = klines[i] || {};
    const f9 = f9s[i] || {};
    const ov = f9?.overview || {};
    const fin0 = f9?.financials?.[0] || {};
    const bars = Array.isArray(kl.bars) ? kl.bars.slice(-days) : [];
    const baseClose = toNum(bars[0]?.close);
    let peak = -1e9;
    let maxDd = 0;
    const retVals = [];
    const dailyRets = [];
    for (let bi = 0; bi < bars.length; bi++) {
      const c = toNum(bars[bi]?.close);
      if (!c || !baseClose || baseClose <= 0) continue;
      if (c > peak) peak = c;
      if (peak > 0) {
        const dd = ((c - peak) / peak) * 100;
        if (dd < maxDd) maxDd = dd;
      }
      if (bi > 0) {
        const pc = toNum(bars[bi - 1]?.close);
        if (pc && pc > 0) dailyRets.push(c / pc - 1);
      }
      retVals.push({
        day: String(bars[bi].day || ''),
        pct: roundN(((c - baseClose) / baseClose) * 100, 2),
      });
    }
    let volAnn = null;
    if (dailyRets.length > 5) {
      const mean = dailyRets.reduce((a, b) => a + b, 0) / dailyRets.length;
      const variance =
        dailyRets.reduce((a, b) => a + (b - mean) * (b - mean), 0) / (dailyRets.length - 1);
      volAnn = roundN(Math.sqrt(variance * 252) * 100, 1);
    }
    const periodRet = retVals.length ? retVals[retVals.length - 1].pct : 0;
    const nm = q.name || ov.name || kl.name || sym;
    series.push({
      symbol: sym,
      name: nm,
      return_pct: periodRet,
      points: retVals,
    });
    rows.push({
      symbol: sym,
      code: sym.replace(/^(sh|sz|bj|hk|yh_|hf_|nf_)/i, ''),
      name: nm,
      market: q.market || marketTagOf(sym),
      industry: ov.industry || '',
      last: roundN(toNum(q.last), 3),
      change_pct: roundN(toNum(q.change_pct), 2),
      period_return_pct: periodRet,
      max_drawdown_pct: roundN(maxDd, 2),
      volatility_pct: volAnn,
      mcap_yi: ov.total_cap_yi ?? q.mcap_yi ?? null,
      pe_ttm: ov.pe_ttm ?? q.pe ?? null,
      pb: ov.pb ?? null,
      roe: ov.roe ?? fin0.roe ?? null,
      gross_margin: ov.gross_margin ?? fin0.gross_margin ?? null,
      net_margin: ov.net_margin ?? fin0.net_margin ?? null,
      rev_yi: fin0.revenue_yi ?? null,
      rev_yoy: fin0.rev_yoy ?? null,
      profit_yi: fin0.profit_yi ?? null,
      profit_yoy: fin0.profit_yoy ?? null,
    });
  }
  return { symbols: resolved, days, rows, series };
}

async function probeSourceHealth(stateDir) {
  const probes = [
    {
      id: 'sina',
      name: '新浪财经实时行情 (A股/港股/期权/期货)',
      url: 'https://hq.sinajs.cn/list=sh000001',
      opts: { headers: SINA_HEADERS, encoding: 'gb18030', timeoutMs: 3500, retries: 0 },
    },
    {
      id: 'eastmoney',
      name: '东方财富数据中心 (F9基本面/两融/选股)',
      url: 'https://push2.eastmoney.com/api/qt/ulist.np/get?fltt=2&fields=f12,f14,f2&secids=1.000001',
      opts: { headers: EM_HEADERS, timeoutMs: 3500, retries: 0 },
    },
    {
      id: 'tencent',
      name: '腾讯财经极速盘口 (五档买卖/估值快照)',
      url: 'https://qt.gtimg.cn/q=sh000001',
      opts: { encoding: 'gb18030', timeoutMs: 3500, retries: 0 },
    },
    {
      id: 'global_us',
      name: '美股与全球衍生品源 (Nasdaq / Yahoo)',
      url: 'https://api.nasdaq.com/api/quote/AAPL/info?assetclass=stocks',
      opts: {
        headers: { 'User-Agent': UA, Accept: 'application/json' },
        timeoutMs: 4500,
        retries: 0,
      },
    },
  ];
  const sources = await Promise.all(
    probes.map(async (pr) => {
      const t0 = Date.now();
      try {
        const txt = await fetchText(pr.url, pr.opts);
        const ms = Date.now() - t0;
        const ok = Boolean(txt && txt.length > 12);
        return {
          id: pr.id,
          name: pr.name,
          ok,
          latency_ms: ms,
          detail: ok ? `正常 · ${ms} ms` : '响应为空',
        };
      } catch (err) {
        return {
          id: pr.id,
          name: pr.name,
          ok: false,
          latency_ms: Date.now() - t0,
          detail: String(err?.message || err).slice(0, 60),
        };
      }
    })
  );
  return {
    node_version: process.version,
    platform: `${process.platform}-${process.arch}`,
    state_dir: stateDir,
    checked_at: new Date().toTimeString().slice(0, 8),
    sources,
  };
}

function importPiMarketSeedIfNeeded(stateDir) {
  const files = stateFiles(stateDir);
  if (fs.existsSync(files.watchlist)) return false;

  const piMarketDir = process.env.EGAF_MARKET_SEED_DIR
    ? path.resolve(process.env.EGAF_MARKET_SEED_DIR)
    : '';
  const piWatch = piMarketDir ? readJsonSafe(path.join(piMarketDir, 'watchlist.json'), null) : null;
  const piPos = piMarketDir ? readJsonSafe(path.join(piMarketDir, 'state', 'positions.json'), null) : null;

  const symbols = [];
  const pushSym = (s) => {
    const n = normalizeSync(s);
    if (n && !symbols.includes(n)) symbols.push(n);
  };
  if (piWatch) {
    for (const s of [...(piWatch.indices || []), ...(piWatch.watch || []), ...(piWatch.hk_watch || [])]) {
      pushSym(s);
    }
  }
  for (const s of DEFAULT_WATCHLIST) pushSym(s);
  writeJsonAtomic(files.watchlist, { symbols, imported_from_pi: Boolean(piWatch) });

  if (!fs.existsSync(files.ledger)) {
    const seedLedger = {
      cash: 1000000,
      positions: Array.isArray(piPos?.positions) ? piPos.positions : [],
      plans: Array.isArray(piPos?.plans) ? piPos.plans : [],
      trades: [],
    };
    writeJsonAtomic(files.ledger, seedLedger);
  }
  return Boolean(piWatch || piPos);
}

function loadWatchlist(stateDir) {
  importPiMarketSeedIfNeeded(stateDir);
  const { watchlist } = stateFiles(stateDir);
  const data = readJsonSafe(watchlist, { symbols: DEFAULT_WATCHLIST });
  const list = Array.isArray(data?.symbols) && data.symbols.length ? data.symbols : DEFAULT_WATCHLIST;
  return list;
}

function saveWatchlist(stateDir, symbols) {
  const clean = [];
  for (const s of symbols || []) {
    const n = normalizeSync(s) || String(s || '').trim();
    if (n && !clean.includes(n)) clean.push(n);
  }
  writeJsonAtomic(stateFiles(stateDir).watchlist, { symbols: clean });
  return clean;
}

function loadLedger(stateDir) {
  importPiMarketSeedIfNeeded(stateDir);
  const { ledger } = stateFiles(stateDir);
  const data = readJsonSafe(ledger, null) || {};
  return {
    cash: Number.isFinite(data.cash) ? data.cash : 1000000,
    positions: Array.isArray(data.positions) ? data.positions : [],
    plans: Array.isArray(data.plans) ? data.plans : [],
    trades: Array.isArray(data.trades) ? data.trades : [],
  };
}

function saveLedger(stateDir, ledger) {
  writeJsonAtomic(stateFiles(stateDir).ledger, ledger);
  return ledger;
}

function readBrokerCredentials(stateDir) {
  const fileCfg = readJsonSafe(stateFiles(stateDir).broker, {}) || {};
  const appKey = process.env.LONGPORT_APP_KEY || fileCfg.appKey || '';
  const appSecret = process.env.LONGPORT_APP_SECRET || fileCfg.appSecret || '';
  const accessToken = process.env.LONGPORT_ACCESS_TOKEN || fileCfg.accessToken || '';
  const apiBase = process.env.LONGPORT_HTTP_URL || fileCfg.apiBase || 'https://openapi.longportapp.com';
  const mode = fileCfg.mode || (appKey && appSecret && accessToken ? 'longport' : 'paper');
  const configured = Boolean(appKey && appSecret && accessToken);
  return { mode: configured && mode === 'longport' ? 'longport' : 'paper', configured, appKey, appSecret, accessToken, apiBase };
}

function toLongPortSymbol(sym) {
  if (sym.startsWith('hk')) return `${Number(sym.slice(2)) || sym.slice(2)}.HK`;
  if (sym.startsWith('yh_')) return `${sym.slice(3)}.US`;
  if (sym.startsWith('sh')) return `${sym.slice(2)}.SH`;
  if (sym.startsWith('sz')) return `${sym.slice(2)}.SZ`;
  return sym;
}

async function longPortRequest(creds, method, apiPath, queryObj = null, bodyObj = null) {
  if (!creds.configured) {
    throw new Error('尚未配置长桥 LongPort OpenAPI 凭据（AppKey / AppSecret / AccessToken）');
  }
  const qs = queryObj
    ? Object.entries(queryObj)
        .filter(([, v]) => v !== undefined && v !== null && v !== '')
        .map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`)
        .join('&')
    : '';
  const ts = String(Math.floor(Date.now() / 1000));
  const bodyStr = bodyObj ? JSON.stringify(bodyObj) : '';
  const mtd = method.toUpperCase();
  const signedHeaders = `authorization:${creds.accessToken}\nx-api-key:${creds.appKey}\nx-timestamp:${ts}\n`;
  let canonical = `${mtd}|${apiPath}|${qs}|${signedHeaders}|authorization;x-api-key;x-timestamp|`;
  if (bodyStr) {
    const payloadHash = crypto.createHash('sha1').update(bodyStr, 'utf8').digest('hex');
    canonical += payloadHash;
  }
  const canonicalHash = crypto.createHash('sha1').update(canonical, 'utf8').digest('hex');
  const signStr = `HMAC-SHA256|${canonicalHash}`;
  const sig = crypto.createHmac('sha256', creds.appSecret).update(signStr, 'utf8').digest('hex');

  const url = `${creds.apiBase.replace(/\/$/, '')}${apiPath}${qs ? '?' + qs : ''}`;
  const headers = {
    'X-Api-Key': creds.appKey,
    Authorization: creds.accessToken,
    'X-Timestamp': ts,
    'X-Api-Signature': `HMAC-SHA256 SignedHeaders=authorization;x-api-key;x-timestamp, Signature=${sig}`,
    'Content-Type': 'application/json; charset=utf-8',
  };
  const res = await fetch(url, { method: mtd, headers, body: bodyStr || undefined });
  const json = await res.json();
  if (!res.ok || (json.code !== undefined && json.code !== 0)) {
    throw new Error(`LongPort API 错误 (${json.code ?? res.status}): ${json.message || JSON.stringify(json)}`);
  }
  return json.data;
}

async function buildPortfolioSnapshot(stateDir) {
  const creds = readBrokerCredentials(stateDir);
  const ledger = loadLedger(stateDir);
  const syms = [
    ...ledger.positions.map((p) => p.symbol),
    ...ledger.plans.map((p) => p.symbol),
  ].filter(Boolean);
  const qmap = syms.length ? await fetchQuotesMap(syms) : {};

  let totalMktValue = 0;
  let totalUnrealized = 0;
  let totalStopRisk = 0;
  const positions = ledger.positions.map((p) => {
    const q = qmap[p.symbol] || {};
    const last = toNum(q.last) ?? toNum(p.last) ?? p.entry;
    const mult = toNum(p.multiplier, 1);
    const sign = p.side === 'short' ? -1 : 1;
    const pnl = roundN((last - p.entry) * p.qty * mult * sign, 2);
    const pnlPct = p.entry > 0 ? roundN(((last - p.entry) / p.entry) * 100 * sign, 2) : 0;
    const mktVal = roundN(last * p.qty * mult, 2);
    const stopRisk =
      p.stop !== null && p.stop !== undefined
        ? roundN((p.stop - p.entry) * p.qty * mult * sign, 2)
        : null;
    totalMktValue += mktVal;
    totalUnrealized += pnl;
    if (stopRisk !== null) totalStopRisk += stopRisk;
    return {
      ...p,
      name: q.name || p.name || p.symbol,
      last,
      market_value: mktVal,
      pnl,
      pnl_pct: pnlPct,
      stop_risk: stopRisk,
    };
  });

  const plans = ledger.plans.map((pl) => {
    const q = qmap[pl.symbol] || {};
    const last = toNum(q.last);
    const distPct = last && pl.trigger ? roundN(((pl.trigger - last) / last) * 100, 2) : null;
    const triggered =
      last !== null &&
      pl.trigger &&
      ((pl.side !== 'short' && last <= pl.trigger) || (pl.side === 'short' && last >= pl.trigger));
    return {
      ...pl,
      name: q.name || pl.name || pl.symbol,
      last,
      dist_pct: distPct,
      triggered,
    };
  });

  const realizedPnl = ledger.trades.reduce((acc, t) => acc + (toNum(t.pnl, 0) || 0), 0);
  const wins = ledger.trades.filter((t) => toNum(t.pnl, 0) > 0).length;
  let brokerAccount = null;
  if (creds.mode === 'longport' && creds.configured) {
    try {
      const [acct, stk, orders] = await Promise.all([
        longPortRequest(creds, 'GET', '/v1/asset/account'),
        longPortRequest(creds, 'GET', '/v1/asset/stock'),
        longPortRequest(creds, 'GET', '/v1/trade/order/today').catch(() => ({ orders: [] })),
      ]);
      brokerAccount = { account: acct, stock: stk, orders: orders?.orders || [] };
    } catch (err) {
      brokerAccount = { error: err.message };
    }
  }

  return {
    mode: creds.mode,
    broker_configured: creds.configured,
    broker_account: brokerAccount,
    cash: roundN(ledger.cash, 2),
    equity: roundN(ledger.cash + totalMktValue, 2),
    market_value: roundN(totalMktValue, 2),
    unrealized_pnl: roundN(totalUnrealized, 2),
    realized_pnl: roundN(realizedPnl, 2),
    stop_risk: roundN(totalStopRisk, 2),
    win_rate: ledger.trades.length ? roundN((wins / ledger.trades.length) * 100, 1) : null,
    positions,
    plans,
    trades: ledger.trades.slice().reverse().slice(0, 60),
  };
}

function validateStopPrice(side, refPrice, stop) {
  if (stop === null || stop === undefined || stop === '') return null;
  const st = Number(stop);
  if (!Number.isFinite(st) || st <= 0) throw new Error('止损价必须为正数');
  if (side === 'long' && st >= refPrice) {
    throw new Error(`做多止损价 (${st}) 必须低于入场/触发价 (${refPrice})`);
  }
  if (side === 'short' && st <= refPrice) {
    throw new Error(`做空止损价 (${st}) 必须高于入场/触发价 (${refPrice})`);
  }
  return st;
}

async function placeOrder(stateDir, params) {
  const rawSym = String(params.symbol || '').trim();
  if (!rawSym) throw new Error('标的代码不能为空');
  const sym = rawSym.startsWith('op_') ? rawSym : await resolveSymbol(rawSym);
  const side = params.side === 'short' || params.side === 'sell' ? 'short' : 'long';
  const orderKind = params.order_kind || 'paper'; // 'paper' | 'plan' | 'longport'
  const qty = Number(params.qty);
  if (!Number.isFinite(qty) || qty <= 0) throw new Error('委托数量必须大于 0');

  const qmap = sym.startsWith('op_') ? {} : await fetchQuotesMap([sym]);
  const liveQuote = qmap[sym] || {};
  const name = params.name || liveQuote.name || sym;
  const mult = inferMultiplier(sym, toNum(params.multiplier));

  if (orderKind === 'longport') {
    const creds = readBrokerCredentials(stateDir);
    const lpSym = toLongPortSymbol(sym);
    const lpOrderType = params.price ? 'LO' : 'MO';
    const body = {
      symbol: lpSym,
      order_type: lpOrderType,
      side: side === 'short' ? 'Sell' : 'Buy',
      submitted_quantity: String(qty),
      time_in_force: 'Day',
      remark: params.reason || 'egaf-market',
    };
    if (params.price) body.submitted_price = String(params.price);
    const res = await longPortRequest(creds, 'POST', '/v1/trade/order', null, body);
    return { ok: true, kind: 'longport', order_id: res?.order_id, symbol: lpSym };
  }

  const ledger = loadLedger(stateDir);
  if (orderKind === 'plan') {
    const trigger = toNum(params.price) ?? toNum(params.trigger) ?? toNum(liveQuote.last);
    if (!trigger || trigger <= 0) throw new Error('计划委托必须指定有效的触发价');
    const stop = validateStopPrice(side, trigger, params.stop);
    const target = toNum(params.target);
    const plan = {
      id: `P${Date.now()}`,
      symbol: sym,
      name,
      side,
      qty,
      multiplier: mult,
      trigger,
      stop,
      target,
      created_at: nowStamp(),
      reason: String(params.reason || ''),
    };
    ledger.plans.push(plan);
    saveLedger(stateDir, ledger);
    return { ok: true, kind: 'plan', item: plan, portfolio: await buildPortfolioSnapshot(stateDir) };
  }

  // Paper execution (`paper')
  const fillPrice = toNum(params.price) ?? toNum(liveQuote.last);
  if (!fillPrice || fillPrice <= 0) throw new Error('无法获取有效成交价，请手动填写限价');
  const stop = validateStopPrice(side, fillPrice, params.stop);
  const target = toNum(params.target);
  const notional = fillPrice * qty * mult;

  const existing = ledger.positions.find((p) => p.symbol === sym && p.side === side);
  if (existing) {
    const newQty = existing.qty + qty;
    existing.entry = roundN((existing.qty * existing.entry + qty * fillPrice) / newQty, 4);
    existing.qty = newQty;
    if (stop !== null) existing.stop = stop;
    if (target !== null) existing.target = target;
    if (params.reason) existing.reason = [existing.reason, params.reason].filter(Boolean).join('; ');
    existing.updated_at = nowStamp();
  } else {
    ledger.positions.push({
      id: `T${Date.now()}`,
      symbol: sym,
      name,
      side,
      qty,
      multiplier: mult,
      entry: fillPrice,
      last: fillPrice,
      stop,
      target,
      opened_at: nowStamp(),
      reason: String(params.reason || ''),
    });
  }
  ledger.cash = roundN(ledger.cash - notional, 2);
  saveLedger(stateDir, ledger);
  return { ok: true, kind: 'paper', portfolio: await buildPortfolioSnapshot(stateDir) };
}

async function closePosition(stateDir, params) {
  const ledger = loadLedger(stateDir);
  const idx = ledger.positions.findIndex(
    (p) => p.id === params.id || (p.symbol === params.symbol && (!params.side || p.side === params.side))
  );
  if (idx < 0) throw new Error(`未找到持仓: ${params.symbol || params.id}`);
  const pos = ledger.positions[idx];
  const closeQty = toNum(params.qty) ?? pos.qty;
  if (closeQty <= 0 || closeQty > pos.qty) {
    throw new Error(`平仓数量 (${closeQty}) 超出持仓范围 (0, ${pos.qty}]`);
  }
  const qmap = pos.symbol.startsWith('op_') ? {} : await fetchQuotesMap([pos.symbol]);
  const exitPrice = toNum(params.exit_price) ?? toNum(qmap[pos.symbol]?.last) ?? pos.entry;
  const mult = toNum(pos.multiplier, 1);
  const sign = pos.side === 'short' ? -1 : 1;
  const pnl = roundN((exitPrice - pos.entry) * closeQty * mult * sign, 2);
  let rMult = null;
  if (pos.stop && Math.abs(pos.entry - pos.stop) > 0) {
    const risk = Math.abs(pos.entry - pos.stop) * closeQty * mult;
    rMult = roundN(pnl / risk, 2);
  }
  ledger.trades.push({
    id: `${pos.id}-C${Date.now() % 10000}`,
    symbol: pos.symbol,
    name: pos.name,
    side: pos.side,
    qty: closeQty,
    multiplier: mult,
    entry: pos.entry,
    exit: exitPrice,
    pnl,
    r_multiple: rMult,
    opened_at: pos.opened_at || '',
    closed_at: nowStamp(),
    reason: String(params.reason || pos.reason || ''),
  });
  ledger.cash = roundN(ledger.cash + exitPrice * closeQty * mult + (pos.side === 'short' ? pnl : 0), 2);
  if (closeQty >= pos.qty) ledger.positions.splice(idx, 1);
  else pos.qty = roundN(pos.qty - closeQty, 4);
  saveLedger(stateDir, ledger);
  return { ok: true, pnl, portfolio: await buildPortfolioSnapshot(stateDir) };
}

async function cancelPlans(stateDir, ids) {
  const idSet = new Set(Array.isArray(ids) ? ids : [ids]);
  const ledger = loadLedger(stateDir);
  ledger.plans = ledger.plans.filter((p) => !idSet.has(p.id) && !idSet.has(p.symbol));
  saveLedger(stateDir, ledger);
  return { ok: true, portfolio: await buildPortfolioSnapshot(stateDir) };
}

// ------------------------------------------------------------------ Dashboard Bootstrap & RPC Loop

const BENCHMARK_INDICES = ['sh000001', 'sh000300', 'sz399006', 'hkHSTECH', 'yh_^IXIC', 'hf_GC', 'yh_USDCNH=X'];

async function fetchDashboard(stateDir, params = {}) {
  const watchSymbols = loadWatchlist(stateDir);
  const bmList =
    Array.isArray(params.benchmarks) && params.benchmarks.length
      ? params.benchmarks.map((s) => String(s || '').trim()).filter(Boolean)
      : BENCHMARK_INDICES;
  const activeSym = params.symbol ? await resolveSymbol(params.symbol).catch(() => watchSymbols[0]) : watchSymbols[0];
  const period = normalizePeriodCode(params.period ?? params.scale ?? '1D');
  const adj = params.adj || 'qfq';

  const watchGroups = loadWatchlistGroups(stateDir);
  const currentAlerts = loadAlerts(stateDir);
  const alertSyms = currentAlerts
    .filter((a) => a.enabled && !a.triggered && a.symbol)
    .map((a) => a.symbol);

  const [quotesMap, klineData, secBreadth, portfolio, realHoldings] = await Promise.all([
    fetchQuotesMap([...new Set([...bmList, ...watchSymbols, activeSym, ...alertSyms])]),
    fetchKline(activeSym, { period, adj, days: Number(params.days) || 360, state_dir: stateDir }).catch((err) => ({
      symbol: activeSym,
      name: activeSym,
      period,
      adj,
      mode: 'candle',
      bars: [],
      error: err.message,
    })),
    params.include_sectors !== false ? fetchSectorsAndBreadth(params.board_kind || 'industry') : Promise.resolve(null),
    buildPortfolioSnapshot(stateDir),
    buildRealHoldingsSnapshot(stateDir),
  ]);

  const alertEval = evaluateAlertsAgainstQuotes(stateDir, quotesMap);
  const benchmarks = bmList
    .map((s) => quotesMap[s] || quotesMap[normalizeSync(s)])
    .filter(Boolean);
  const watchlist = watchSymbols.map(
    (s) => quotesMap[s] || { symbol: s, name: s, market: marketTagOf(s), last: null, change_pct: 0 }
  );

  return {
    benchmarks,
    watchlist,
    watchlist_groups: watchGroups,
    alerts: alertEval.alerts,
    newly_triggered_alerts: alertEval.newly_triggered,
    active_symbol: activeSym,
    kline: klineData,
    sectors: secBreadth?.sectors || null,
    breadth: secBreadth?.breadth || null,
    portfolio,
    real_holdings: realHoldings,
    updated_at: new Date().toTimeString().slice(0, 8),
  };
}

async function dispatchRpc(msg) {
  const stateDir = msg.state_dir || defaultStateDir;
  ensureDir(stateDir);
  const p = msg.params || {};

  switch (msg.op) {
    case 'ping':
      return { pong: true, broker: readBrokerCredentials(stateDir).mode };
    case 'bootstrap':
    case 'poll':
      return await fetchDashboard(stateDir, p);
    case 'quotes': {
      const syms = Array.isArray(p.symbols)
        ? p.symbols.map((s) => String(s || '').trim()).filter(Boolean)
        : [];
      const qm = await fetchQuotesMap(syms);
      return {
        items: syms.map((s) => qm[s] || qm[normalizeSync(s)]).filter(Boolean),
      };
    }
    case 'kline':
      return await fetchKline(p.symbol, { ...p, state_dir: stateDir });
    case 'f5':
      return await fetchF5Snapshot(await resolveSymbol(p.symbol));
    case 'f9':
      return await fetchF9Profile(p.symbol);
    case 'ann_detail':
      return await fetchAnnouncementDetail(p.art_code);
    case 'review':
      return await fetchReviewDispatch(p.kind || 'telegraph');
    case 'screener':
      return await fetchScreener(stateDir, p);
    case 'watchlist_groups_get':
      return { groups: loadWatchlistGroups(stateDir) };
    case 'watchlist_group_save': {
      const groups = loadWatchlistGroups(stateDir);
      const gid = String(p.id || `grp_${Date.now() % 100000}`).trim();
      const gname = String(p.name || '新分组').trim();
      const idx = groups.findIndex((g) => g.id === gid);
      if (idx >= 0) groups[idx].name = gname;
      else groups.push({ id: gid, name: gname, symbols: p.symbol ? [await resolveSymbol(p.symbol)] : [] });
      return { groups: saveWatchlistGroups(stateDir, groups) };
    }
    case 'watchlist_group_delete': {
      const groups = loadWatchlistGroups(stateDir).filter((g) => g.id !== String(p.id || ''));
      return { groups: saveWatchlistGroups(stateDir, groups) };
    }
    case 'watchlist_group_toggle_sym': {
      const sym = await resolveSymbol(p.symbol);
      const groups = loadWatchlistGroups(stateDir);
      const g = groups.find((x) => x.id === String(p.group_id || ''));
      let added = false;
      if (g) {
        if (g.symbols.includes(sym)) {
          g.symbols = g.symbols.filter((s) => s !== sym);
        } else {
          g.symbols = [sym, ...g.symbols];
          added = true;
        }
      }
      const wl = loadWatchlist(stateDir);
      if (added && !wl.includes(sym)) {
        saveWatchlist(stateDir, [sym, ...wl]);
      }
      return { added, group_id: p.group_id, symbol: sym, groups: saveWatchlistGroups(stateDir, groups) };
    }
    case 'watchlist_pin_top': {
      const sym = await resolveSymbol(p.symbol);
      const cur = loadWatchlist(stateDir);
      const next = [sym, ...cur.filter((x) => x !== sym)];
      saveWatchlist(stateDir, next);
      const qmap = await fetchQuotesMap(next);
      return {
        symbol: sym,
        watchlist: next.map((s) => qmap[s] || { symbol: s, name: s, market: marketTagOf(s) }),
      };
    }
    case 'alerts_get':
      return { alerts: loadAlerts(stateDir) };
    case 'alert_add': {
      const sym = await resolveSymbol(p.symbol);
      const qmap = await fetchQuotesMap([sym]).catch(() => ({}));
      const q = qmap[sym];
      const alerts = loadAlerts(stateDir);
      const item = {
        id: `AL${Date.now() % 1000000}`,
        symbol: sym,
        name: String(p.name || q?.name || sym),
        kind: ['price_above', 'price_below', 'pct_above', 'pct_below'].includes(p.kind)
          ? p.kind
          : 'price_above',
        threshold: roundN(toNum(p.threshold, q?.last || 0), 4),
        enabled: true,
        triggered: false,
        triggered_at: '',
        triggered_val: null,
        note: String(p.note || ''),
      };
      alerts.unshift(item);
      return { alert: item, alerts: saveAlerts(stateDir, alerts) };
    }
    case 'alert_toggle': {
      const alerts = loadAlerts(stateDir);
      const it = alerts.find((a) => a.id === String(p.id || ''));
      if (it) {
        it.enabled = !it.enabled;
        if (it.enabled) {
          it.triggered = false;
          it.triggered_at = '';
        }
      }
      return { alerts: saveAlerts(stateDir, alerts) };
    }
    case 'alert_delete': {
      const alerts = loadAlerts(stateDir).filter((a) => a.id !== String(p.id || ''));
      return { alerts: saveAlerts(stateDir, alerts) };
    }
    case 'alerts_clear_triggered': {
      const alerts = loadAlerts(stateDir).filter((a) => !a.triggered);
      return { alerts: saveAlerts(stateDir, alerts) };
    }
    case 'drawing_add': {
      const sym = await resolveSymbol(p.symbol);
      const kind = ['hline', 'trend', 'fib'].includes(p.kind) ? p.kind : 'hline';
      const cur = loadSymbolDrawings(stateDir, sym);
      if (kind === 'hline') {
        const px = roundN(toNum(p.price), 4);
        if (!px || px <= 0) throw new Error('Invalid drawing price');
        cur.push({
          id: `DR${Date.now() % 100000}`,
          kind: 'hline',
          price: px,
          label: String(p.label || '支撑/压力'),
        });
      } else {
        const pa = roundN(toNum(p.price_a), 4);
        const pb = roundN(toNum(p.price_b), 4);
        if (!pa || !pb || pa <= 0 || pb <= 0) throw new Error('Invalid two-point drawing anchor');
        cur.push({
          id: `DR${Date.now() % 100000}`,
          kind,
          date_a: String(p.date_a || ''),
          price_a: pa,
          date_b: String(p.date_b || ''),
          price_b: pb,
          ray: p.ray !== false,
          label: String(p.label || (kind === 'fib' ? '黄金分割' : '趋势线')),
        });
      }
      return { symbol: sym, drawings: saveSymbolDrawings(stateDir, sym, cur) };
    }
    case 'drawing_undo': {
      const sym = await resolveSymbol(p.symbol);
      const cur = loadSymbolDrawings(stateDir, sym);
      if (cur.length) cur.pop();
      return { symbol: sym, drawings: saveSymbolDrawings(stateDir, sym, cur) };
    }
    case 'drawing_delete': {
      const sym = await resolveSymbol(p.symbol);
      const id = String(p.id || '');
      const cur = loadSymbolDrawings(stateDir, sym).filter((d) => d.id !== id);
      return { symbol: sym, drawings: saveSymbolDrawings(stateDir, sym, cur) };
    }
    case 'drawing_clear': {
      const sym = await resolveSymbol(p.symbol);
      return { symbol: sym, drawings: saveSymbolDrawings(stateDir, sym, []) };
    }
    case 'notes_list': {
      const sym = await resolveSymbol(p.symbol);
      return {
        symbol: sym,
        items: loadSymbolNotes(stateDir, sym),
        note_dates: scanSymbolOrgNoteDates(stateDir, sym),
      };
    }
    case 'note_save': {
      const sym = await resolveSymbol(p.symbol);
      const text = String(p.text || '').trim();
      if (!text) throw new Error('备忘内容不能为空');
      const cur = loadSymbolNotes(stateDir, sym);
      const dateStr =
        p.date && /^20\d{2}-\d{2}-\d{2}/.test(String(p.date))
          ? String(p.date).slice(0, 10)
          : new Date().toISOString().slice(0, 10);
      const item = {
        id: String(p.id || `NT${Date.now()}`),
        date: dateStr,
        created_at: nowStamp(),
        tag: String(p.tag || '盘面备忘'),
        price: toNum(p.price),
        change_pct: toNum(p.change_pct),
        text,
      };
      const next = [item, ...cur.filter((n) => n.id !== item.id)];
      saveSymbolNotes(stateDir, sym, next);
      return {
        symbol: sym,
        item,
        items: next,
        note_dates: scanSymbolOrgNoteDates(stateDir, sym),
      };
    }
    case 'note_delete': {
      const sym = await resolveSymbol(p.symbol);
      const id = String(p.id || '');
      const next = loadSymbolNotes(stateDir, sym).filter((n) => n.id !== id);
      saveSymbolNotes(stateDir, sym, next);
      return {
        symbol: sym,
        items: next,
        note_dates: scanSymbolOrgNoteDates(stateDir, sym),
      };
    }
    case 'multi_pk':
      return await fetchMultiStockPk(stateDir, p);
    case 'real_holdings':
      return await buildRealHoldingsSnapshot(stateDir);
    case 'real_holding_upsert': {
      const sym = await resolveSymbol(p.symbol);
      const qty = toNum(p.qty, 0);
      const cost = toNum(p.cost, 0);
      if (!qty || qty <= 0) throw new Error('持仓数量必须大于 0');
      if (cost === null || cost < 0) throw new Error('成本价无效');
      const cur = loadRealHoldingsRaw(stateDir);
      const idx = cur.findIndex((x) => x.symbol === sym);
      const entry = {
        symbol: sym,
        name: String(p.name || (idx >= 0 ? cur[idx].name : '') || ''),
        qty,
        cost,
        note: String(p.note ?? (idx >= 0 ? cur[idx].note : '') ?? ''),
      };
      if (idx >= 0) cur[idx] = entry;
      else cur.unshift(entry);
      saveRealHoldingsRaw(stateDir, cur);
      return await buildRealHoldingsSnapshot(stateDir);
    }
    case 'real_holding_delete': {
      const sym = normalizeSync(p.symbol) || String(p.symbol || '').trim();
      const cur = loadRealHoldingsRaw(stateDir).filter((x) => x.symbol !== sym);
      saveRealHoldingsRaw(stateDir, cur);
      return await buildRealHoldingsSnapshot(stateDir);
    }
    case 'real_holdings_set': {
      const next = [];
      for (const it of p.items || []) {
        try {
          const sym = await resolveSymbol(it.symbol);
          const qty = toNum(it.qty, 0);
          const cost = toNum(it.cost, 0);
          if (sym && qty > 0 && cost >= 0) {
            const idx = next.findIndex((x) => x.symbol === sym);
            const rec = { symbol: sym, name: String(it.name || ''), qty, cost, note: String(it.note || '') };
            if (idx >= 0) next[idx] = rec;
            else next.push(rec);
          }
        } catch { /* skip invalid */ }
      }
      saveRealHoldingsRaw(stateDir, next);
      return await buildRealHoldingsSnapshot(stateDir);
    }
    case 'health_check':
      return await probeSourceHealth(stateDir);
    case 'search':
      return { items: await searchSymbols(p.query) };
    case 'search_quotes':
      return { query: p.query || '', items: await searchWithLiveQuotes(stateDir, p.query) };
    case 'watchlist_toggle': {
      const sym = await resolveSymbol(p.symbol);
      const cur = loadWatchlist(stateDir);
      const exists = cur.includes(sym);
      const next = exists ? cur.filter((x) => x !== sym) : [sym, ...cur];
      saveWatchlist(stateDir, next);
      const qmap = await fetchQuotesMap(next);
      return {
        symbol: sym,
        in_watchlist: !exists,
        watchlist: next.map((s) => qmap[s] || { symbol: s, name: s, market: marketTagOf(s) }),
      };
    }
    case 'sectors':
    case 'boards':
      return await fetchSectorsAndBreadth(p.kind || 'industry');
    case 'options_chain':
      return await fetchOptionChainDispatch(p.underlying, p.expiry);
    case 'option_kline':
      return await fetchOptionContractKline(p);
    case 'market_radar':
      return await fetchMarketRadar(p.symbol || '');
    case 'watchlist_set': {
      const resolved = [];
      for (const raw of p.symbols || []) {
        try {
          const s = await resolveSymbol(raw);
          if (s && !resolved.includes(s)) resolved.push(s);
        } catch { /* skip invalid */ }
      }
      const saved = saveWatchlist(stateDir, resolved);
      const qmap = await fetchQuotesMap(saved);
      return {
        symbols: saved,
        watchlist: saved.map((s) => qmap[s] || { symbol: s, name: s, market: marketTagOf(s) }),
      };
    }
    case 'watchlist_add': {
      const sym = await resolveSymbol(p.symbol);
      const cur = loadWatchlist(stateDir);
      const next = [sym, ...cur.filter((x) => x !== sym)];
      saveWatchlist(stateDir, next);
      return await fetchDashboard(stateDir, { symbol: sym, scale: p.scale || 240, include_sectors: false });
    }
    case 'portfolio':
      return await buildPortfolioSnapshot(stateDir);
    case 'place_order':
      return await placeOrder(stateDir, p);
    case 'close_position':
      return await closePosition(stateDir, p);
    case 'cancel_plans':
      return await cancelPlans(stateDir, p.ids);
    case 'configure_broker': {
      const cur = readJsonSafe(stateFiles(stateDir).broker, {}) || {};
      const next = { ...cur };
      if (p.mode) next.mode = p.mode;
      if (p.appKey !== undefined) next.appKey = String(p.appKey).trim();
      if (p.appSecret !== undefined) next.appSecret = String(p.appSecret).trim();
      if (p.accessToken !== undefined) next.accessToken = String(p.accessToken).trim();
      if (p.apiBase) next.apiBase = String(p.apiBase).trim();
      writeJsonAtomic(stateFiles(stateDir).broker, next, 0o600);
      return await buildPortfolioSnapshot(stateDir);
    }
    case 'import_pi_market': {
      const { watchlist } = stateFiles(stateDir);
      try { if (fs.existsSync(watchlist)) fs.unlinkSync(watchlist); } catch { /* ignore */ }
      importPiMarketSeedIfNeeded(stateDir);
      return await fetchDashboard(stateDir, p);
    }
    default:
      throw new Error(`Unknown op: ${msg.op}`);
  }
}

const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', async (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  let req;
  try {
    req = JSON.parse(trimmed);
  } catch (err) {
    process.stdout.write(JSON.stringify({ id: null, ok: false, error: `Invalid JSON: ${err.message}` }) + '\n');
    return;
  }
  try {
    const data = await dispatchRpc(req);
    process.stdout.write(JSON.stringify({ id: req.id, ok: true, data }) + '\n');
  } catch (err) {
    process.stdout.write(
      JSON.stringify({ id: req.id, ok: false, error: err?.message || String(err) }) + '\n'
    );
  }
});
