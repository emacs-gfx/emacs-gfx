// Multi-market real-time quote fetchers (CN/HK/US/Futures/FX), search quotes & F5 order-book snapshots.
import {
  SINA_HEADERS, EM_HEADERS, getDefaultStateDir, industryBoardCodeMap,
  cacheGet, cacheSet, lastGoodGet, dedupeInflight, toNum, roundN, fetchText, fetchEmJsonWithMirror,
} from './http.mjs';
import {
  getCachedTicks, putCachedTicks, getCachedDataset, putCachedDataset,
  cnSessionInfo, isCnPostCloseSettled, latestCnTradeDateYmd, isLatestCnSessionSettled,
  resolveSettledTradeDate, queryOhlcvBars,
  upsertSecurityQuotes, upsertIntradayOrderbook, getIntradayOrderbook,
  querySecurityOverview, searchSecuritiesLocal,
} from './storage.mjs';
import { liveStream } from './live-state.mjs';
import {
  CFFEX_NAMES, YAHOO_NAMES, isCnFundSym, isUsSessionSym, isIndexOrBoardSym, convertShanghaiHmsToNewYork,
  rememberCanonicalName, getCanonicalName,
  inferDirectTypeLabel, searchSymbols, resolveSymbol, marketTagOf, resolveEmSecid,
} from './symbols.mjs';
import {
  isCnEquityLotHands, cnLotMultiplier,
  normalizeProviderVolume, normalizeProviderAmount, canonicalVwapFromVolAmt,
} from './units.mjs';
import { loadWatchlist } from './state-files.mjs';

function sanitizeCnTapeTicks(sym, rawTicks, { compactSidebar = false } = {}) {
  if (!Array.isArray(rawTicks) || !rawTicks.length) return [];
  const lo = String(sym || '').toLowerCase();
  if (!/^(sh|sz|bj)\d{6}$/.test(lo) || /^(sh000|sz399|bj899)/.test(lo)) return rawTicks;
  const hasAfterHours = /^(sh68[89]|sz30)/.test(lo);
  const regular = [];
  const afterHours = [];
  for (const tk of rawTicks) {
    const tm = String(tk?.time || '').trim();
    if (!tm) continue;
    if (tm > '15:00:59') {
      if (!hasAfterHours || tm < '15:05:00') continue;
      // Post-close fixed-price trades (`盘后定价交易`) match passively at the closing price;
      // never label them as active sell `'S'` (`↓` green arrow).
      afterHours.push({ ...tk, dir: 'N', session: 'after' });
    } else {
      regular.push(tk);
    }
  }
  if (!compactSidebar) {
    return regular.length ? [...regular, ...afterHours] : afterHours;
  }
  // rawTicks in F5 sidebar is reverse-chronological (`newest first` or sliced).
  // Preserve regular `14:55..15:00` closing auction & continuous tape so 1-lot
  // post-close prints never push the entire regular session off-screen!
  if (!regular.length) return afterHours.slice(0, 20);
  if (!afterHours.length) return regular;
  const firstIsNewest = String(rawTicks[0]?.time || '') >= String(rawTicks[rawTicks.length - 1]?.time || '');
  return firstIsNewest
    ? [...afterHours.slice(0, 2), ...regular]
    : [...regular, ...afterHours.slice(-2)];
}

async function searchWithLiveQuotes(stateDir, query) {
  const q = String(query || '').trim();
  const effStateDir = stateDir || getDefaultStateDir();
  const watchList = loadWatchlist(effStateDir);
  const watchSet = new Set(watchList);

  // Layer 0: Direct SQLite `v_security_overview` relational search (`< 0.8 ms` across 5,450+ stocks,
  // matching code, symbol, Chinese name, and Pinyin initials!).
  const localRows = q
    ? searchSecuritiesLocal(effStateDir, q, 14)
    : querySecurityOverview(effStateDir, watchList.slice(0, 12));
  const settledNow = cnSessionInfo().isPostClose;
  const isPureAsciiTicker = /^[A-Za-z.^=-]{2,10}$/.test(q) && localRows.length < 3;
  if (
    localRows.length > 0 &&
    !isPureAsciiTicker &&
    ((!q && settledNow && localRows.length >= Math.min(6, watchList.length)) ||
      (q && settledNow && localRows.length >= 4 && localRows.every((r) => r.last != null)))
  ) {
    return localRows.slice(0, 14).map((r) => ({
      symbol: r.symbol,
      name: getCanonicalName(r.symbol) || r.name || r.symbol,
      market: r.market || marketTagOf(r.symbol),
      type_label: inferDirectTypeLabel(r.symbol),
      decimals: r.decimals ?? (isCnFundSym(r.symbol) ? 3 : null),
      last: r.last ?? null,
      change: r.change_amt ?? r.change ?? null,
      change_pct: r.change_pct ?? null,
      industry: r.industry_name || '',
      in_watchlist: watchSet.has(r.symbol),
    }));
  }

  let candidates;
  if (!q) {
    const seeds = [...watchSet].slice(0, 12);
    candidates = seeds.map((s) => ({ symbol: s, name: getCanonicalName(s) || s, market: marketTagOf(s), type_label: inferDirectTypeLabel(s) }));
  } else {
    const netCands = await searchSymbols(q).catch(() => []);
    const mergedMap = new Map();
    for (const r of localRows) {
      mergedMap.set(r.symbol, {
        symbol: r.symbol,
        name: r.name || r.symbol,
        market: r.market || marketTagOf(r.symbol),
        type_label: inferDirectTypeLabel(r.symbol),
        local_row: r,
      });
    }
    for (const c of netCands) {
      if (c?.symbol && !mergedMap.has(c.symbol)) {
        mergedMap.set(c.symbol, c);
      }
    }
    candidates = [...mergedMap.values()].slice(0, 14);
  }
  const syms = candidates.map((c) => c.symbol);
  const qmap = syms.length ? await fetchQuotesMap(syms) : {};
  return candidates
    .map((c) => {
      const live = qmap[c.symbol] || c.local_row;
      const canon = getCanonicalName(c.symbol);
      const bestName =
        canon ||
        (isCnFundSym(c.symbol) && c.name && c.name !== c.symbol && !/^\d{6}$/.test(c.name)
          ? c.name
          : live?.name && live.name !== c.symbol
            ? live.name
            : c.name);
      return {
        symbol: c.symbol,
        name: bestName,
        market: live?.market || c.market || marketTagOf(c.symbol),
        type_label: c.type_label || inferDirectTypeLabel(c.symbol),
        decimals: live?.decimals ?? (isCnFundSym(c.symbol) ? 3 : null),
        last: live?.last ?? null,
        change: live?.change ?? live?.change_amt ?? null,
        change_pct: live?.change_pct ?? null,
        in_watchlist: watchSet.has(c.symbol),
      };
    })
    .filter((c) => !q || c.last !== null || !c.symbol.startsWith('yh_'));
}


// ------------------------------------------------------------------ Multi-Market Quotes

function posNum(v) {
  const n = toNum(v);
  return n !== null && n > 0 ? n : null;
}

function normalizeTimeHms(raw) {
  const s = String(raw || '').trim();
  const m = s.match(/(\d{2}:\d{2}:\d{2})/);
  if (m) return m[1];
  const m14 = s.match(/^\d{8}(\d{2})(\d{2})(\d{2})$/);
  if (m14) return `${m14[1]}:${m14[2]}:${m14[3]}`;
  return '';
}

function normalizeTradeDateYmd(raw) {
  const s = String(raw || '').trim();
  if (!s) return '';
  const mIso = s.match(/(\d{4})[-/](\d{2})[-/](\d{2})/);
  if (mIso) return `${mIso[1]}-${mIso[2]}-${mIso[3]}`;
  const m8 = s.match(/^(\d{4})(\d{2})(\d{2})/);
  if (m8) return `${m8[1]}-${m8[2]}-${m8[3]}`;
  return '';
}

// Guard against slower CDN edge nodes or 0.00%/vol=0 fallbacks clobbering a
// fresher quote for the same symbol on the same trading day, while IMMEDIATELY
// rolling over when the exchange `trade_date` advances to a new trading session!
function guardFreshQuote(sym, incoming) {
  if (!incoming || incoming.last == null) return incoming;
  incoming._fetchedAt = Date.now();
  const inTd = normalizeTradeDateYmd(incoming.trade_date);
  if (inTd) incoming.trade_date = inTd;
  const prev = lastGoodGet(`q:${sym}`);
  if (!prev || prev.last == null) return incoming;
  const prevTd = normalizeTradeDateYmd(prev.trade_date);

  // 1. Authoritative exchange trading-date rollover:
  // Any quote carrying a newer exchange `trade_date` (`2026-12-30` > `2026-12-29`)
  // immediately replaces yesterday's `15:00`/`15:35` closing snapshot!
  if (inTd && prevTd) {
    if (inTd > prevTd) return incoming;
    if (inTd < prevTd) return prev;
  }

  const newTime = normalizeTimeHms(incoming.time);
  const oldTime = normalizeTimeHms(prev.time);
  // 2. Fallback cross-session rollover for providers without `trade_date`:
  // if previous quote was a prior-day closing print (`>= 14:55:00`) fetched > 45s ago
  // and incoming quote is a new morning session print (`09:15:00`..`14:50:00`), accept!
  if (
    (!inTd || !prevTd) &&
    oldTime >= '14:55:00' &&
    newTime >= '09:15:00' &&
    newTime < '14:50:00' &&
    Date.now() - Number(prev._fetchedAt || 0) > 45000
  ) {
    return incoming;
  }

  const newVol = toNum(incoming.volume, 0);
  const oldVol = toNum(prev.volume, 0);
  // Reject stale 0.00% zero-volume fallback overwriting live trading/auction quote
  if (
    newVol === 0 &&
    Math.abs(toNum(incoming.change_pct, 0)) < 1e-6 &&
    (oldVol > 0 || Math.abs(toNum(prev.change_pct, 0)) > 1e-4) &&
    (!newTime || !oldTime || newTime <= oldTime)
  ) {
    return prev;
  }
  // Reject strictly older intraday exchange timestamp from lagging CDN node on the SAME trade date
  if (newTime && oldTime && newTime < oldTime && newVol <= oldVol) {
    return prev;
  }
  // Reject lower cumulative volume at same timestamp on the SAME trade date
  if (newTime && oldTime && newTime === oldTime && oldVol > 0 && newVol > 0 && newVol < oldVol) {
    return prev;
  }
  return incoming;
}

function parseSinaOrderBook(sym, f) {
  if (sym.startsWith('hf_') || sym.startsWith('nf_') || /^(sh000|sz399|bj899)/.test(sym)) {
    return null;
  }
  if (!Array.isArray(f) || f.length < 30) return null;
  const div = cnLotMultiplier(sym);
  const bids = [];
  const asks = [];
  let bidSum = 0;
  let askSum = 0;
  for (let lv = 1; lv <= 5; lv++) {
    const bvRaw = toNum(f[8 + lv * 2], 0);
    const bp = posNum(f[9 + lv * 2]);
    const bv = Math.round(bvRaw / div);
    if (bp) {
      bids.push({ level: lv, price: bp, vol: bv });
      bidSum += bv;
    }
    const avRaw = toNum(f[18 + lv * 2], 0);
    const ap = posNum(f[19 + lv * 2]);
    const av = Math.round(avRaw / div);
    if (ap) {
      asks.push({ level: lv, price: ap, vol: av });
      askSum += av;
    }
  }
  asks.sort((a, b) => b.level - a.level);
  const total = bidSum + askSum;
  return {
    asks,
    bids,
    weicha: total > 0 ? roundN(bidSum - askSum, 0) : null,
    weibi: total > 0 ? roundN(((bidSum - askSum) / total) * 100, 2) : null,
  };
}

