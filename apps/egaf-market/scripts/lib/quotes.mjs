// Multi-market real-time quote fetchers (CN/HK/US/Futures/FX), search quotes & F5 order-book snapshots.
import {
  SINA_HEADERS, EM_HEADERS, getDefaultStateDir, industryBoardCodeMap,
  cacheGet, cacheSet, lastGoodGet, toNum, roundN, fetchText, fetchEmJsonWithMirror,
} from './http.mjs';
import {
  getCachedTicks, putCachedTicks, getCachedDataset, putCachedDataset, isCnPostCloseSettled,
} from './storage.mjs';
import { liveStream } from './live-state.mjs';
import {
  CFFEX_NAMES, YAHOO_NAMES, isCnFundSym, isUsSessionSym, convertShanghaiHmsToNewYork,
  rememberCanonicalName, getCanonicalName,
  inferDirectTypeLabel, searchSymbols, resolveSymbol, marketTagOf, resolveEmSecid,
} from './symbols.mjs';
import {
  isCnEquityLotHands, cnLotMultiplier,
  normalizeProviderVolume, normalizeProviderAmount, canonicalVwapFromVolAmt,
} from './units.mjs';
import { loadWatchlist } from './state-files.mjs';

async function searchWithLiveQuotes(stateDir, query) {
  const q = String(query || '').trim();
  const watchSet = new Set(loadWatchlist(stateDir));
  let candidates;
  if (!q) {
    const seeds = [...watchSet].slice(0, 12);
    candidates = seeds.map((s) => ({ symbol: s, name: getCanonicalName(s) || s, market: marketTagOf(s), type_label: inferDirectTypeLabel(s) }));
  } else {
    candidates = (await searchSymbols(q)).slice(0, 12);
  }
  const syms = candidates.map((c) => c.symbol);
  const qmap = syms.length ? await fetchQuotesMap(syms) : {};
  return candidates
    .map((c) => {
      const live = qmap[c.symbol];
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
        change: live?.change ?? null,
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

// Guard against slower CDN edge nodes or 0.00%/vol=0 fallbacks clobbering a
// fresher quote for the same symbol on the same trading day.
function guardFreshQuote(sym, incoming) {
  if (!incoming || incoming.last == null) return incoming;
  const prev = lastGoodGet(`q:${sym}`);
  if (!prev || prev.last == null) return incoming;
  const todayStamp = new Date().toISOString().slice(0, 10);
  if (prev._day && prev._day !== todayStamp) {
    incoming._day = todayStamp;
    return incoming;
  }
  incoming._day = todayStamp;
  const newTime = normalizeTimeHms(incoming.time);
  const oldTime = normalizeTimeHms(prev.time);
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
  // Reject strictly older intraday exchange timestamp from lagging CDN node
  if (newTime && oldTime && newTime < oldTime && newVol <= oldVol) {
    return prev;
  }
  // Reject lower cumulative volume at same timestamp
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
      time: f[6] || '',
    };
  }
  if (sym.startsWith('nf_')) {
    if (toNum(f[0]) !== null) {
      const contract = sym.slice(3).toUpperCase();
      const pm = contract.match(/^[A-Z]+/);
      const prod = pm ? CFFEX_NAMES[pm[0]] || pm[0] : contract;
      const tail = pm ? contract.slice(pm[0].length) : '';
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
  const avgPrice = canonicalVwapFromVolAmt(sym, vol, amt);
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
      change: toNum(f[31], 0),
      change_pct: toNum(f[32], 0),
      volume: toNum(f[6], 0),
      amount: toNum(f[37]),
      bid: posNum(f[9]),
      ask: posNum(f[19]),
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
    if (
      liveStream.active &&
      liveStream.symbol === sym &&
      liveStream.quote &&
      Date.now() - liveStream.lastEventAt < 5000
    ) {
      out[sym] = liveStream.quote;
      continue;
    }
    const hit = cacheGet(`q:${sym}`, 650);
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
        for (const [k, v] of Object.entries(map)) {
          out[k] = cacheSet(`q:${k}`, guardFreshQuote(k, v));
        }
      } catch { /* ignore partial failure */ }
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
        const remUs = needUs.filter((s) => !out[s]);
        if (remUs.length) {
          const usMap = await fetchTencentUsBatch(remUs);
          for (const [k, v] of Object.entries(usMap)) {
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
  for (const sym of normList) {
    if (!out[sym]) {
      const stale = lastGoodGet(`q:${sym}`);
      if (stale) out[sym] = stale;
    }
  }
  return out;
}


async function fetchF5Snapshot(sym, baseQuote = null, stateDir = getDefaultStateDir()) {
  if (
    liveStream.active &&
    liveStream.symbol === sym &&
    liveStream.f5 &&
    Date.now() - liveStream.lastEventAt < 5000 &&
    (!isCnEquityLotHands(sym) ||
      liveStream.f5.asks?.length > 0 ||
      liveStream.f5.bids?.length > 0)
  ) {
    return liveStream.f5;
  }
  const ckey = `f5:${sym}`;
  const cached = cacheGet(ckey, 1400);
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
        const fields =
          'f43,f44,f45,f46,f47,f48,f49,f50,f51,f52,f57,f58,f60,f71,f84,f85,f92,f116,f117,f127,f128,f137,f140,f143,f146,f149,f161,f162,f163,f164,f167,f168,f169,f170,f171,f173,f183,f184,f185,f186,f187,f188,f191,f192';
        const d = (
          await fetchEmJsonWithMirror(
            `https://push2.eastmoney.com/api/qt/stock/get?fltt=2&invt=2&secid=${secid}&fields=${fields}`,
            { timeoutMs: 1400 }
          )
        )?.data;
        if (d) {
          const v = (x) => (x === '-' || x === undefined || x === null ? null : toNum(x));
          const vp = (x) => {
            const n = v(x);
            return n !== null && n > 0 ? n : null;
          };
          out.avg_price = vp(d.f71) ?? out.avg_price;
          out.vol_ratio = vp(d.f50) ?? out.vol_ratio;
          out.limit_up = vp(d.f51) ?? out.limit_up;
          out.limit_down = vp(d.f52) ?? out.limit_down;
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
            `https://push2.eastmoney.com/api/qt/stock/details/get?secid=${secid}&fields1=f1,f2,f3,f4&fields2=f51,f52,f53,f54,f55&pos=-145`,
            { timeoutMs: 1500 }
          )
        )?.data;
        if (Array.isArray(d?.details)) {
          const usTzP = isUsSessionSym(sym);
          out.ticks = d.details
            .slice(-140)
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
  const prevF5 = lastGoodGet(ckey) || getCachedDataset(stateDir, ckey)?.payload || null;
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
  if (out.asks.length || out.bids.length || out.ticks.length) {
    putCachedDataset(stateDir, ckey, out, { scope: 'f5' });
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
        const tcTime = normalizeTimeHms(f[30]);
        const tcHands = normalizeProviderVolume(sym, f[6], 'tencent-quote');
        const tcLast = posNum(f[3]);
        const tcPrev = posNum(f[4]);
        const sinaHands = quote ? toNum(quote.volume, 0) : 0;
        const sinaTime = quote ? normalizeTimeHms(quote.time) : '';
        // Only adopt Tencent price if Sina failed OR Tencent is strictly newer/larger volume
        const tcNewer =
          !quote ||
          (tcLast && tcTime && (!sinaTime || tcTime > sinaTime || (tcTime === sinaTime && tcHands > sinaHands)));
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
            amount: normalizeProviderAmount(sym, f[37], 'tencent-quote') ?? quote?.amount ?? null,
            time: tcTime || quote?.time || '',
          };
        } else if (quote && isCnFundSym(sym) && getCanonicalName(sym)) {
          quote = { ...quote, name: getCanonicalName(sym), decimals: 3 };
        }
        const tcF5 = {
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
          avg_price: posNum(f[51]) ?? f5Patch?.avg_price ?? null,
          limit_up: posNum(f[47]),
          limit_down: posNum(f[48]),
          pe_ttm: toNum(f[39]),
          pb: toNum(f[46]),
          float_cap: toNum(f[44]) ? roundN(toNum(f[44]) * 1e8, 0) : null,
          total_cap: toNum(f[45]) ? roundN(toNum(f[45]) * 1e8, 0) : null,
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
    return map[sym] ? { quote: map[sym], f5Patch: null } : null;
  }
  const map = await fetchSinaBatch([sym]).catch(() => ({}));
  return map[sym] ? { quote: map[sym], f5Patch: null } : null;
}

// Full-day tick-by-tick Time & Sales (`F1 成交明细') + Price-by-Volume (`F2 分价表') engine
// backed by Eastmoney `details/get?pos=0`, Tencent paginated `detail` fallback, and SQLite `ticks_cache`.
async function fetchFullDayTicks(stateDir, rawSymbol, { force = false } = {}) {
  const sym = await resolveSymbol(rawSymbol);
  const effStateDir = stateDir || getDefaultStateDir();
  const ckey = `f1_full:${sym}`;
  const dsKey = `f1:${sym}`;
  const isCnSym = /^(sh|sz|bj)\d{6}$/.test(sym);
  if (!force) {
    const hit = cacheGet(ckey, 2600);
    if (hit) return hit;
    const dsHit = getCachedDataset(effStateDir, dsKey);
    if (
      dsHit?.payload?.ticks?.length >= 10 &&
      (Date.now() - dsHit.updated_at < 3500 ||
        (isCnSym && isCnPostCloseSettled(dsHit.trade_date, dsHit.updated_at)))
    ) {
      return cacheSet(ckey, dsHit.payload);
    }
  }

  const cachedTicksRow = !force ? getCachedTicks(effStateDir, sym) : null;
  const settledTicksHit =
    !force &&
    isCnSym &&
    cachedTicksRow?.ticks?.length >= 20 &&
    isCnPostCloseSettled(cachedTicksRow.trade_date, cachedTicksRow.updated_at);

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

  // 3. Persist to SQLite `ticks_cache`, or load cached full-day tape when offline/post-close
  if (ticks.length && !settledTicksHit) {
    putCachedTicks(effStateDir, sym, tradeDate, prevClose, ticks);
  } else if (!ticks.length) {
    const dbHit = cachedTicksRow || getCachedTicks(effStateDir, sym);
    if (dbHit?.ticks?.length) {
      ticks = dbHit.ticks;
      tradeDate = dbHit.trade_date || tradeDate;
    } else {
      const f5 = await fetchF5Snapshot(sym, q, effStateDir).catch(() => null);
      if (Array.isArray(f5?.ticks) && f5.ticks.length) {
        ticks = f5.ticks.slice().reverse().map((t) => ({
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
  fetchTencentUsBatch, fetchSinaFxQuote, fetchQuotesMap, searchWithLiveQuotes, fetchF5Snapshot,
  fetchFastQuoteAndBook, fetchFullDayTicks,
};
