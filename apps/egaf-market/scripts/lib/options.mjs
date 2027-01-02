// Black-Scholes / Black-76 option pricing, IV solver & CN/US multi-market option chains.
import {
  UA, SINA_HEADERS, SHFE_HEADERS, getDefaultStateDir,
  cacheGet, cacheSet, lastGoodGet, toNum, roundN, fetchText,
} from './http.mjs';
import {
  putCachedBars, getCachedDataset, putCachedDataset, isCnPostCloseSettled,
} from './storage.mjs';
import { enrichTechnicalIndicators } from './indicators.mjs';
import { YAHOO_NAMES } from './symbols.mjs';
import { parseSinaRow, fetchQuotesMap } from './quotes.mjs';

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
    const bidPx = toNum(f[1]);
    const askPx = toNum(f[3]);
    const midPx = bidPx && askPx && bidPx > 0 && askPx > 0 ? 0.5 * (bidPx + askPx) : null;
    const T = Math.max(1, daysLeft) / 365.0;
    let solvedIv = spot && lastPx ? solveImpliedVol(lastPx, spot, strike, T, side, 0.02) : null;
    if (solvedIv === null && spot && midPx) {
      solvedIv = solveImpliedVol(midPx, spot, strike, T, side, 0.02);
    }
    row[`${side}_code`] = `op_${opId.slice(7)}`;
    row[`${side}_name`] = f[37] || opId;
    row[`${side}_last`] = lastPx;
    row[`${side}_bid`] = bidPx;
    row[`${side}_ask`] = askPx;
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
      const bidPx = toNum(r[1]);
      const askPx = toNum(r[3]);
      const midPx = bidPx !== null && askPx !== null && bidPx > 0 && askPx > 0 ? 0.5 * (bidPx + askPx) : null;
      const chgPct = roundN(toNum(r[6], 0), 2);
      let iv = spot && last ? solveImpliedVol(last, spot, strike, T, side, 0.02) : null;
      if (iv === null && spot && midPx) {
        iv = solveImpliedVol(midPx, spot, strike, T, side, 0.02);
      }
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

async function fetchOptionContractKline(params = {}, stateDir = getDefaultStateDir()) {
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
  const sqlHit = getCachedDataset(stateDir, ckey, {
    maxAgeMs: isCnPostCloseSettled() ? 6 * 3600 * 1000 : 45000,
  });
  if (sqlHit?.payload?.bars?.length >= 2) {
    return cacheSet(ckey, sqlHit.payload);
  }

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
        putCachedBars(stateDir, code, '1D', 'none', {
          mode: 'candle',
          prev_close: null,
          bars,
          exhausted: false,
        });
        const out = {
          code,
          source: 'exchange',
          bars: enrichTechnicalIndicators(bars.slice(-90)),
        };
        putCachedDataset(stateDir, ckey, out, { scope: 'option_kline' });
        return cacheSet(ckey, out);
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
        putCachedBars(stateDir, `op_${occ}`, '1D', 'none', {
          mode: 'candle',
          prev_close: null,
          bars,
          exhausted: false,
        });
        const out = {
          code: `op_${occ}`,
          source: 'exchange',
          bars: enrichTechnicalIndicators(bars.slice(-90)),
        };
        putCachedDataset(stateDir, ckey, out, { scope: 'option_kline' });
        return cacheSet(ckey, out);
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
  const bsOut = {
    code,
    source: 'bs_model',
    bars: enrichTechnicalIndicators(bars),
  };
  if (bsOut.bars?.length >= 2) {
    putCachedDataset(stateDir, ckey, bsOut, { scope: 'option_kline' });
  }
  return cacheSet(ckey, bsOut);
}

async function fetchOptionChainDispatch(target, expiry, stateDir = getDefaultStateDir()) {
  const raw = String(target || '510050').trim();
  const lo = raw.toLowerCase().replace(/^(sh|sz)/, '');
  const ckey = `opt:${lo}:${expiry || ''}`;
  const cached = cacheGet(ckey, 8000);
  if (cached) return cached;
  if (isCnPostCloseSettled() && (ETF_OPTION_TARGETS[lo] || CFFEX_OPTION_TARGETS[lo] || SHFE_OPTION_TARGETS[lo])) {
    const sqlHit = getCachedDataset(stateDir, ckey, { maxAgeMs: 30 * 60 * 1000 });
    if (sqlHit?.payload?.rows?.length && isCnPostCloseSettled('', sqlHit.updated_at)) {
      return cacheSet(ckey, sqlHit.payload);
    }
  }

  let res;
  try {
    if (ETF_OPTION_TARGETS[lo]) res = await fetchEtfOptionChain(lo, expiry);
    else if (CFFEX_OPTION_TARGETS[lo]) res = await fetchCffexOptionChain(lo, expiry);
    else if (SHFE_OPTION_TARGETS[lo]) res = await fetchShfeOptionChain(lo, expiry);
    else res = await fetchUsOptionChainWithFallback(raw, expiry);
    if (res?.rows?.length) {
      putCachedDataset(stateDir, ckey, res, { scope: 'options' });
      if (res.expiry && `opt:${lo}:${res.expiry}` !== ckey) {
        putCachedDataset(stateDir, `opt:${lo}:${res.expiry}`, res, { scope: 'options' });
      }
    }
    return cacheSet(ckey, res);
  } catch (err) {
    const stale = lastGoodGet(ckey) || getCachedDataset(stateDir, ckey)?.payload;
    if (stale) return stale;
    throw err;
  }
}


export {
  OPTION_PRESETS, ETF_OPTION_TARGETS, CFFEX_OPTION_TARGETS, SHFE_OPTION_TARGETS,
  bsGreeks, bsPrice, solveImpliedVol, fetchOptionChainDispatch, fetchOptionContractKline,
};