function parseSinaRow(sym, f) {
  if (sym.startsWith('hf_')) {
    const last = posNum(f[0]);
    const prev = posNum(f[7]);
    const valid = last && prev;
    return {
      symbol: sym,
      name: f[13] || sym.slice(3),
      market: 'FUT',
      last,
      prev_close: prev,
      open: posNum(f[8]),
      high: posNum(f[4]),
      low: posNum(f[5]),
      change: valid ? roundN(last - prev, 4) : null,
      change_pct: valid ? roundN(((last - prev) / prev) * 100, 2) : null,
      volume: toNum(f[14], 0),
      amount: null,
      bid: posNum(f[2]),
      ask: posNum(f[3]),
      trade_date: normalizeTradeDateYmd(f[12]),
      time: f[6] || '',
    };
  }
  if (sym.startsWith('nf_')) {
    if (toNum(f[0]) !== null) {
      const contract = sym.slice(3).toUpperCase();
      const pm = contract.match(/^[A-Z]+/);
      const prod = pm ? CFFEX_NAMES[pm[0]] || pm[0] : contract;
      const rawTail = pm ? contract.slice(pm[0].length) : '';
      const tail = rawTail === '0' ? '主连' : rawTail;
      const last = posNum(f[3]);
      const prev = posNum(f[14]) || posNum(f[13]);
      const valid = last && prev;
      return {
        symbol: sym,
        name: `${prod}${tail}`,
        market: 'FUT',
        last,
        prev_close: prev,
        open: posNum(f[0]),
        high: posNum(f[1]),
        low: posNum(f[2]),
        change: valid ? roundN(last - prev, 4) : null,
        change_pct: valid ? roundN(((last - prev) / prev) * 100, 2) : null,
        volume: toNum(f[4], 0),
        amount: null,
        bid: posNum(f[16]),
        ask: posNum(f[26]),
        trade_date: normalizeTradeDateYmd(f[36]),
        time: f[37] || '',
      };
    }
    const last = posNum(f[8]);
    const prev = posNum(f[10]);
    const valid = last && prev;
    return {
      symbol: sym,
      name: f[0] || sym.slice(3),
      market: 'FUT',
      last,
      prev_close: prev,
      open: posNum(f[2]),
      high: posNum(f[3]),
      low: posNum(f[4]),
      change: valid ? roundN(last - prev, 4) : null,
      change_pct: valid ? roundN(((last - prev) / prev) * 100, 2) : null,
      volume: toNum(f[14], 0),
      amount: null,
      bid: posNum(f[6]),
      ask: posNum(f[7]),
      trade_date: normalizeTradeDateYmd(f[17]),
      time: f[1] || '',
    };
  }
  const prev = posNum(f[2]);
  const bid1 = posNum(f[6]);
  const ask1 = posNum(f[7]);
  // During 09:15–09:25 CN call auction, Sina `f[3]` (last) is 0.000 while `f[6]==f[7]`
  // holds the live indicative match price. Use it so watchlist rows never flicker to 0.00%!
  const auctionMatch =
    !posNum(f[3]) && bid1 && ask1 && Math.abs(bid1 - ask1) < 1e-4 ? bid1 : null;
  const last = posNum(f[3]) || auctionMatch || prev;
  const valid = last && prev;
  const vol = normalizeProviderVolume(sym, f[8], 'sina-quote');
  const amt = toNum(f[9], 0);
  const avgPrice = isIndexOrBoardSym(sym) ? null : canonicalVwapFromVolAmt(sym, vol, amt);
  const fundP = isCnFundSym(sym);
  const rawName = f[0] || sym;
  const canonName = getCanonicalName(sym);
  return {
    symbol: sym,
    name: fundP && canonName ? canonName : rawName,
    market: marketTagOf(sym),
    decimals: fundP ? 3 : null,
    last,
    prev_close: prev,
    open: posNum(f[1]),
    high: posNum(f[4]),
    low: posNum(f[5]),
    change: valid ? roundN(last - prev, 4) : 0,
    change_pct: valid ? roundN(((last - prev) / prev) * 100, 2) : 0,
    volume: vol,
    amount: amt,
    avg_price: avgPrice,
    bid: bid1,
    ask: ask1,
    trade_date: normalizeTradeDateYmd(f[30]),
    time: f[31] || '',
  };
}

async function fetchTencentCnFundNames(symbols) {
  const unseen = (symbols || []).filter((s) => isCnFundSym(s) && !getCanonicalName(s));
  if (!unseen.length) return;
  try {
    const url = `https://qt.gtimg.cn/q=${unseen.map((s) => `s_${s}`).join(',')}`;
    const txt = await fetchText(url, { encoding: 'gb18030', timeoutMs: 2200, retries: 0 });
    for (const rawLine of txt.split(';')) {
      const line = rawLine.trim();
      if (!line.startsWith('v_s_')) continue;
      const eq = line.indexOf('=');
      if (eq < 0) continue;
      const sym = line.slice(4, eq).trim();
      const body = line.slice(eq + 1).trim().replace(/^"|"$/g, '');
      const f = body.split('~');
      if (f[1]) rememberCanonicalName(sym, f[1]);
    }
  } catch { /* keep Sina fallback */ }
}

async function fetchSinaBatch(symbols) {
  if (!symbols.length) return {};
  const needFundNames = symbols.some((s) => isCnFundSym(s) && !getCanonicalName(s));
  const url = `https://hq.sinajs.cn/list=${symbols.join(',')}`;
  const [txt] = await Promise.all([
    fetchText(url, { headers: SINA_HEADERS, encoding: 'gb18030' }),
    needFundNames ? fetchTencentCnFundNames(symbols) : Promise.resolve(),
  ]);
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
  // Use Tencent `r_hk*' prefix for ZERO-DELAY real-time HK quotes & indices
  // (plain `hk*' is 15-minute delayed!). Fall back to plain `hk*' if `r_hk*' is empty.
  const reqList = [];
  for (const s of symbols) {
    reqList.push(`r_${s}`);
  }
  const url = `https://qt.gtimg.cn/q=${reqList.join(',')}`;
  const txt = await fetchText(url, { encoding: 'gb18030' });
  const out = {};
  const parseHkLines = (rawTxt) => {
    for (const rawLine of rawTxt.split(';')) {
      const line = rawLine.trim();
      if (!line.startsWith('v_')) continue;
      const eq = line.indexOf('=');
      if (eq < 0) continue;
      const rawKey = line.slice(2, eq).trim();
      const sym = rawKey.startsWith('r_') ? rawKey.slice(2) : rawKey;
      const body = line.slice(eq + 1).trim().replace(/^"|"$/g, '');
      const f = body.split('~');
      if (f.length < 35) continue;
      const hkPrev = posNum(f[4]);
      const hkLast = posNum(f[3]) ?? hkPrev;
      if (hkLast === null) continue;
      const prevGood = lastGoodGet(`q:${sym}`);
      const normVol = normalizeProviderVolume(sym, f[6], 'tencent-quote');
      out[sym] = {
        symbol: sym,
        name: f[1] || sym,
        market: 'HK',
        last: hkLast,
        prev_close: hkPrev,
        open: posNum(f[5]),
        high: posNum(f[33]),
        low: posNum(f[34]),
        change: toNum(f[31], 0),
        change_pct: toNum(f[32], 0),
        volume: normVol > 0 ? normVol : toNum(prevGood?.volume, 0),
        amount: normalizeProviderAmount(sym, f[37], 'tencent-quote'),
        bid: posNum(f[9]),
        ask: posNum(f[19]),
        pe: toNum(f[39]),
        mcap_yi: toNum(f[45]),
        trade_date: normalizeTradeDateYmd((f[30] || '').split(' ')[0]),
        time: (f[30] || '').split(' ')[1] || '',
      };
    }
  };
  parseHkLines(txt);
  const missing = symbols.filter((s) => !out[s]);
  if (missing.length) {
    try {
      const fbTxt = await fetchText(`https://qt.gtimg.cn/q=${missing.join(',')}`, { encoding: 'gb18030' });
      parseHkLines(fbTxt);
    } catch { /* ignore */ }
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
  const usEquityCodes = [];
  const gbToSym = new Map();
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
    const usPrev = posNum(f[4]);
    out[sym] = {
      symbol: sym,
      us_full: f[2] || rawTicker,
      name: YAHOO_NAMES[rawTicker] || f[1] || rawTicker,
      market: 'US',
      last: posNum(f[3]) ?? usPrev,
      prev_close: usPrev,
      open: posNum(f[5]),
      high: posNum(f[33]),
      low: posNum(f[34]),
      high_52w: posNum(f[48]),
      low_52w: posNum(f[49]),
      change: toNum(f[31], 0),
      change_pct: toNum(f[32], 0),
      volume: toNum(f[6], 0),
      amount: toNum(f[37]),
      bid: posNum(f[9]),
      ask: posNum(f[19]),
      pe: toNum(f[39]),
      mcap_yi: toNum(f[45]),
      trade_date: normalizeTradeDateYmd((f[30] || '').split(' ')[0]),
      time: (f[30] || '').split(' ')[1] || '',
    };
    if (/^[A-Z.]{1,8}$/.test(rawTicker) && !rawTicker.startsWith('^')) {
      const gbc = `gb_${rawTicker.toLowerCase().replace('.', '$')}`;
      gbToSym.set(gbc, sym);
      usEquityCodes.push(gbc);
    }
  }
  // Attach live US Pre-Market / After-Hours quote (`ext_session`, `ext_price`, `ext_change_pct`)
  // in a single 35ms Sina `gb_*` batch request so `看盘` header & F5 show extended-hours pricing!
  if (usEquityCodes.length > 0) {
    try {
      const gbTxt = await fetchText(`https://hq.sinajs.cn/list=${usEquityCodes.join(',')}`, {
        headers: SINA_HEADERS,
        encoding: 'gb18030',
        timeoutMs: 1800,
        retries: 0,
      });
      const re = /var hq_str_([^=]+)="([^"]*)";/g;
      let m;
      while ((m = re.exec(gbTxt)) !== null) {
        const sym = gbToSym.get(m[1]);
        const q = sym ? out[sym] : null;
        if (!q || !m[2]) continue;
        const sf = m[2].split(',');
        const extPx = posNum(sf[21]);
        const extPct = toNum(sf[22]);
        const extChg = toNum(sf[23]);
        const extTs = String(sf[24] || '').trim();
        const hi52 = posNum(sf[8]);
        const lo52 = posNum(sf[9]);
        if (hi52 && !q.high_52w) q.high_52w = hi52;
        if (lo52 && !q.low_52w) q.low_52w = lo52;
        if (extPx && extPx > 0 && extTs) {
          const isPre = /\b0?[4-8]:\d{2}AM\b|\b0?9:[0-2]\dAM\b/i.test(extTs);
          const isPost = /\b0?[4-7]:\d{2}PM\b|\b0?8:00PM\b/i.test(extTs);
          if (isPre || isPost) {
            q.ext_session = isPre ? 'pre' : 'post';
            q.ext_label = isPre ? '盘前' : '盘后';
            q.ext_price = extPx;
            q.ext_change = extChg ?? roundN(extPx - (q.last || extPx), 4);
            q.ext_change_pct = extPct ?? (q.last > 0 ? roundN(((extPx - q.last) / q.last) * 100, 2) : 0);
            q.ext_time = extTs;
            q.ext_vol = toNum(sf[27], 0);
          }
        }
      }
    } catch { /* optional extended-hours enrichment */ }
  }
  return out;
}

const SINA_GLOBAL_INDEX_MAP = {
  'yh_^KS11':  { code: 'znb_KOSPI', kind: 'znb', name: '韩国KOSPI', market: 'INTL-IDX' },
  'yh_^N225':  { code: 'znb_NKY',   kind: 'znb', name: '日经225',   market: 'INTL-IDX' },
  'yh_^GDAXI': { code: 'znb_DAX',   kind: 'znb', name: '德国DAX',   market: 'INTL-IDX' },
  'yh_^FTSE':  { code: 'znb_UKX',   kind: 'znb', name: '英国富时100', market: 'INTL-IDX' },
  'yh_^FCHI':  { code: 'znb_CAC',   kind: 'znb', name: '法国CAC40', market: 'INTL-IDX' },
  'yh_^TWII':  { code: 'znb_TWSE',  kind: 'znb', name: '台湾加权',  market: 'INTL-IDX' },
  'yh_^SOX':   { code: 'gb_$sox',   kind: 'gb',  name: '费城半导体', market: 'US' },
};

async function fetchSinaGlobalIndicesBatch(symbols) {
  const codeToSym = new Map();
  const reqCodes = [];
  for (const sym of symbols || []) {
    const spec = SINA_GLOBAL_INDEX_MAP[sym];
    if (spec) {
      codeToSym.set(spec.code, { sym, ...spec });
      reqCodes.push(spec.code);
    }
  }
  if (!reqCodes.length) return {};
  const txt = await fetchText(`https://hq.sinajs.cn/list=${reqCodes.join(',')}`, {
    headers: SINA_HEADERS,
    encoding: 'gb18030',
  });
  const out = {};
  const re = /var hq_str_([^=]+)="([^"]*)";/g;
  let m;
  while ((m = re.exec(txt)) !== null) {
    const rawCode = m[1].trim();
    const spec = codeToSym.get(rawCode);
    const body = m[2];
    if (!spec || !body) continue;
    const f = body.split(',');
    if (spec.kind === 'gb') {
      const last = posNum(f[1]);
      if (last === null) continue;
      const prev = posNum(f[26]);
      const dtParts = String(f[3] || '').trim().split(/\s+/);
      out[spec.sym] = {
        symbol: spec.sym,
        name: getCanonicalName(spec.sym) || spec.name,
        market: spec.market,
        last,
        prev_close: prev,
        open: posNum(f[5]),
        high: posNum(f[6]),
        low: posNum(f[7]),
        change: toNum(f[4]) ?? (prev ? roundN(last - prev, 4) : 0),
        change_pct: toNum(f[2]) ?? (prev ? roundN(((last - prev) / prev) * 100, 2) : 0),
        volume: toNum(f[10], 0),
        amount: null,
        trade_date: /^\d{4}-\d{2}-\d{2}$/.test(dtParts[0] || '') ? dtParts[0] : '',
        time: dtParts[1] || '',
      };
    } else {
      const last = posNum(f[1]);
      if (last === null) continue;
      const chg = toNum(f[2], 0);
      const pct = toNum(f[3], 0);
      const prev = posNum(f[9]) ?? (Math.abs(chg) > 0 && last > chg ? roundN(last - chg, 4) : null);
      out[spec.sym] = {
        symbol: spec.sym,
        name: getCanonicalName(spec.sym) || spec.name,
        market: spec.market,
        last,
        prev_close: prev,
        open: posNum(f[8]),
        high: posNum(f[10]),
        low: posNum(f[11]),
        change: chg,
        change_pct: pct,
        volume: toNum(f[12], 0),
        amount: null,
        trade_date: /^\d{4}-\d{2}-\d{2}$/.test(String(f[6] || '')) ? String(f[6]) : '',
        time: /^\d{2}:\d{2}/.test(String(f[7] || '')) ? String(f[7]) : '',
      };
    }
  }
  return out;
}

async function fetchEastmoneyGlobalQuotesBatch(symbols) {
  if (!symbols?.length) return {};
  const secToSym = new Map();
  await Promise.all(
    symbols.map(async (sym) => {
      const secid = await resolveEmSecid(sym).catch(() => null);
      if (secid && /^(90|100|101|102|103|104|112|113|114|115|124|133|134|142|171|220|251)\./.test(secid)) {
        secToSym.set(secid, sym);
      }
    })
  );
  if (!secToSym.size) return {};
  const secids = [...secToSym.keys()].join(',');
  const u = `https://push2.eastmoney.com/api/qt/ulist.np/get?ut=fa5fd1943c7b386f172d6893dbfba10b&fltt=2&invt=2&secids=${encodeURIComponent(secids)}&fields=f2,f3,f4,f5,f6,f12,f13,f14,f15,f16,f17,f18,f86`;
  const d = (await fetchEmJsonWithMirror(u, { timeoutMs: 2200 }))?.data;
  const out = {};
  for (const row of d?.diff || []) {
    const sid = `${row.f13}.${row.f12}`;
    const sym = secToSym.get(sid);
    if (!sym) continue;
    const last = posNum(row.f2);
    const prev = posNum(row.f18);
    const effLast = last ?? prev;
    if (effLast === null) continue;
    const rawTicker = sym.startsWith('yh_') ? sym.slice(3) : sym;
    const tsEpoch = toNum(row.f86, 0);
    let td = '';
    let hms = '';
    if (tsEpoch > 1e8) {
      const shFmt = new Intl.DateTimeFormat('en-CA', {
        timeZone: 'Asia/Shanghai',
        year: 'numeric',
        month: '2-digit',
        day: '2-digit',
        hour: '2-digit',
        minute: '2-digit',
        second: '2-digit',
        hour12: false,
      });
      const pts = Object.fromEntries(shFmt.formatToParts(new Date(tsEpoch * 1000)).map((p) => [p.type, p.value]));
      td = `${pts.year}-${pts.month}-${pts.day}`;
      hms = `${pts.hour === '24' ? '00' : pts.hour}:${pts.minute}:${pts.second}`;
    }
    const nm =
      getCanonicalName(sym) ||
      YAHOO_NAMES[rawTicker] ||
      (row.f14 && row.f14 !== '-' ? String(row.f14) : sym);
    out[sym] = {
      symbol: sym,
      name: nm,
      market: marketTagOf(sym),
      last: effLast,
      prev_close: prev,
      open: posNum(row.f17),
      high: posNum(row.f15),
      low: posNum(row.f16),
      change: toNum(row.f4) ?? (prev ? roundN(effLast - prev, 4) : 0),
      change_pct: toNum(row.f3) ?? (prev ? roundN(((effLast - prev) / prev) * 100, 2) : 0),
      volume: toNum(row.f5, 0),
      amount: toNum(row.f6, null),
      trade_date: td,
      time: hms,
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
    trade_date: normalizeTradeDateYmd(f[17] || f[10]),
    time: f[0] || '',
  };
}

async function fetchTencentCnBatch(symbols) {
  const cnSyms = (symbols || []).filter((s) => /^(sh|sz|bj)\d{6}$/.test(s));
  if (!cnSyms.length) return {};
  const url = `https://qt.gtimg.cn/q=${cnSyms.join(',')}`;
  const txt = await fetchText(url, { encoding: 'gb18030', timeoutMs: 3200 });
  const out = {};
  for (const rawLine of txt.split(';')) {
    const line = rawLine.trim();
    if (!line.startsWith('v_')) continue;
    const eq = line.indexOf('=');
    if (eq < 0) continue;
    const sym = line.slice(2, eq).trim();
    if (!/^(sh|sz|bj)\d{6}$/.test(sym)) continue;
    const body = line.slice(eq + 1).trim().replace(/^"|"$/g, '');
    const f = body.split('~');
    if (f.length < 35) continue;
    const prev = posNum(f[4]);
    const bid1 = posNum(f[9]);
    const ask1 = posNum(f[19]);
    const auctionMatch =
      !posNum(f[3]) && bid1 && ask1 && Math.abs(bid1 - ask1) < 1e-4 ? bid1 : null;
    const last = posNum(f[3]) ?? auctionMatch ?? prev;
    if (last === null) continue;
    const fundP = isCnFundSym(sym);
    if (fundP && f[1]) rememberCanonicalName(sym, f[1]);
    const vol = normalizeProviderVolume(sym, f[6], 'tencent-quote');
    const amt = normalizeProviderAmount(sym, f[37], 'tencent-quote');
    const valid = last !== null && prev !== null && prev > 0;
    const ts = String(f[30] || '').trim();
    const hms =
      ts.length >= 14
        ? `${ts.slice(8, 10)}:${ts.slice(10, 12)}:${ts.slice(12, 14)}`
        : normalizeTimeHms(ts);
    out[sym] = {
      symbol: sym,
      name: (fundP && getCanonicalName(sym)) || f[1] || sym,
      market: marketTagOf(sym),
      decimals: fundP ? 3 : null,
      last,
      prev_close: prev,
      open: posNum(f[5]),
      high: posNum(f[33]),
      low: posNum(f[34]),
      change: toNum(f[31]) ?? (valid ? roundN(last - prev, 4) : 0),
      change_pct: toNum(f[32]) ?? (valid ? roundN(((last - prev) / prev) * 100, 2) : 0),
      volume: vol,
      amount: amt,
      avg_price: isIndexOrBoardSym(sym) ? null : canonicalVwapFromVolAmt(sym, vol, amt),
      bid: bid1,
      ask: ask1,
      trade_date: normalizeTradeDateYmd(ts),
      time: hms,
    };
  }
  return out;
}

async function fetchQuotesMap(rawSymbols, { force = false } = {}) {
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
  const needEmBoard = [];
  const needHk = [];
  const needUs = [];
  for (const sym of normList) {
    if (
      !force &&
      liveStream.active &&
      liveStream.symbol === sym &&
      liveStream.quote &&
      Date.now() - liveStream.lastEventAt < 5000
    ) {
      out[sym] = liveStream.quote;
      continue;
    }
    const hit = !force ? cacheGet(`q:${sym}`, 650) : null;
    if (hit) {
      out[sym] = hit;
      continue;
    }
    if (/^bk\d{4}$/i.test(sym)) needEmBoard.push(sym);
    else if (sym.startsWith('hk')) needHk.push(sym);
    else if (sym.startsWith('yh_')) needUs.push(sym);
    else if (!sym.startsWith('op_')) needSina.push(sym);
  }

  await Promise.all([
    (async () => {
      if (!needEmBoard.length) return;
      try {
        const bkMap = await fetchEastmoneyGlobalQuotesBatch(needEmBoard);
        for (const [k, v] of Object.entries(bkMap)) {
          if (v?.name && v.name !== k) rememberCanonicalName(k, v.name);
          out[k] = cacheSet(`q:${k}`, guardFreshQuote(k, v));
        }
      } catch { /* ignore */ }
    })(),
    (async () => {
      if (!needSina.length) return;
      try {
        const map = await fetchSinaBatch(needSina);
        for (const [k, v] of Object.entries(map)) {
          out[k] = cacheSet(`q:${k}`, guardFreshQuote(k, v));
        }
      } catch { /* failover to Tencent batch below */ }
      const remSina = needSina.filter((s) => !out[s]);
      const remCn = remSina.filter((s) => /^(sh|sz|bj)\d{6}$/.test(s));
      const remGlobal = remSina.filter((s) => s.startsWith('hf_') || s.startsWith('nf_'));
      await Promise.all([
        (async () => {
          if (!remCn.length) return;
          try {
            const tcMap = await fetchTencentCnBatch(remCn);
            for (const [k, v] of Object.entries(tcMap)) {
              out[k] = cacheSet(`q:${k}`, guardFreshQuote(k, v));
            }
          } catch { /* ignore partial failure */ }
        })(),
        (async () => {
          if (!remGlobal.length) return;
          try {
            const emMap = await fetchEastmoneyGlobalQuotesBatch(remGlobal);
            for (const [k, v] of Object.entries(emMap)) {
              out[k] = cacheSet(`q:${k}`, guardFreshQuote(k, v));
            }
          } catch { /* ignore */ }
        })(),
      ]);
    })(),
    (async () => {
      if (!needHk.length) return;
      try {
        const map = await fetchTencentHkBatch(needHk);
        for (const [k, v] of Object.entries(map)) {
          out[k] = cacheSet(`q:${k}`, guardFreshQuote(k, v));
        }
      } catch { /* ignore partial failure */ }
    })(),
    (async () => {
      if (!needUs.length) return;
      try {
        if (needUs.includes('yh_USDCNH=X')) {
          const fx = await fetchSinaFxQuote('yh_USDCNH=X');
          if (fx) out['yh_USDCNH=X'] = cacheSet('q:yh_USDCNH=X', guardFreshQuote('yh_USDCNH=X', fx));
        }
        const remSinaGlobal = needUs.filter((s) => !out[s] && SINA_GLOBAL_INDEX_MAP[s]);
        if (remSinaGlobal.length) {
          const sgMap = await fetchSinaGlobalIndicesBatch(remSinaGlobal).catch(() => ({}));
          for (const [k, v] of Object.entries(sgMap)) {
            out[k] = cacheSet(`q:${k}`, guardFreshQuote(k, v));
          }
        }
        const remUs = needUs.filter((s) => !out[s]);
        if (remUs.length) {
          const usMap = await fetchTencentUsBatch(remUs);
          for (const [k, v] of Object.entries(usMap)) {
            out[k] = cacheSet(`q:${k}`, guardFreshQuote(k, v));
          }
        }
        const remGlobalIdx = needUs.filter((s) => !out[s]);
        if (remGlobalIdx.length) {
          const emGlobal = await fetchEastmoneyGlobalQuotesBatch(remGlobalIdx).catch(() => ({}));
          for (const [k, v] of Object.entries(emGlobal)) {
            out[k] = cacheSet(`q:${k}`, guardFreshQuote(k, v));
          }
        }
      } catch { /* fallback to yahoo below */ }
      const stillMissing = needUs.filter((s) => !out[s]);
      await Promise.all(
        stillMissing.map(async (sym) => {
          try {
            out[sym] = cacheSet(`q:${sym}`, guardFreshQuote(sym, await fetchYahooSingle(sym)));
          } catch { /* ignore */ }
        })
      );
    })(),
  ]);
  const missingForSql = [];
  for (const sym of normList) {
    if (!out[sym]) {
      const stale = lastGoodGet(`q:${sym}`);
      if (stale) out[sym] = stale;
      else missingForSql.push(sym);
    }
  }
  if (missingForSql.length) {
    const localOv = querySecurityOverview(getDefaultStateDir(), missingForSql);
    for (const r of localOv) {
      if (r?.symbol && r.last > 0) {
        out[r.symbol] = {
          symbol: r.symbol,
          name: r.name || r.symbol,
          market: r.market || marketTagOf(r.symbol),
          decimals: r.decimals,
          last: r.last,
          prev_close: r.prev_close,
          open: r.open,
          high: r.high,
          low: r.low,
          change: r.change_amt ?? r.change ?? 0,
          change_pct: r.change_pct ?? 0,
          volume: r.volume ?? 0,
          amount: r.amount ?? 0,
          avg_price: r.avg_price,
          turnover_pct: r.turnover_pct,
          amplitude_pct: r.amplitude_pct,
          vol_ratio: r.vol_ratio,
          pe_ttm: r.pe_ttm,
          pe_dyn: r.pe_dyn ?? r.pe_ttm,
          pb: r.pb,
          roe: r.roe,
          total_cap: r.total_cap,
          float_cap: r.float_cap,
          mcap_yi: r.mcap_yi,
          industry: r.industry_name || '',
          chg_3d: r.chg_3d,
          chg_5d: r.chg_5d,
          chg_10d: r.chg_10d,
          chg_20d: r.chg_20d,
          chg_60d: r.chg_60d,
          chg_ytd: r.chg_ytd,
          trade_date: r.trade_date || '',
          time: r.quote_time || '',
        };
      }
    }
  }
  await enrichBatchQuoteMetrics(out, normList);
  const fetchedFresh =
    needEmBoard.length > 0 || needSina.length > 0 || needHk.length > 0 || needUs.length > 0;
  if (fetchedFresh) {
    try {
      upsertSecurityQuotes(getDefaultStateDir(), out);
    } catch { /* non-fatal write-through */ }
  }
  return out;
}

const _cnIndustryCache = new Map();
const _dailyReturnRefCache = new Map();
const _priceSpeedRing = new Map();
let _ulistCooldownUntil = 0;

function deriveLocalPeriodReturnsAndSpeed(sym, q, stateDir, { warmOnly = false } = {}) {
  if (!q || !Number.isFinite(q.last) || q.last <= 0) return;
  const now = Date.now();
  // 1. Live 5-minute rolling price ring for real-time `speed_pct` (`涨速`)
  let ring = _priceSpeedRing.get(sym);
  if (!ring) {
    ring = [];
    _priceSpeedRing.set(sym, ring);
  }
  if (!ring.length || now - ring[ring.length - 1].ts >= 8000) {
    ring.push({ ts: now, px: q.last });
    while (ring.length > 48 && now - ring[0].ts > 360000) ring.shift();
  }
  if (q.speed_pct == null && ring.length >= 2) {
    let ref = ring[0];
    for (let i = ring.length - 1; i >= 0; i--) {
      if (now - ring[i].ts >= 240000) {
        ref = ring[i];
        break;
      }
    }
    if (ref && ref.px > 0 && now - ref.ts >= 20000) {
      q.speed_pct = roundN(((q.last - ref.px) / ref.px) * 100, 2);
    }
  }
  if (!stateDir) return;
  // 2. Fallback intraday `1d` bar 5-minute `speed_pct` (settled or mid-session)
  if (q.speed_pct == null && !warmOnly) {
    const intraKey = `sp1d:${sym}:${q.trade_date || ''}`;
    let intraSpeed = cacheGet(intraKey, 15000);
    if (intraSpeed === null) {
      try {
        const hit1d = queryOhlcvBars(stateDir, sym, '1d', 'qfq', { limit: 16 });
        const bars = hit1d?.bars || [];
        if (bars.length >= 6) {
          const curPx = toNum(bars[bars.length - 1]?.close);
          const refPx = toNum(bars[bars.length - 6]?.close);
          intraSpeed = curPx && refPx && refPx > 0 ? roundN(((curPx - refPx) / refPx) * 100, 2) : false;
        } else {
          intraSpeed = false;
        }
      } catch {
        intraSpeed = false;
      }
      cacheSet(intraKey, intraSpeed);
    }
    if (typeof intraSpeed === 'number') q.speed_pct = intraSpeed;
  }
  // 3. Cached daily `1D` reference closes & 1Y high/low/limit-up stats:
  //    `chg_5d`, `chg_10d`, `chg_20d`, `chg_60d`, `chg_mtd`, `chg_ytd`, `chg_1y`,
  //    `dd_52w_pct`, `amp_1y_pct`, and `zt_days_1y`.
  const td = q.trade_date || '';
  let refEntry = _dailyReturnRefCache.get(sym);
  // Previous settled trading days' reference closes do not change within the same `td'
  if (!refEntry || (td && refEntry.td && refEntry.td !== td) || now - refEntry.ts > 6 * 3600 * 1000) {
    if (warmOnly) return;
    let ref5d = null, ref10d = null, ref20d = null, ref60d = null;
    let refMtd = null, refYtd = null, ref1y = null;
    let hi52w = null, lo52w = null, ztDays1y = null;
    try {
      const hitD = queryOhlcvBars(stateDir, sym, '1D', 'qfq', { limit: 270 });
      const bars = hitD?.bars || [];
      const n = bars.length;
      if (n >= 4) {
        const lastBarDay = String(bars[n - 1]?.day || '');
        const hasToday = Boolean(td && lastBarDay === td);
        const atBack = (k) => {
          const idx = hasToday ? n - 1 - k : n - k;
          return idx >= 0 ? toNum(bars[idx]?.close) : null;
        };
        ref5d = atBack(5);
        ref10d = atBack(10);
        ref20d = atBack(20);
        ref60d = atBack(60);
        ref1y = atBack(250) ?? (n >= 180 ? toNum(bars[0]?.close) : null);
        const refDay = td || lastBarDay;
        const yr = refDay.slice(0, 4);
        const ym = refDay.slice(0, 7);
        for (let i = 0; i < n; i++) {
          const d = String(bars[i]?.day || '');
          if (refYtd === null && yr && d.startsWith(yr)) {
            refYtd = i > 0 ? toNum(bars[i - 1]?.close) : (d <= `${yr}-01-16` ? (toNum(bars[i]?.open) ?? toNum(bars[i]?.close)) : null);
          }
          if (refMtd === null && ym && d.startsWith(ym)) {
            refMtd = i > 0 ? toNum(bars[i - 1]?.close) : (toNum(bars[i]?.open) ?? toNum(bars[i]?.close));
          }
        }
        const win = bars.slice(Math.max(0, n - 252));
        const ztThresh = /^(sh688|sz30)/.test(sym) ? 19.5 : /^bj/.test(sym) ? 29.3 : 9.75;
        const isCnEq = /^(sh|sz|bj)\d{6}$/.test(sym) && !/^(sh000|sz399|bj899)/.test(sym) && !isCnFundSym(sym);
        let hi = -Infinity, lo = Infinity, zt = 0;
        for (let i = 0; i < win.length; i++) {
          const b = win[i];
          const bh = toNum(b?.high, b?.close);
          const bl = toNum(b?.low, b?.close);
          if (bh !== null && bh > hi) hi = bh;
          if (bl !== null && bl > 0 && bl < lo) lo = bl;
          if (isCnEq && i > 0) {
            const pc = toNum(win[i - 1]?.close);
            const cc = toNum(b?.close);
            if (pc && pc > 0 && cc && ((cc - pc) / pc) * 100 >= ztThresh) zt += 1;
          }
        }
        if (Number.isFinite(hi) && hi > 0) hi52w = hi;
        if (Number.isFinite(lo) && lo > 0 && lo < Infinity) lo52w = lo;
        if (isCnEq && win.length >= 10) ztDays1y = zt;
      }
    } catch { /* ignore */ }
    refEntry = { td, ts: now, ref5d, ref10d, ref20d, ref60d, refMtd, refYtd, ref1y, hi52w, lo52w, ztDays1y };
    _dailyReturnRefCache.set(sym, refEntry);
  }
  const pctFrom = (ref) => (ref && ref > 0 ? roundN(((q.last - ref) / ref) * 100, 2) : null);
  if (q.chg_5d == null && refEntry.ref5d) q.chg_5d = pctFrom(refEntry.ref5d);
  if (q.chg_10d == null && refEntry.ref10d) q.chg_10d = pctFrom(refEntry.ref10d);
  if (q.chg_20d == null && refEntry.ref20d) q.chg_20d = pctFrom(refEntry.ref20d);
  if (q.chg_60d == null && refEntry.ref60d) q.chg_60d = pctFrom(refEntry.ref60d);
  if (q.chg_mtd == null && refEntry.refMtd) q.chg_mtd = pctFrom(refEntry.refMtd);
  if (q.chg_ytd == null && refEntry.refYtd) q.chg_ytd = pctFrom(refEntry.refYtd);
  if (q.ytd_pct == null && q.chg_ytd != null) q.ytd_pct = q.chg_ytd;
  if (q.chg_1y == null && refEntry.ref1y) q.chg_1y = pctFrom(refEntry.ref1y);
  const effHi = Math.max(toNum(q.high_52w, 0) || 0, refEntry.hi52w || 0, toNum(q.high, 0) || 0, q.last);
  const effLoCandidates = [toNum(q.low_52w), refEntry.lo52w, toNum(q.low), q.last].filter((x) => x !== null && x > 0);
  const effLo = effLoCandidates.length ? Math.min(...effLoCandidates) : null;
  if (q.dd_52w_pct == null && effHi > 0 && (refEntry.hi52w || q.high_52w)) {
    q.dd_52w_pct = roundN(((q.last - effHi) / effHi) * 100, 2);
  }
  if (q.amp_1y_pct == null && effHi > 0 && effLo && effLo > 0 && (refEntry.lo52w || q.low_52w)) {
    q.amp_1y_pct = roundN(((effHi - effLo) / effLo) * 100, 2);
  }
  if (q.zt_days_1y == null && refEntry.ztDays1y !== null) {
    q.zt_days_1y = refEntry.ztDays1y;
  }
}

async function fetchCnIndustryLabelsBatch(cnEquities) {
  const missing = [];
  for (const sym of cnEquities) {
    if (_cnIndustryCache.has(sym)) continue;
    if (isCnFundSym(sym)) {
      _cnIndustryCache.set(sym, 'ETF基金');
      continue;
    }
    if (/^(sh000|sz399|bj899)/.test(sym)) {
      _cnIndustryCache.set(sym, '核心指数');
      continue;
    }
    missing.push(sym);
  }
  if (!missing.length) return;
  try {
    for (let i = 0; i < missing.length; i += 50) {
      const batch = missing.slice(i, i + 50);
      const secucodes = batch
        .map((s) => `"${s.slice(2)}.${s.slice(0, 2).toUpperCase()}"`)
        .join(',');
      const filter = encodeURIComponent(`(SECUCODE in (${secucodes}))`);
      const u = `https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_F10_BASIC_ORGINFO&columns=SECUCODE,EM2016&filter=${filter}&pageSize=50`;
      const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 2200, retries: 0 }));
      for (const row of j?.result?.data || []) {
        const sc = String(row?.SECUCODE || '');
        const m = sc.match(/^(\d{6})\.(SH|SZ|BJ)$/i);
        if (!m) continue;
        const sym = `${m[2].toLowerCase()}${m[1]}`;
        const rawInd = String(row?.EM2016 || '').trim();
        if (rawInd) {
          const parts = rawInd.split('-').map((x) => x.trim()).filter(Boolean);
          _cnIndustryCache.set(sym, parts[parts.length - 1] || rawInd);
        }
      }
    }
  } catch { /* best-effort */ }
}

async function enrichBatchQuoteMetrics(out, symbols) {
  const stateDir = getDefaultStateDir();
  const missingCnSyms = [];
  const missingCnSecids = [];
  const secToSym = new Map();
  for (const sym of symbols || []) {
    const q = out[sym];
    if (!q) continue;
    // 1. Zero-network instant derivations (amplitude, HK/US Tencent PE, cap & industry tag)
    if (
      q.amplitude_pct == null &&
      Number.isFinite(q.high) &&
      Number.isFinite(q.low) &&
      Number.isFinite(q.prev_close) &&
      q.prev_close > 0 &&
      q.high >= q.low
    ) {
      q.amplitude_pct = roundN(((q.high - q.low) / q.prev_close) * 100, 2);
    }
    if (q.pe_dyn == null && Number.isFinite(q.pe)) q.pe_dyn = q.pe;
    if (q.total_cap == null && Number.isFinite(q.mcap_yi) && q.mcap_yi > 0) {
      q.total_cap = Math.round(q.mcap_yi * 1e8);
    }
    if (!q.industry) {
      if (_cnIndustryCache.has(sym)) q.industry = _cnIndustryCache.get(sym);
      else if (isCnFundSym(sym)) q.industry = 'ETF基金';
      else if (/^(sh000|sz399|bj899)/.test(sym)) q.industry = '核心指数';
      else if (sym.startsWith('hk')) q.industry = '港股核心';
      else if (sym.startsWith('yh_')) q.industry = '美股核心';
      else if (sym.startsWith('hf_') || CFFEX_NAMES[sym]) q.industry = '期货商品';
    }
    if (/^(sh|sz|bj)\d{6}$/.test(sym) && !/^(sh000|sz399|bj899)/.test(sym)) {
      const extHit = cacheGet(`qext:${sym}`, 4500);
      if (extHit) {
        Object.assign(q, extHit);
      } else {
        missingCnSyms.push(sym);
        const sid = `${sym.startsWith('sh') ? 1 : 0}.${sym.slice(2)}`;
        secToSym.set(sid, sym);
        missingCnSecids.push(sid);
      }
    }
    deriveLocalPeriodReturnsAndSpeed(sym, q, stateDir);
  }
  if (!missingCnSyms.length) return;

  await Promise.all([
    // A. Reliable 60ms Tencent batch (`qt.gtimg.cn`) for turnover%, PE, float_cap, total_cap, vol_ratio & s_pk main flow
    (async () => {
      try {
        const eqSyms = missingCnSyms.filter((s) => !isCnFundSym(s));
        const qItems = [...missingCnSyms, ...eqSyms.map((s) => `s_pk${s}`)];
        for (let i = 0; i < qItems.length; i += 64) {
          const chunk = qItems.slice(i, i + 64).join(',');
          const txt = await fetchText(`https://qt.gtimg.cn/q=${chunk}`, {
            encoding: 'gb18030',
            timeoutMs: 2200,
            retries: 0,
          });
          const pkRatioMap = new Map();
          const quoteExtMap = new Map();
          for (const rawLine of txt.split(';')) {
            const line = rawLine.trim();
            if (!line.startsWith('v_')) continue;
            const eq = line.indexOf('=');
            if (eq < 0) continue;
            const key = line.slice(2, eq).trim();
            const body = line.slice(eq + 1).trim().replace(/^"|"$/g, '');
            if (!body) continue;
            if (key.startsWith('s_pk')) {
              const sym = key.slice(4);
              const pf = body.split('~');
              const mb = toNum(pf[0]);
              const ms = toNum(pf[1]);
              if (mb !== null && ms !== null) pkRatioMap.set(sym, mb - ms);
              continue;
            }
            if (!out[key]) continue;
            const f = body.split('~');
            if (f.length < 46) continue;
            const ext = quoteExtMap.get(key) || {};
            const turn = toNum(f[38]);
            const pe = toNum(f[39]);
            const amp = toNum(f[43]);
            const fcapYi = toNum(f[44]);
            const tcapYi = toNum(f[45]);
            const rawPb = toNum(f[46]);
            const pb = rawPb !== null && rawPb !== 0 && !isCnFundSym(key) ? rawPb : null;
            const vr = toNum(f[49]);
            const prev = toNum(f[4]);
            const openPx = toNum(f[5]);
            const highPx = toNum(f[33]);
            const lowPx = toNum(f[34]);
            const volNorm = normalizeProviderVolume(key, f[6], 'tencent-quote');
            const amtNorm = normalizeProviderAmount(key, f[37], 'tencent-quote');
            if (prev !== null && prev > 0) ext.prev_close = prev;
            if (openPx !== null && openPx > 0) ext.open = openPx;
            if (highPx !== null && highPx > 0) ext.high = highPx;
            if (lowPx !== null && lowPx > 0) ext.low = lowPx;
            if (volNorm > 0) ext.volume = volNorm;
            if (amtNorm !== null && amtNorm > 0) ext.amount = amtNorm;
            if (turn !== null) ext.turnover_pct = turn;
            if (pe !== null) ext.pe_dyn = pe;
            if (pb !== null) ext.pb = pb;
            if (pe !== null && Math.abs(pe) > 0.05 && pb !== null && pb > 0) {
              ext.roe = roundN((pb / pe) * 100, 1);
            }
            if (amp !== null) ext.amplitude_pct = amp;
            if (fcapYi !== null && fcapYi > 0) ext.float_cap = Math.round(fcapYi * 1e8);
            if (tcapYi !== null && tcapYi > 0) ext.total_cap = Math.round(tcapYi * 1e8);
            if (vr !== null && vr > 0) ext.vol_ratio = vr;
            quoteExtMap.set(key, ext);
          }
          for (const sym of missingCnSyms) {
            const q = out[sym];
            if (!q) continue;
            const ext = quoteExtMap.get(sym) || {};
            if (ext.main_inflow == null && pkRatioMap.has(sym) && Number.isFinite(q.amount) && q.amount > 0) {
              ext.main_inflow = Math.round(pkRatioMap.get(sym) * q.amount * 0.38);
            }
            if (_cnIndustryCache.has(sym)) ext.industry = _cnIndustryCache.get(sym);
            cacheSet(`qext:${sym}`, ext);
            Object.assign(q, ext);
          }
        }
      } catch { /* best-effort */ }
    })(),
    // B. 24h cached batch industry labels via `datacenter-web.eastmoney.com`
    (async () => {
      await fetchCnIndustryLabelsBatch(missingCnSyms);
      for (const sym of missingCnSyms) {
        const ind = _cnIndustryCache.get(sym);
        if (ind && out[sym]) {
          out[sym].industry = ind;
          const prevExt = cacheGet(`qext:${sym}`, 4500) || {};
          cacheSet(`qext:${sym}`, { ...prevExt, industry: ind });
        }
      }
    })(),
    // C. Optional Eastmoney `ulist.np` overlay when `push2` is reachable (circuit-broken on failure)
    (async () => {
      if (Date.now() < _ulistCooldownUntil || !missingCnSecids.length) return;
      try {
        const fields = 'f7,f8,f9,f10,f12,f13,f20,f21,f22,f25,f62,f100,f109';
        for (let i = 0; i < missingCnSecids.length; i += 60) {
          const chunk = missingCnSecids.slice(i, i + 60).join(',');
          const u = `https://push2.eastmoney.com/api/qt/ulist.np/get?ut=fa5fd1943c7b386f172d6893dbfba10b&fltt=2&invt=2&secids=${encodeURIComponent(chunk)}&fields=${fields}`;
          const d = (await fetchEmJsonWithMirror(u, { timeoutMs: 1100, retries: 0 }))?.data;
          for (const r of d?.diff || []) {
            const sym = secToSym.get(`${r.f13}.${r.f12}`);
            if (!sym || !out[sym]) continue;
            const ext = cacheGet(`qext:${sym}`, 4500) || {};
            const amp = toNum(r.f7);
            const turn = toNum(r.f8);
            const pe = toNum(r.f9);
            const vr = toNum(r.f10);
            const tcap = toNum(r.f20);
            const fcap = toNum(r.f21);
            const spd = toNum(r.f22);
            const ytd = toNum(r.f25);
            const mnet = toNum(r.f62);
            const c5 = toNum(r.f109);
            if (amp !== null) ext.amplitude_pct = amp;
            if (turn !== null) ext.turnover_pct = turn;
            if (pe !== null) ext.pe_dyn = pe;
            if (vr !== null) ext.vol_ratio = vr;
            if (tcap !== null && tcap > 0) ext.total_cap = tcap;
            if (fcap !== null && fcap > 0) ext.float_cap = fcap;
            if (spd !== null) ext.speed_pct = spd;
            if (ytd !== null) ext.chg_ytd = ytd;
            if (mnet !== null) ext.main_inflow = mnet;
            if (c5 !== null) ext.chg_5d = c5;
            if (r.f100 && r.f100 !== '-') {
              ext.industry = String(r.f100);
              _cnIndustryCache.set(sym, ext.industry);
            }
            cacheSet(`qext:${sym}`, ext);
            Object.assign(out[sym], ext);
          }
        }
      } catch {
        _ulistCooldownUntil = Date.now() + 300000;
      }
    })(),
  ]);
}


async function fetchF5Snapshot(sym, baseQuote = null, stateDir = getDefaultStateDir()) {
  if (
    liveStream.active &&
    liveStream.symbol === sym &&
    liveStream.f5?._full_f5 === true &&
    Date.now() - liveStream.lastEventAt < 5000 &&
    (!isCnEquityLotHands(sym) ||
      liveStream.f5.asks?.length > 0 ||
      liveStream.f5.bids?.length > 0)
  ) {
    return liveStream.f5;
  }
  const ckey = `f5:${sym}`;
  const cached = cacheGet(ckey, 1400);
  if (cached?._full_f5 === true) return cached;

  return dedupeInflight(`inflight:f5:${sym}`, async () => {
    const cached2 = cacheGet(ckey, 1400);
    if (cached2?._full_f5 === true) return cached2;
    return _fetchF5SnapshotInner(sym, baseQuote, stateDir, ckey);
  });
}

async function _fetchF5SnapshotInner(sym, baseQuote, stateDir, ckey) {
  const effStateDir = stateDir || getDefaultStateDir();
  const isCnSym = /^(sh|sz|bj)\d{6}$/i.test(sym);
  const expectedTd = resolveSettledTradeDate(effStateDir, sym);
  if (isCnSym && cnSessionInfo().isPostClose) {
    const localOb = getIntradayOrderbook(effStateDir, sym, expectedTd);
    if (
      localOb &&
      localOb.trade_date === expectedTd &&
      (localOb.asks?.length > 0 || localOb.bids?.length > 0) &&
      (!localOb.ticks?.length ||
        localOb.ticks.some((t) => String(t?.time || '') <= '15:00:59'))
    ) {
      const hydrated = {
        ...localOb,
        ticks: sanitizeCnTapeTicks(sym, localOb.ticks || [], { compactSidebar: true }),
        _full_f5: true,
        from_local_db: true,
      };
      return cacheSet(ckey, hydrated);
    }
  }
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
    concepts: [],
    pe_static: null,
    ps_ttm: null,
    div_yield: null,
    eps_ttm: null,
    eps: null,
    bps: null,
    total_shares: null,
    float_shares: null,
    lot_size: null,
    holder_count: null,
    hk_peer_code: '',
    limit_rule: '',
    cur_lots: null,
    entity_pct: null,
    after_vol: null,
    after_amt: null,
    chg_3d: null,
    chg_5d: null,
    chg_10d: null,
    chg_20d: null,
    chg_60d: null,
    chg_120d: null,
    chg_1y: null,
    chg_ytd: null,
    high_52w: null,
    low_52w: null,
    hist_high: null,
    hist_low: null,
    main_in: null,
    main_out: null,
    main_inflow: null,
    main_net_pct: null,
    super_in: null,
    super_out: null,
    super_inflow: null,
    large_in: null,
    large_out: null,
    large_inflow: null,
    med_in: null,
    med_out: null,
    med_inflow: null,
    small_in: null,
    small_out: null,
    small_inflow: null,
    net_5d: null,
    net_20d: null,
    ticks: [],
  };

  const secid = await resolveEmSecid(sym);
  const tCode =
    /^(sh|sz|bj)\d{6}$/.test(sym)
      ? sym
      : /^hk\d{5}$/.test(sym) || /^hk[A-Z]+$/.test(sym)
        ? `r_${sym}`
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
          out.outer_vol =
            f[7] !== undefined && f[7] !== ''
              ? normalizeProviderVolume(sym, f[7], 'tencent-quote')
              : null;
          out.inner_vol =
            f[8] !== undefined && f[8] !== ''
              ? normalizeProviderVolume(sym, f[8], 'tencent-quote')
              : null;
          if (f.length > 46) {
            out.turnover_pct = toNum(f[38]) ?? out.turnover_pct;
            out.pe_ttm = toNum(f[39]) ?? out.pe_ttm;
            out.amplitude_pct = toNum(f[43]) ?? out.amplitude_pct;
            if (f[44]) out.float_cap = roundN(toNum(f[44], 0) * 1e8, 0);
            if (f[45]) out.total_cap = roundN(toNum(f[45], 0) * 1e8, 0);
            out.pb = toNum(f[46]) ?? out.pb;
          }
          if (f.length > 53) {
            if (!isCnFundSym(sym)) {
              out.avg_price = posNum(f[51]) ?? out.avg_price;
            } else if (!out.avg_price && baseQuote?.avg_price) {
              out.avg_price = baseQuote.avg_price;
            }
            out.pe_dyn = toNum(f[52]) ?? out.pe_dyn;
            out.pe_static = toNum(f[53]) ?? out.pe_static;
          }
          const tcTd = normalizeTradeDateYmd((f[30] || '').split(' ')[0] || f[30]);
          if (tcTd) out.trade_date = tcTd;
          if (f.length > 73) {
            if (posNum(f[58])) out.after_amt = roundN(posNum(f[58]) * 1e4, 0);
            out.after_vol = posNum(f[59]) ?? out.after_vol;
            out.chg_ytd = toNum(f[62]) ?? out.chg_ytd;
            out.chg_5d = toNum(f[63]) ?? out.chg_5d;
            out.div_yield = posNum(f[64]) ?? out.div_yield;
            out.high_52w = posNum(f[67]) ?? out.high_52w;
            out.low_52w = posNum(f[68]) ?? out.low_52w;
            out.chg_10d = toNum(f[69]) ?? out.chg_10d;
            out.chg_20d = toNum(f[70]) ?? out.chg_20d;
            out.chg_60d = toNum(f[71]) ?? out.chg_60d;
            out.float_shares = posNum(f[72]) ?? out.float_shares;
            out.total_shares = posNum(f[73]) ?? out.total_shares;
          }
          const tLast = posNum(f[3]);
          const tPrev = posNum(f[4]);
          const tOpen = posNum(f[5]);
          if (tLast && tPrev && tOpen) {
            out.entity_pct = roundN(((tLast - tOpen) / tPrev) * 100, 2);
          }
          if (out.eps_ttm === null && tLast && out.pe_ttm && Math.abs(out.pe_ttm) > 0.01) {
            out.eps_ttm = roundN(tLast / out.pe_ttm, 3);
            if (out.eps === null) out.eps = out.eps_ttm;
          }
          if (/^(sh|sz|bj)\d{6}$/.test(sym)) {
            out.limit_up = posNum(f[47]);
            out.limit_down = posNum(f[48]);
            out.vol_ratio = posNum(f[49]);
          }
        }
      } catch { /* optional */ }
    })(),
    (async () => {
      if (!secid) return;
      try {
        // Use `/api/qt/ulist.np/get` (~11ms, immune to `/api/qt/stock/get` WAF drops)
        const fields =
          'f2,f3,f4,f5,f6,f7,f8,f9,f10,f12,f14,f15,f16,f17,f18,f20,f21,f23,f24,f25,f30,f33,f34,f35,f37,f38,f39,f40,f41,f45,f46,f48,f49,f57,f62,f64,f65,f66,f69,f70,f71,f72,f75,f76,f77,f78,f81,f82,f83,f84,f87,f100,f102,f103,f109,f110,f112,f113,f114,f115,f129,f130,f160,f164,f173,f184,f265,f267';
        const d = (
          await fetchEmJsonWithMirror(
            `https://push2.eastmoney.com/api/qt/ulist.np/get?ut=fa5fd1943c7b386f172d6893dbfba10b&fltt=2&invt=2&secids=${secid}&fields=${fields}`,
            { timeoutMs: 1800 }
          )
        )?.data?.diff?.[0];
        if (d) {
          const v = (x) => (x === '-' || x === undefined || x === null ? null : toNum(x));
          const vp = (x) => {
            const n = v(x);
            return n !== null && n > 0 ? n : null;
          };
          out.vol_ratio = vp(d.f10) ?? out.vol_ratio;
          out.outer_vol = vp(d.f34) ?? out.outer_vol;
          out.inner_vol = vp(d.f35) ?? out.inner_vol;
          out.cur_lots = vp(d.f30) ?? out.cur_lots;
          out.total_shares = vp(d.f38) ?? out.total_shares;
          out.float_shares = vp(d.f39) ?? out.float_shares;
          out.total_cap = vp(d.f20) ?? out.total_cap;
          out.float_cap = vp(d.f21) ?? out.float_cap;
          out.pe_dyn = v(d.f9) ?? out.pe_dyn;
          out.pe_static = v(d.f114) ?? out.pe_static;
          out.pe_ttm = v(d.f115) ?? v(d.f9) ?? out.pe_ttm;
          out.pb = v(d.f23) ?? out.pb;
          out.ps_ttm = v(d.f130) !== null ? roundN(v(d.f130), 2) : out.ps_ttm;
          out.eps = v(d.f112) !== null ? roundN(v(d.f112), 3) : out.eps;
          out.eps_ttm = v(d.f112) !== null ? roundN(v(d.f112), 3) : out.eps_ttm;
          out.bps = v(d.f113) !== null ? roundN(v(d.f113), 2) : out.bps;
          out.roe = v(d.f37) !== null ? roundN(v(d.f37), 2) : (v(d.f173) ?? out.roe);
          out.turnover_pct = v(d.f8) ?? out.turnover_pct;
          out.amplitude_pct = v(d.f7) ?? out.amplitude_pct;
          out.chg_5d = v(d.f109) ?? out.chg_5d;
          out.chg_10d = v(d.f160) ?? out.chg_10d;
          out.chg_20d = v(d.f110) ?? out.chg_20d;
          out.chg_60d = v(d.f24) ?? out.chg_60d;
          out.chg_ytd = v(d.f25) ?? out.chg_ytd;
          const openPx = vp(d.f17);
          const lastPx = vp(d.f2);
          const prevPx = vp(d.f18);
          if (openPx && lastPx && prevPx) {
            out.entity_pct = roundN(((lastPx - openPx) / prevPx) * 100, 2);
          }
          if (!out.avg_price && vp(d.f6) && vp(d.f5)) {
            const mult = isCnEquityLotHands(sym) ? cnLotMultiplier(sym) : 1;
            const av = d.f6 / (d.f5 * mult);
            if (lastPx && av > lastPx * 0.5 && av < lastPx * 1.5) {
              out.avg_price = roundN(av, isCnFundSym(sym) ? 3 : 2);
            }
          }
          out.revenue = v(d.f40) ?? out.revenue;
          out.rev_yoy = v(d.f41) !== null ? roundN(v(d.f41), 2) : out.rev_yoy;
          out.profit_yoy = v(d.f46) !== null ? roundN(v(d.f46), 2) : out.profit_yoy;
          out.gross_margin = v(d.f49) !== null ? roundN(v(d.f49), 2) : out.gross_margin;
          out.net_margin = v(d.f129) !== null ? roundN(v(d.f129), 2) : out.net_margin;
          out.debt_ratio = v(d.f57) !== null ? roundN(v(d.f57), 2) : out.debt_ratio;
          if (out.weibi === null && v(d.f33) !== null) out.weibi = roundN(v(d.f33), 2);
          if (d.f100 && d.f100 !== '-') out.industry = String(d.f100);
          if (d.f265 && d.f265 !== '-') out.industry_code = String(d.f265);
          if (d.f102 && d.f102 !== '-') out.region = String(d.f102);
          if (d.f103 && d.f103 !== '-') {
            out.concepts = String(d.f103)
              .split(',')
              .map((s) => s.trim())
              .filter(Boolean)
              .slice(0, 12);
          }
          out.super_in = v(d.f64) ?? out.super_in;
          out.super_out = v(d.f65) ?? out.super_out;
          out.super_inflow = v(d.f66) ?? out.super_inflow;
          out.large_in = v(d.f70) ?? out.large_in;
          out.large_out = v(d.f71) ?? out.large_out;
          out.large_inflow = v(d.f72) ?? out.large_inflow;
          if (out.super_in !== null && out.large_in !== null) {
            out.main_in = roundN(out.super_in + out.large_in, 0);
          }
          if (out.super_out !== null && out.large_out !== null) {
            out.main_out = roundN(out.super_out + out.large_out, 0);
          }
          out.main_inflow = v(d.f62) ?? out.main_inflow;
          out.main_net_pct = v(d.f184) ?? out.main_net_pct;
          out.med_in = v(d.f76) ?? out.med_in;
          out.med_out = v(d.f77) ?? out.med_out;
          out.med_inflow = v(d.f78) ?? out.med_inflow;
          out.small_in = v(d.f82) ?? out.small_in;
          out.small_out = v(d.f83) ?? out.small_out;
          out.small_inflow = v(d.f84) ?? out.small_inflow;
          out.net_5d = v(d.f164) ?? out.net_5d;
        }
      } catch { /* optional */ }
    })(),
    // Parallel WAF-proof Sina real-time 4-tier capital flow + 5D/20D net flow (~70ms; zero serial wait!)
    (async () => {
      if (
        !/^(sh|sz|bj)\d{6}$/.test(sym) ||
        /^(sh000|sz399|bj899|sh51|sh56|sh58|sz15|sz16)/.test(sym)
      ) {
        return;
      }
      await Promise.all([
        (async () => {
          try {
            const rt = JSON.parse(
              await fetchText(
                `https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/MoneyFlow.ssi_ssfx_flzjtj?daima=${sym}`,
                { headers: SINA_HEADERS, timeoutMs: 1800, retries: 0 }
              )
            );
            const r0In = toNum(rt?.r0_in);
            const r0Out = toNum(rt?.r0_out);
            const r1In = toNum(rt?.r1_in);
            const r1Out = toNum(rt?.r1_out);
            const r2In = toNum(rt?.r2_in);
            const r2Out = toNum(rt?.r2_out);
            const r3In = toNum(rt?.r3_in);
            const r3Out = toNum(rt?.r3_out);
            if (r0In !== null && r0Out !== null && r1In !== null && r1Out !== null) {
              out.super_in ??= roundN(r0In, 0);
              out.super_out ??= roundN(r0Out, 0);
              out.super_inflow ??= roundN(r0In - r0Out, 0);
              out.large_in ??= roundN(r1In, 0);
              out.large_out ??= roundN(r1Out, 0);
              out.large_inflow ??= roundN(r1In - r1Out, 0);
              out.main_in ??= roundN(r0In + r1In, 0);
              out.main_out ??= roundN(r0Out + r1Out, 0);
              out.main_inflow ??= roundN(r0In + r1In - (r0Out + r1Out), 0);
              if (r2In !== null && r2Out !== null) {
                out.med_in ??= roundN(r2In, 0);
                out.med_out ??= roundN(r2Out, 0);
                out.med_inflow ??= roundN(r2In - r2Out, 0);
              }
              if (r3In !== null && r3Out !== null) {
                out.small_in ??= roundN(r3In, 0);
                out.small_out ??= roundN(r3Out, 0);
                out.small_inflow ??= roundN(r3In - r3Out, 0);
              }
              const totTurn = (r0In || 0) + (r1In || 0) + (r2In || 0) + (r3In || 0);
              if (out.main_net_pct === null && totTurn > 0 && out.main_inflow !== null) {
                out.main_net_pct = roundN((out.main_inflow / totTurn) * 100, 2);
              }
            }
          } catch { /* optional */ }
        })(),
        (async () => {
          try {
            const mf20 = JSON.parse(
              await fetchText(
                `https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/MoneyFlow.ssl_qsfx_lscjfb?page=1&num=20&sort=opendate&asc=0&daima=${sym}`,
                { headers: SINA_HEADERS, timeoutMs: 1800, retries: 0 }
              )
            );
            if (Array.isArray(mf20) && mf20.length) {
              let sum5 = 0;
              let sum20 = 0;
              for (let i = 0; i < mf20.length && i < 20; i++) {
                const net = toNum(mf20[i]?.r0_net, 0) + toNum(mf20[i]?.r1_net, 0);
                sum20 += net;
                if (i < 5) sum5 += net;
              }
              out.net_5d ??= roundN(sum5, 0);
              out.net_20d ??= roundN(sum20, 0);
            }
          } catch { /* optional */ }
        })(),
      ]);
    })(),
    (async () => {
      if (!secid) return;
      try {
        const d = (
          await fetchEmJsonWithMirror(
            `https://push2.eastmoney.com/api/qt/stock/details/get?secid=${secid}&fields1=f1,f2,f3,f4&fields2=f51,f52,f53,f54,f55&pos=-145`,
            { timeoutMs: 1500 }
          )
        )?.data;
        if (Array.isArray(d?.details)) {
          const usTzP = isUsSessionSym(sym);
          const mapped = d.details
            .slice(-220)
            .reverse()
            .map((s) => {
              const p = String(s).split(',');
              const bs = Number(p[4]);
              const rawTm = p[0] || '';
              return {
                time: usTzP && rawTm ? (convertShanghaiHmsToNewYork(rawTm)?.hms || rawTm) : rawTm,
                price: toNum(p[1]),
                vol: toNum(p[2], 0),
                dir: bs === 2 ? 'B' : bs === 1 ? 'S' : 'N',
              };
            });
          out.ticks = sanitizeCnTapeTicks(sym, mapped, { compactSidebar: true }).slice(0, 60);
        }
      } catch { /* optional */ }
      if (!out.ticks.length && tCode && /^(sh|sz|bj)\d{6}$/.test(sym)) {
        try {
          const mx = JSON.parse(
            await fetchText(
              `https://web.ifzq.gtimg.cn/appstock/app/dealinfo/getMingxiV2?code=${encodeURIComponent(tCode)}&limit=80&direction=1`,
              { timeoutMs: 3200, retries: 1 }
            )
          );
          const arr = mx?.data?.data;
          if (Array.isArray(arr) && arr.length) {
            const mapped = arr.map((row) => {
              const p = String(row).split('/');
              return {
                time: p[1] || '',
                price: toNum(p[2]),
                vol: toNum(p[4], 0),
                dir: p[6] === 'B' || p[6] === 'S' ? p[6] : 'N',
              };
            });
            out.ticks = sanitizeCnTapeTicks(sym, mapped, { compactSidebar: true }).slice(0, 60);
          }
        } catch { /* optional */ }
      }
    })(),
  ]);

  if (/^(sh|sz|bj)\d{6}$/.test(sym) && !/^(sh000|sz399|bj899)/.test(sym)) {
    const nm = getCanonicalName(sym, stateDir) || baseQuote?.name || '';
    out.limit_rule = /^bj/.test(sym)
      ? '±30%'
      : /^(sh68[89]|sz30[01])/.test(sym)
        ? '±20%'
        : /ST/i.test(nm)
          ? '±5%'
          : '±10%';
    if (!out.lot_size) out.lot_size = 100;
  } else if (sym.startsWith('hk') || sym.startsWith('yh_')) {
    out.limit_rule = '无涨跌幅限制';
  }

  // Sub-millisecond SQLite `1D` qfq bar enrichment for 3D / 120D (6M) / All-Time High-Low
  // (and fallback stage returns for HK/US where Eastmoney `f119..f510` may be absent).
  try {
    const kl1d = stateDir ? queryOhlcvBars(stateDir, sym, '1D', 'qfq', { limit: 1500 }) : null;
    const dbars = kl1d?.bars;
    if (Array.isArray(dbars) && dbars.length >= 4) {
      const n = dbars.length;
      const curClose = toNum(baseQuote?.last) ?? toNum(dbars[n - 1]?.close);
      const retAt = (back) => {
        if (!curClose || n - 1 - back < 0) return null;
        const ref = toNum(dbars[n - 1 - back]?.close);
        return ref && ref > 0 ? roundN(((curClose - ref) / ref) * 100, 2) : null;
      };
      if (out.chg_3d === null) out.chg_3d = retAt(3);
      if (out.chg_5d === null) out.chg_5d = retAt(5);
      if (out.chg_10d === null) out.chg_10d = retAt(10);
      if (out.chg_20d === null) out.chg_20d = retAt(20);
      if (out.chg_60d === null) out.chg_60d = retAt(60);
      if (out.chg_120d === null) out.chg_120d = retAt(120);
      if (out.chg_1y === null) out.chg_1y = retAt(Math.min(n - 1, 250));
      let hAll = -Infinity;
      let lAll = Infinity;
      let h52 = -Infinity;
      let l52 = Infinity;
      const start52 = Math.max(0, n - 252);
      for (let i = 0; i < n; i++) {
        const hi = toNum(dbars[i]?.high);
        const lo = toNum(dbars[i]?.low);
        if (hi !== null && hi > 0) {
          if (hi > hAll) hAll = hi;
          if (i >= start52 && hi > h52) h52 = hi;
        }
        if (lo !== null && lo > 0) {
          if (lo < lAll) lAll = lo;
          if (i >= start52 && lo < l52) l52 = lo;
        }
      }
      if (Number.isFinite(hAll)) out.hist_high = roundN(hAll, 3);
      if (Number.isFinite(lAll)) out.hist_low = roundN(lAll, 3);
      if (out.high_52w === null && Number.isFinite(h52)) out.high_52w = roundN(h52, 3);
      if (out.low_52w === null && Number.isFinite(l52)) out.low_52w = roundN(l52, 3);
    }
  } catch { /* optional local bar enrichment */ }

  if (!out.industry_code && out.industry) {
    out.industry_code = industryBoardCodeMap.get(out.industry) || '';
  }
  const outTd = normalizeTradeDateYmd(out.trade_date || baseQuote?.trade_date) || expectedTd;
  out.trade_date = outTd;
  const prevF5 =
    lastGoodGet(ckey) || getIntradayOrderbook(effStateDir, sym, outTd) || null;
  const prevTd = normalizeTradeDateYmd(prevF5?.trade_date) || '';
  const sameTradeDayP = Boolean(prevTd && prevTd === outTd);
  if (prevF5) {
    // Tier-1 single-day views (`五档` asks/bids, `逐笔` ticks & today's capital flow)
    // carry over ONLY within the same trade day, whereas Tier-2/Tier-3 reference fields
    // (`total_shares`, `float_shares`, `pe_dyn`, `chg_3d..hist_low`, `industry`) are
    // safe fallbacks across transient upstream blips.
    if (sameTradeDayP) {
      if (!asks.length && prevF5.asks?.length) out.asks = prevF5.asks;
      if (!bids.length && prevF5.bids?.length) out.bids = prevF5.bids;
      if (!out.ticks.length && prevF5.ticks?.length) out.ticks = prevF5.ticks;
      for (const k of [
        'outer_vol', 'inner_vol', 'vol_ratio', 'turnover_pct', 'amplitude_pct',
        'limit_up', 'limit_down', 'entity_pct', 'main_in', 'main_out', 'main_inflow',
        'main_net_pct', 'super_in', 'super_out', 'super_inflow', 'large_in', 'large_out',
        'large_inflow', 'med_in', 'med_out', 'med_inflow', 'small_in', 'small_out',
        'small_inflow',
      ]) {
        if (out[k] === null && prevF5[k] != null) out[k] = prevF5[k];
      }
    }
    if (!out.industry && prevF5.industry) {
      out.industry = prevF5.industry;
      out.industry_code = prevF5.industry_code || industryBoardCodeMap.get(out.industry) || '';
    }
    if (!out.region && prevF5.region) out.region = prevF5.region;
    if (!out.concepts?.length && prevF5.concepts?.length) out.concepts = prevF5.concepts;
    if (!out.limit_rule && prevF5.limit_rule) out.limit_rule = prevF5.limit_rule;
    if (!out.hk_peer_code && prevF5.hk_peer_code) out.hk_peer_code = prevF5.hk_peer_code;
    for (const k of [
      'pe_ttm', 'pe_dyn', 'pe_static', 'pb', 'ps_ttm', 'div_yield', 'eps_ttm', 'eps', 'bps',
      'roe', 'total_cap', 'float_cap', 'total_shares', 'float_shares', 'net_5d', 'net_20d',
      'chg_3d', 'chg_5d', 'chg_10d', 'chg_20d', 'chg_60d', 'chg_120d', 'chg_1y', 'chg_ytd',
      'high_52w', 'low_52w', 'hist_high', 'hist_low',
    ]) {
      if (out[k] === null && prevF5[k] != null) out[k] = prevF5[k];
    }
  }
  if (!out.asks.length && baseQuote?.ask) out.asks.push({ level: 1, price: baseQuote.ask, vol: 0 });
  if (!out.bids.length && baseQuote?.bid) out.bids.push({ level: 1, price: baseQuote.bid, vol: 0 });
  out._full_f5 = true;
  if (liveStream.active && liveStream.symbol === sym) {
    const curBook = liveStream.f5 || {};
    const curBookSameDay =
      !curBook.trade_date || normalizeTradeDateYmd(curBook.trade_date) === outTd;
    liveStream.f5 = {
      ...out,
      asks: curBookSameDay && curBook.asks?.length ? curBook.asks : out.asks,
      bids: curBookSameDay && curBook.bids?.length ? curBook.bids : out.bids,
      weibi: curBookSameDay ? (curBook.weibi ?? out.weibi) : out.weibi,
      weicha: curBookSameDay ? (curBook.weicha ?? out.weicha) : out.weicha,
      _full_f5: true,
    };
  }
  if (
    out.asks.length ||
    out.bids.length ||
    out.ticks.length ||
    out.total_shares !== null ||
    out.pe_ttm !== null ||
    out.chg_5d !== null ||
    out.main_inflow !== null
  ) {
    upsertIntradayOrderbook(effStateDir, sym, outTd, out);
  }
  return cacheSet(ckey, out);
}


// Ultra-fast single-symbol quote + 5-level order-book + internals snapshot (~35-60ms)
// for the sub-second hybrid streaming engine (immune to Eastmoney push2 socket drops).
async function fetchFastQuoteAndBook(sym) {
  if (/^(sh|sz|bj)\d{6}$/.test(sym)) {
    const isIdx = /^(sh000|sz399|bj899)/.test(sym);
    const [sinaTxt, tcTxt] = await Promise.all([
      fetchText(`https://hq.sinajs.cn/list=${sym}`, {
        headers: SINA_HEADERS,
        encoding: 'gb18030',
        timeoutMs: 2200,
        retries: 0,
      }).catch(() => ''),
      !isIdx
        ? fetchText(`https://qt.gtimg.cn/q=${sym}`, {
            encoding: 'gb18030',
            timeoutMs: 2200,
            retries: 0,
          }).catch(() => '')
        : Promise.resolve(''),
    ]);
    let quote = null;
    let f5Patch = null;
    const sm = sinaTxt.match(/="([^"]*)"/);
    if (sm && sm[1]) {
      const f = sm[1].split(',');
      quote = parseSinaRow(sym, f);
      const book = parseSinaOrderBook(sym, f);
      if (book) {
        f5Patch = {
          asks: book.asks,
          bids: book.bids,
          weibi: book.weibi,
          weicha: book.weicha,
          avg_price: quote.avg_price ?? null,
        };
      }
    }
    const tm = tcTxt.match(/="([^"]*)"/);
    if (tm && tm[1]) {
      const f = tm[1].split('~');
      if (f.length > 49) {
        if (f[1]) rememberCanonicalName(sym, f[1]);
        const tcTd = normalizeTradeDateYmd(f[30]);
        const tcTime = normalizeTimeHms(f[30]);
        const tcHands = normalizeProviderVolume(sym, f[6], 'tencent-quote');
        const tcAmt = normalizeProviderAmount(sym, f[37], 'tencent-quote');
        const tcCalcAvg = canonicalVwapFromVolAmt(sym, tcHands, tcAmt);
        const tcLast = posNum(f[3]);
        const tcPrev = posNum(f[4]);
        const sinaTd = normalizeTradeDateYmd(quote?.trade_date);
        const sinaHands = quote ? toNum(quote.volume, 0) : 0;
        const sinaTime = quote ? normalizeTimeHms(quote.time) : '';
        // Only adopt Tencent price if Sina failed OR Tencent has newer trade_date / timestamp / volume
        const tcNewer =
          !quote ||
          (tcTd && sinaTd && tcTd > sinaTd) ||
          ((!tcTd || !sinaTd || tcTd === sinaTd) &&
            tcLast &&
            tcTime &&
            (!sinaTime || tcTime > sinaTime || (tcTime === sinaTime && tcHands > sinaHands)));
        if (tcNewer && tcLast) {
          quote = {
            ...(quote || {}),
            symbol: sym,
            name: getCanonicalName(sym) || f[1] || quote?.name || sym,
            market: marketTagOf(sym),
            decimals: isCnFundSym(sym) ? 3 : quote?.decimals ?? null,
            last: tcLast,
            prev_close: tcPrev ?? quote?.prev_close ?? null,
            open: posNum(f[5]) ?? quote?.open ?? null,
            high: posNum(f[33]) ?? quote?.high ?? null,
            low: posNum(f[34]) ?? quote?.low ?? null,
            change: toNum(f[31], quote?.change ?? 0),
            change_pct: toNum(f[32], quote?.change_pct ?? 0),
            volume: tcHands,
            amount: tcAmt ?? quote?.amount ?? null,
            avg_price: tcCalcAvg ?? quote?.avg_price ?? null,
            trade_date: tcTd || quote?.trade_date || '',
            time: tcTime || quote?.time || '',
          };
        } else if (quote && isCnFundSym(sym) && getCanonicalName(sym)) {
          quote = { ...quote, name: getCanonicalName(sym), decimals: 3 };
        }
        // Keep 3-4 decimal `amount / shares` VWAP on ETFs/funds (`isCnFundSym`) so
        // Tencent's 2-decimal rounded `f[51]` never causes the yellow VWAP line to jump!
        const bestAvg = isCnFundSym(sym)
          ? (quote?.avg_price ?? f5Patch?.avg_price ?? tcCalcAvg ?? posNum(f[51]) ?? null)
          : (quote?.avg_price ?? posNum(f[51]) ?? f5Patch?.avg_price ?? tcCalcAvg ?? null);
        const tcF5 = {
          trade_date: tcTd || quote?.trade_date || '',
          outer_vol:
            f[7] !== undefined && f[7] !== ''
              ? normalizeProviderVolume(sym, f[7], 'tencent-quote')
              : null,
          inner_vol:
            f[8] !== undefined && f[8] !== ''
              ? normalizeProviderVolume(sym, f[8], 'tencent-quote')
              : null,
          turnover_pct: toNum(f[38]),
          amplitude_pct: toNum(f[43]),
          vol_ratio: toNum(f[49]),
          avg_price: bestAvg,
          limit_up: posNum(f[47]),
          limit_down: posNum(f[48]),
          pe_ttm: toNum(f[39]),
          pe_dyn: f.length > 52 ? toNum(f[52]) : null,
          pe_static: f.length > 53 ? toNum(f[53]) : null,
          pb: toNum(f[46]),
          float_cap: toNum(f[44]) ? roundN(toNum(f[44]) * 1e8, 0) : null,
          total_cap: toNum(f[45]) ? roundN(toNum(f[45]) * 1e8, 0) : null,
          after_amt: f.length > 58 && posNum(f[58]) ? roundN(posNum(f[58]) * 1e4, 0) : null,
          after_vol: f.length > 59 ? posNum(f[59]) : null,
          chg_ytd: f.length > 62 ? toNum(f[62]) : null,
          chg_5d: f.length > 63 ? toNum(f[63]) : null,
          div_yield: f.length > 64 ? posNum(f[64]) : null,
          high_52w: f.length > 67 ? posNum(f[67]) : null,
          low_52w: f.length > 68 ? posNum(f[68]) : null,
          chg_10d: f.length > 69 ? toNum(f[69]) : null,
          chg_20d: f.length > 70 ? toNum(f[70]) : null,
          chg_60d: f.length > 71 ? toNum(f[71]) : null,
          float_shares: f.length > 72 ? posNum(f[72]) : null,
          total_shares: f.length > 73 ? posNum(f[73]) : null,
          entity_pct:
            tcLast && tcPrev && posNum(f[5])
              ? roundN(((tcLast - posNum(f[5])) / tcPrev) * 100, 2)
              : null,
          limit_rule: !isIdx
            ? /^bj/.test(sym)
              ? '±30%'
              : /^(sh68[89]|sz30[01])/.test(sym)
                ? '±20%'
                : /ST/i.test(getCanonicalName(sym) || f[1] || '')
                  ? '±5%'
                  : '±10%'
            : '',
        };
        f5Patch = { ...(f5Patch || {}), ...tcF5 };
      }
    }
    return quote ? { quote, f5Patch } : null;
  }
  if (sym.startsWith('hk')) {
    const map = await fetchTencentHkBatch([sym]).catch(() => ({}));
    return map[sym] ? { quote: map[sym], f5Patch: null } : null;
  }
  if (sym.startsWith('yh_')) {
    if (sym === 'yh_USDCNH=X') {
      const fx = await fetchSinaFxQuote(sym).catch(() => null);
      return fx ? { quote: fx, f5Patch: null } : null;
    }
    const map = await fetchTencentUsBatch([sym]).catch(() => ({}));
    if (map[sym]) return { quote: map[sym], f5Patch: null };
    const emGlobal = await fetchEastmoneyGlobalQuotesBatch([sym]).catch(() => ({}));
    return emGlobal[sym] ? { quote: emGlobal[sym], f5Patch: null } : null;
  }
  const map = await fetchSinaBatch([sym]).catch(() => ({}));
  if (map[sym]) return { quote: map[sym], f5Patch: null };
  if (sym.startsWith('hf_')) {
    const emFut = await fetchEastmoneyGlobalQuotesBatch([sym]).catch(() => ({}));
    return emFut[sym] ? { quote: emFut[sym], f5Patch: null } : null;
  }
  return null;
}

// Full-day tick-by-tick Time & Sales (`F1 成交明细') + Price-by-Volume (`F2 分价表') engine
// backed by Eastmoney `details/get?pos=0`, Tencent paginated `detail` fallback, and SQLite `ticks_cache`.
async function fetchFullDayTicks(stateDir, rawSymbol, { force = false } = {}) {
  const sym = await resolveSymbol(rawSymbol);
  const effStateDir = stateDir || getDefaultStateDir();
  const ckey = `f1_full:${sym}`;
  const dsKey = `f1:${sym}`;
  const isCnSym = /^(sh|sz|bj)\d{6}$/.test(sym);
  const expectedCnTd = isCnSym ? resolveSettledTradeDate(effStateDir, sym) : '';
  const ticksCoverCnClose = (arr) => {
    if (!Array.isArray(arr) || !arr.length) return false;
    const t0 = String(arr[0]?.time || '');
    const t1 = String(arr[arr.length - 1]?.time || '');
    return t0 >= '14:58:00' || t1 >= '14:58:00';
  };
  if (!force) {
    const hit = cacheGet(ckey, 2600);
    if (hit) return hit;
    const dsHit = getCachedDataset(effStateDir, dsKey);
    const dsSanitized = isCnSym && dsHit?.payload?.ticks?.length
      ? sanitizeCnTapeTicks(sym, dsHit.payload.ticks, { compactSidebar: false })
      : dsHit?.payload?.ticks;
    if (
      dsSanitized?.length >= 10 &&
      (!isCnSym || !dsHit.trade_date || dsHit.trade_date === expectedCnTd) &&
      (Date.now() - dsHit.updated_at < 3500 ||
        (isCnSym &&
          isLatestCnSessionSettled(dsHit.trade_date, dsHit.updated_at) &&
          ticksCoverCnClose(dsSanitized)))
    ) {
      return cacheSet(ckey, { ...dsHit.payload, ticks: dsSanitized });
    }
  }

  const rawCachedTicksRow = !force ? getCachedTicks(effStateDir, sym) : null;
  const cachedTicksRow =
    rawCachedTicksRow &&
    (!isCnSym || !rawCachedTicksRow.trade_date || rawCachedTicksRow.trade_date === expectedCnTd)
      ? {
          ...rawCachedTicksRow,
          ticks: isCnSym
            ? sanitizeCnTapeTicks(sym, rawCachedTicksRow.ticks || [], { compactSidebar: false })
            : rawCachedTicksRow.ticks,
        }
      : null;
  const settledTicksHit =
    !force &&
    isCnSym &&
    cachedTicksRow?.ticks?.length >= 20 &&
    isLatestCnSessionSettled(cachedTicksRow.trade_date, cachedTicksRow.updated_at) &&
    ticksCoverCnClose(cachedTicksRow.ticks);

  const [qmap, secid] = await Promise.all([
    fetchQuotesMap([sym]).catch(() => ({})),
    settledTicksHit ? Promise.resolve(null) : resolveEmSecid(sym),
  ]);
  const q = qmap[sym] || { symbol: sym, name: getCanonicalName(sym, effStateDir) || sym, market: marketTagOf(sym) };
  const prevClose = toNum(q.prev_close) ?? toNum(cachedTicksRow?.prev_close) ?? toNum(q.last);
  const isLots = isCnEquityLotHands(sym);
  const lotMult = cnLotMultiplier(sym);
  const dec = q.decimals ?? (isCnFundSym(sym) ? 3 : 2);
  let ticks = settledTicksHit ? cachedTicksRow.ticks : [];
  let tradeDate = settledTicksHit && cachedTicksRow.trade_date
    ? cachedTicksRow.trade_date
    : isCnSym && expectedCnTd
      ? expectedCnTd
      : new Intl.DateTimeFormat('en-CA', {
          timeZone: 'Asia/Shanghai',
          year: 'numeric',
          month: '2-digit',
          day: '2-digit',
        }).format(new Date());

  // 1. Primary: Eastmoney `details/get?pos=0` returns entire session from 09:15 auction to 15:00 close (~150ms)
  if (!ticks.length && secid) {
    try {
      const u = `https://push2.eastmoney.com/api/qt/stock/details/get?secid=${encodeURIComponent(secid)}&fields1=f1,f2,f3,f4&fields2=f51,f52,f53,f54,f55&pos=0`;
      const json = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 3600, retries: 0 }));
      const d = json?.data;
      if (Array.isArray(d?.details) && d.details.length) {
        const usTzP = isUsSessionSym(sym);
        ticks = d.details
          .map((row) => {
            const p = String(row).split(',');
            const px = toNum(p[1]);
            if (px === null || px <= 0) return null;
            const vol = toNum(p[2], 0);
            const cnt = toNum(p[3], 0);
            const bs = Number(p[4]);
            const dir = bs === 2 ? 'B' : bs === 1 ? 'S' : 'N';
            const amt = roundN(px * vol * (isLots ? lotMult : 1), 0);
            const rawTm = p[0] || '';
            return {
              time: usTzP && rawTm ? (convertShanghaiHmsToNewYork(rawTm)?.hms || rawTm) : rawTm,
              price: px,
              vol,
              amount: amt,
              count: cnt,
              dir,
            };
          })
          .filter(Boolean);
      }
    } catch { /* fall back to Tencent / SQLite */ }
  }

  // 2. Fallback: Tencent `stock.gtimg.cn/data/index.php?appn=detail` paginated full-day tape
  if (!ticks.length && /^(sh|sz|bj)\d{6}$/.test(sym)) {
    try {
      const acc = [];
      for (let page = 0; page < 15; page++) {
        const txt = await fetchText(
          `https://stock.gtimg.cn/data/index.php?appn=detail&action=data&c=${encodeURIComponent(sym)}&p=${page}`,
          { encoding: 'gb18030', timeoutMs: 2400, retries: 0 }
        );
        const m = txt.match(/\[(\d+),"([^"]+)"\]/);
        if (!m || !m[2]) break;
        const rows = m[2].split('|');
        if (!rows.length) break;
        for (const r of rows) {
          const p = r.split('/');
          const px = toNum(p[2]);
          if (px === null || px <= 0) continue;
          const rawVol = toNum(p[4], 0);
          const rawAmt = toNum(p[5], null);
          const vol =
            rawAmt !== null && rawAmt > 0 && isLots && px * rawVol > rawAmt * 20
              ? roundN(rawVol / lotMult, 2)
              : rawVol;
          const amt = rawAmt ?? roundN(px * vol * (isLots ? lotMult : 1), 0);
          const dir = p[6] === 'B' || p[6] === 'S' ? p[6] : 'N';
          acc.push({ time: p[1] || '', price: px, vol, amount: amt, count: 0, dir });
        }
        if (rows.length < 40) break;
      }
      if (acc.length) ticks = acc;
    } catch { /* fall back to SQLite */ }
  }

  if (isCnSym && ticks.length) {
    ticks = sanitizeCnTapeTicks(sym, ticks, { compactSidebar: false });
  }

  // 3. Persist to SQLite `ticks_cache`, or load same-session cached tape / live F5 fallback
  if (ticks.length && !settledTicksHit) {
    putCachedTicks(effStateDir, sym, tradeDate, prevClose, ticks);
  } else if (!ticks.length) {
    const rawDbHit = cachedTicksRow || getCachedTicks(effStateDir, sym);
    const sameSessionDbHit =
      rawDbHit &&
      (!isCnSym || !rawDbHit.trade_date || rawDbHit.trade_date === expectedCnTd)
        ? rawDbHit
        : null;
    if (sameSessionDbHit?.ticks?.length) {
      const cleanedDbTicks = isCnSym
        ? sanitizeCnTapeTicks(sym, sameSessionDbHit.ticks, { compactSidebar: false })
        : sameSessionDbHit.ticks;
      if (cleanedDbTicks.length) {
        ticks = cleanedDbTicks;
        tradeDate = sameSessionDbHit.trade_date || tradeDate;
      }
    }
    if (!ticks.length) {
      const f5 = await fetchF5Snapshot(sym, q, effStateDir).catch(() => null);
      if (Array.isArray(f5?.ticks) && f5.ticks.length) {
        ticks = sanitizeCnTapeTicks(sym, f5.ticks, { compactSidebar: false }).slice().reverse().map((t) => ({
          ...t,
          amount: roundN(toNum(t.price, 0) * toNum(t.vol, 0) * (isLots ? lotMult : 1), 0),
          count: 0,
        }));
      }
    }
  }

  // 4. O(N) Summary & `F2 分价表` Price-by-Volume Distribution
  let buyVol = 0;
  let sellVol = 0;
  let neutralVol = 0;
  let bigCount = 0;
  let bigBuyVol = 0;
  let bigSellVol = 0;
  let bigBuyAmt = 0;
  let bigSellAmt = 0;
  const levelMap = new Map();

  for (const tk of ticks) {
    const v = toNum(tk.vol, 0);
    const amt = toNum(tk.amount, 0);
    const big = amt >= 500000 || (isLots && v * lotMult >= 50000);
    tk.big = big;
    if (tk.dir === 'B') {
      buyVol += v;
      if (big) {
        bigCount += 1;
        bigBuyVol += v;
        bigBuyAmt += amt;
      }
    } else if (tk.dir === 'S') {
      sellVol += v;
      if (big) {
        bigCount += 1;
        bigSellVol += v;
        bigSellAmt += amt;
      }
    } else {
      neutralVol += v;
      if (big) bigCount += 1;
    }
    const pkey = Number(tk.price).toFixed(dec);
    let lv = levelMap.get(pkey);
    if (!lv) {
      lv = { price: Number(pkey), vol: 0, buy_vol: 0, sell_vol: 0, neutral_vol: 0, count: 0 };
      levelMap.set(pkey, lv);
    }
    lv.vol += v;
    lv.count += 1;
    if (tk.dir === 'B') lv.buy_vol += v;
    else if (tk.dir === 'S') lv.sell_vol += v;
    else lv.neutral_vol += v;
  }

  const totalVol = Math.max(1, buyVol + sellVol + neutralVol);
  let maxLevelVol = 1;
  const priceLevels = [...levelMap.values()].sort((a, b) => b.price - a.price);
  for (const lv of priceLevels) {
    if (lv.vol > maxLevelVol) maxLevelVol = lv.vol;
    lv.ratio_pct = roundN((lv.vol / totalVol) * 100, 2);
    lv.buy_ratio_pct = lv.vol > 0 ? roundN((lv.buy_vol / lv.vol) * 100, 1) : 0;
  }

  const result = {
    symbol: sym,
    name: getCanonicalName(sym, effStateDir) || q.name || sym,
    market: q.market || marketTagOf(sym),
    decimals: dec,
    prev_close: prevClose,
    last: q.last ?? (ticks.length ? ticks[ticks.length - 1].price : null),
    trade_date: tradeDate,
    total_count: ticks.length,
    total_vol: buyVol + sellVol + neutralVol,
    buy_vol: buyVol,
    sell_vol: sellVol,
    neutral_vol: neutralVol,
    big_count: bigCount,
    big_buy_vol: bigBuyVol,
    big_sell_vol: bigSellVol,
    big_buy_amt: bigBuyAmt,
    big_sell_amt: bigSellAmt,
    big_net_amt: bigBuyAmt - bigSellAmt,
    max_level_vol: maxLevelVol,
    price_levels: priceLevels,
    ticks,
  };
  if (ticks.length) {
    putCachedDataset(effStateDir, dsKey, result, {
      scope: 'f1_ticks',
      tradeDate,
      immutable: false,
    });
  }
  return cacheSet(ckey, result);
}

export {
  isCnEquityLotHands, parseSinaRow, parseSinaOrderBook, guardFreshQuote, fetchSinaBatch, fetchTencentHkBatch, fetchYahooSingle,
  fetchTencentUsBatch, fetchSinaFxQuote, fetchQuotesMap, enrichBatchQuoteMetrics, deriveLocalPeriodReturnsAndSpeed,
  searchWithLiveQuotes, fetchF5Snapshot, fetchFastQuoteAndBook, fetchFullDayTicks,
};
