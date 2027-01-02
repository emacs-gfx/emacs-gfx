// Sector boards, multi-factor & cbond screener, F9 fundamentals, PK, 7-view market review & health.
import {
  UA, SINA_HEADERS, EM_HEADERS, getDefaultStateDir,
  industryBoardCodeMap, sinaBoardCodeMap, sinaBoardNameByCode, emSecidCache,
  cacheGet, cacheSet, lastGoodGet, lastGoodSet, dedupeInflight, toNum, roundN, nowStamp, fetchText, fetchEmJsonWithMirror,
} from './http.mjs';
import {
  openMarketDb,
  getCachedF9, putCachedF9, getCachedDataset, putCachedDataset,
  cnSessionInfo, isCnPostCloseSettled, latestCnTradeDateYmd, resolveSettledTradeDate, getDbStats,
  queryOhlcvBars, getCachedTicks, listCachedDailySymbols, loadAllSymbolMeta,
  upsertSecurityQuotes, upsertSecurityFundamentals, bulkUpsertCnFundamentals, countCnFundamentalsCoverage,
  upsertBoardsAndMembers,
  upsertSecurityFilings, querySecurityFilings,
  upsertMarketDailySnapshot, getMarketDailySnapshot,
  queryScreenerView, querySecurityOverview, queryBoardsView, queryBoardConstituentsView,
  upsertConvertibleBonds, queryConvertibleBondsView, queryPatternScreenerView,
} from './storage.mjs';
import { PATTERN_PRESETS, evaluateTechnicalPattern } from './indicators.mjs';
import { isCnFundSym, normalizeSync, resolveSymbol, marketTagOf, resolveEmSecid, extractMentionedEntities } from './symbols.mjs';
import { normalizeProviderVolume, normalizeProviderAmount } from './units.mjs';
import { DEFAULT_WATCHLIST, loadWatchlist, loadWatchlistGroups, loadRealHoldingsRaw, loadAlerts } from './state-files.mjs';
import { fetchSinaBatch, fetchTencentHkBatch, fetchQuotesMap, enrichBatchQuoteMetrics, deriveLocalPeriodReturnsAndSpeed, fetchF5Snapshot, fetchFullDayTicks } from './quotes.mjs';
import { fetchKline, fetchActiveCnUniverseSymbols } from './kline.mjs';
import { readBrokerCredentials } from './broker-adapter.mjs';

// ------------------------------------------------------------------ Eastmoney Boards, Screener & F9 Research

const CONCEPT_NOISE_RE =
  /(?:^(?:昨日涨停|昨日连板|昨日触板|百元股|低价股|微盘股|融资融券|转融券|沪股通|深股通|HS300|上证50_|上证180_|中证500|深成500|央视50_|标准普尔|富时罗素|MSCI中国|机构重仓|基金重仓|QFII重仓|社保重仓|证金持股|茅指数|宁组合|破净股|AB股|AH股|B股|ST股|权重股|价值股|红利股|红利破净|券商金股|历史新高|GDR)|(?:大盘|中盘|小盘)(?:价值|成长)|风格$|做市商)/;

function cleanBoardName(raw) {
  let s = String(raw || '')
    .replace(/_+$/g, '')
    .replace(/\s*(?:[ⅠⅡⅢⅣ]+|III|II)\s*$/u, '')
    .trim();
  if (/^HS300$/i.test(s)) s = '沪深300';
  else if (/^ZZ500$/i.test(s)) s = '中证500';
  else if (/^SZ50$/i.test(s)) s = '上证50';
  return s;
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

async function getSinaBoardFlowMap(kind = 'industry') {
  const isConcept = kind === 'concept';
  const ckey = `sina_bk_flow:${isConcept ? 'concept' : 'industry'}`;
  const hit = cacheGet(ckey, 25000);
  if (hit) return hit;
  const fenlei = isConcept ? 1 : 0;
  const map = new Map();
  try {
    const reqs = [
      fetchText(
        `https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/MoneyFlow.ssl_bkzj_bk?page=1&num=120&sort=netamount&asc=0&fenlei=${fenlei}`,
        { headers: SINA_HEADERS, timeoutMs: 3200, retries: 0 }
      ).catch(() => '[]'),
    ];
    if (isConcept) {
      reqs.push(
        fetchText(
          `https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/MoneyFlow.ssl_bkzj_bk?page=1&num=120&sort=netamount&asc=1&fenlei=${fenlei}`,
          { headers: SINA_HEADERS, timeoutMs: 3200, retries: 0 }
        ).catch(() => '[]')
      );
    }
    const pages = await Promise.all(reqs);
    for (const txt of pages) {
      const arr = JSON.parse(txt);
      if (!Array.isArray(arr)) continue;
      for (const it of arr) {
        const net = toNum(it.netamount);
        if (net === null) continue;
        const yi = roundN(net / 1e8, 2);
        const cat = String(it.category || '').trim();
        const nm = String(it.name || '').trim();
        if (cat && !map.has(cat)) map.set(cat, yi);
        if (nm && !map.has(nm)) map.set(nm, yi);
        const cn = cleanBoardName(nm);
        if (cn && !map.has(cn)) map.set(cn, yi);
      }
    }
  } catch { /* optional */ }
  return cacheSet(ckey, map);
}

function normalizeRegionBoardStem(raw) {
  return String(raw || '')
    .replace(/(?:板块|省|市|壮族自治区|回族自治区|维吾尔自治区|特别行政区|自治区)$/u, '')
    .trim();
}

function normalizeThemeBoardStem(raw) {
  return cleanBoardName(raw)
    .replace(/(?:概念股|概念|行业|板块|产业)$/u, '')
    .trim();
}

const INDEX_BOARD_SYMBOL_MAP = {
  '沪深300': 'sh000300',
  '上证50': 'sh000016',
  '上证180': 'sh000010',
  '上证380': 'sh000009',
  '上证指数': 'sh000001',
  '中证100': 'sh000903',
  '中证500': 'sh000905',
  '中证800': 'sh000906',
  '中证1000': 'sh000852',
  '中证2000': 'sz399303',
  '国证2000': 'sz399303',
  '中证全指': 'sh000985',
  '科创50': 'sh000688',
  '科创100': 'sh000698',
  '深证成指': 'sz399001',
  '深证100': 'sz399004',
  '深证100R': 'sz399004',
  '深证300': 'sz399007',
  '深成500': 'sz399001',
  '深证综指': 'sz399106',
  '创业板指': 'sz399006',
  '创业成份': 'sz399006',
  '创业板综': 'sz399102',
  '创业300': 'sz399012',
  '创业板50': 'sz399673',
  '央视50': 'sz399550',
  '北证50': 'bj899050',
};

async function loadSinaAreaBoards() {
  const hit = cacheGet('sina_boards:area', 30000);
  if (hit) return hit;
  try {
    const txt = await fetchText('https://money.finance.sina.com.cn/q/view/newFLJK.php?param=area', {
      headers: SINA_HEADERS,
      encoding: 'gbk',
      timeoutMs: 3600,
    });
    const m = txt.match(/=\s*(\{[\s\S]*\})/);
    if (!m) return [];
    const raw = JSON.parse(m[1]);
    const list = [];
    for (const [code, val] of Object.entries(raw)) {
      const f = String(val).split(',');
      if (f.length < 6) continue;
      const rawName = String(f[1] || '').trim();
      const pct = toNum(f[5]);
      if (!rawName || pct === null) continue;
      const stem = normalizeRegionBoardStem(rawName);
      list.push({
        code,
        name: rawName,
        stem,
        change_pct: roundN(pct, 2),
        leader: f[12] ? String(f[12]).trim() : '',
      });
    }
    return cacheSet('sina_boards:area', list);
  } catch {
    return [];
  }
}

async function resolveCoreThemeBoardPcts(boardCodeList) {
  const out = new Map();
  const pending = [];
  for (const rawCode of boardCodeList) {
    const bc = String(rawCode || '').replace(/^f10:/i, '').trim();
    if (!bc) continue;
    const hit = cacheGet(`f10_bd_pct:${bc}`, 60000);
    if (hit !== null && hit !== undefined) out.set(bc, hit);
    else if (!pending.includes(bc)) pending.push(bc);
  }
  if (!pending.length) return out;
  const chunks = [];
  for (let i = 0; i < pending.length; i += 6) {
    chunks.push(pending.slice(i, i + 6));
  }
  const symsByBc = new Map();
  const uniqueSyms = new Set();
  await Promise.all(
    chunks.map(async (chunk) => {
      try {
        const inExpr = chunk
          .map((c) => (/^\d+$/.test(c) ? c : `"${c.replace(/"/g, '')}"`))
          .join(',');
        const filter = encodeURIComponent(`(BOARD_CODE in (${inExpr}))`);
        const url = `https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_F10_CORETHEME_BOARDTYPE&columns=SECURITY_CODE,SECUCODE,BOARD_CODE&filter=${filter}&pageNumber=1&pageSize=200`;
        const json = JSON.parse(await fetchText(url, { headers: EM_HEADERS, timeoutMs: 2200, retries: 0 }));
        for (const r of json?.result?.data || []) {
          const bc = String(r.BOARD_CODE ?? '').trim();
          const sec = String(r.SECUCODE || '').trim().toUpperCase();
          const c6 = String(r.SECURITY_CODE || '').trim();
          let sym = '';
          if (/^\d{6}\.SH$/.test(sec)) sym = `sh${sec.slice(0, 6)}`;
          else if (/^\d{6}\.SZ$/.test(sec)) sym = `sz${sec.slice(0, 6)}`;
          else if (/^\d{6}\.BJ$/.test(sec)) sym = `bj${sec.slice(0, 6)}`;
          else if (/^\d{6}$/.test(c6)) sym = normalizeSync(c6);
          if (!bc || !sym) continue;
          let arr = symsByBc.get(bc);
          if (!arr) {
            arr = [];
            symsByBc.set(bc, arr);
          }
          if (arr.length < 18 && !arr.includes(sym)) {
            arr.push(sym);
            uniqueSyms.add(sym);
          }
        }
      } catch { /* optional */ }
    })
  );
  if (uniqueSyms.size > 0) {
    const qmap = await fetchQuotesMap([...uniqueSyms]).catch(() => ({}));
    for (const [bc, arr] of symsByBc.entries()) {
      let sum = 0;
      let cnt = 0;
      for (const s of arr) {
        const p = toNum(qmap[s]?.change_pct);
        if (p !== null) {
          sum += p;
          cnt++;
        }
      }
      if (cnt > 0) {
        const avg = roundN(sum / cnt, 2);
        cacheSet(`f10_bd_pct:${bc}`, avg);
        out.set(bc, avg);
      }
    }
  }
  return out;
}

async function loadSinaBoardsFallback(kind = 'industry') {
  const isConcept = kind === 'concept';
  const url = isConcept
    ? 'https://money.finance.sina.com.cn/q/view/newFLJK.php?param=class'
    : 'https://vip.stock.finance.sina.com.cn/q/view/newSinaHy.php';
  const [txt, flowMap] = await Promise.all([
    fetchText(url, { headers: SINA_HEADERS, encoding: 'gbk', timeoutMs: 4500 }),
    getSinaBoardFlowMap(kind).catch(() => new Map()),
  ]);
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
    const inflowYi = flowMap.has(code)
      ? flowMap.get(code)
      : flowMap.has(bname)
        ? flowMap.get(bname)
        : flowMap.has(rawName)
          ? flowMap.get(rawName)
          : null;
    list.push({
      code,
      name: bname,
      kind,
      change_pct: roundN(pct, 2),
      inflow_yi: inflowYi,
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

// Real-time Cailianpress (财联社) industry & concept boards (zero Eastmoney WAF drops,
// updates live during 09:15–09:25 call auction and continuous trading).
async function loadClsBoards(kind = 'industry') {
  const isConcept = kind === 'concept';
  const typeParam = isConcept ? 'concept' : 'industry';
  const url = `https://x-quote.cls.cn/web_quote/plate/plate_list?app=CailianpressWeb&os=web&page=2&rever=1&sv=7.7.5&type=${typeParam}&way=change`;
  const json = JSON.parse(await fetchText(url, { timeoutMs: 3800, retries: 1 }));
  const arr = json?.data?.plate_data || [];
  if (!Array.isArray(arr) || !arr.length) return [];
  const list = [];
  const seenCodes = new Set();
  const seenNames = new Set();
  for (const it of arr) {
    const code = String(it.secu_code || '').trim();
    const bname = String(it.secu_name || '').trim();
    if (!code || !bname || seenCodes.has(code) || seenNames.has(bname)) continue;
    if (isConcept && CONCEPT_NOISE_RE.test(bname)) continue;
    const chgRatio = toNum(it.change);
    if (chgRatio === null) continue;
    seenCodes.add(code);
    seenNames.add(bname);
    const pct = roundN(chgRatio * 100, 2);
    const upCnt = Math.max(0, Math.round(toNum(it.limit_up, 0)));
    const dnCnt = Math.max(0, Math.round(toNum(it.limit_down, 0)));
    const cnt = upCnt + dnCnt;
    const inflowYi = it.main_fund_diff != null ? roundN(toNum(it.main_fund_diff, 0) / 1e8, 2) : null;
    const fs = it.first_stock || null;
    const lName = String(fs?.secu_name || '').trim();
    const lPct = fs?.change != null ? roundN(toNum(fs.change, 0) * 100, 1) : null;
    const lCodeRaw = String(fs?.secu_code || '').trim();
    const lSym = lCodeRaw ? normalizeSync(lCodeRaw.replace(/\.BJ$/i, '')) : '';
    const finalLSym = /\.BJ$/i.test(lCodeRaw) ? `bj${lCodeRaw.slice(0, 6)}` : lSym;
    if (!isConcept) {
      industryBoardCodeMap.set(bname, code);
    }
    sinaBoardNameByCode.set(code, bname);
    list.push({
      code,
      name: bname,
      kind,
      change_pct: pct,
      inflow_yi: inflowYi,
      amount_yi: null,
      weight: roundN(Math.max(20, cnt * 5.5 + Math.abs(inflowYi || 0) * 14), 1),
      up_count: upCnt,
      down_count: dnCnt,
      count: cnt,
      leader: lName && lPct != null ? `${lName} (${lPct >= 0 ? '+' : ''}${lPct.toFixed(1)}%)` : lName,
      leader_symbol: finalLSym || '',
    });
  }
  list.sort((a, b) => b.change_pct - a.change_pct);
  return list;
}

async function fetchClsBoardStocks(boardCode, boardName = '') {
  const url = `https://x-quote.cls.cn/web_quote/plate/stocks?app=CailianpressWeb&os=web&rever=1&secu_code=${encodeURIComponent(boardCode)}&sv=7.7.5&way=change`;
  const json = JSON.parse(await fetchText(url, { timeoutMs: 4200, retries: 1 }));
  const stocks = json?.data?.stocks || [];
  if (!Array.isArray(stocks) || !stocks.length) return [];
  const syms = stocks
    .map((s) => {
      const raw = String(s.secu_code || '').trim();
      if (/^\d{6}\.BJ$/i.test(raw)) return `bj${raw.slice(0, 6)}`;
      return normalizeSync(raw);
    })
    .filter(Boolean);
  const [tcMap, flowMap] = await Promise.all([
    fetchTencentCnQuotesMap(syms),
    getSinaMoneyFlowMap(),
  ]);
  const lbl = boardName || sinaBoardNameByCode.get(boardCode) || '板块成分';
  return stocks
    .map((s) => {
      const raw = String(s.secu_code || '').trim();
      const sym = /^\d{6}\.BJ$/i.test(raw) ? `bj${raw.slice(0, 6)}` : normalizeSync(raw);
      if (!sym) return null;
      const tc = tcMap[sym] || {};
      const last = tc.last ?? toNum(s.last_px);
      if (!last || last <= 0) return null;
      const pct = tc.change_pct ?? (s.change != null ? roundN(toNum(s.change, 0) * 100, 2) : 0);
      const pe = tc.pe_ttm ?? null;
      const pb = tc.pb ?? null;
      const mcapYi = tc.mcap_yi ?? (toNum(s.cmc) ? roundN(toNum(s.cmc, 0) / 1e8, 1) : null);
      return {
        symbol: sym,
        code: sym.replace(/^[a-z]+/i, ''),
        name: String(s.secu_name || sym).trim(),
        market: 'CN',
        industry: lbl,
        last,
        change_pct: pct,
        change: tc.change ?? null,
        amount_yi: tc.amount_yi ?? null,
        turnover_pct: tc.turnover_pct ?? null,
        vol_ratio: tc.vol_ratio ?? null,
        inflow_wan: flowMap[sym] ?? (toNum(s.fundflow) != null ? roundN(toNum(s.fundflow, 0) / 1e4, 0) : null),
        mcap_yi: mcapYi,
        pe_ttm: pe,
        pb,
        roe: tc.roe ?? null,
        ytd_pct: null,
      };
    })
    .filter(Boolean);
}

function parseCnMoneyYi(raw) {
  const s = String(raw || '').trim();
  if (!s) return null;
  const m = s.match(/^([+-]?\d+(?:\.\d+)?)\s*(万亿|亿|万)?/);
  if (!m) return null;
  const v = Number(m[1]);
  if (!Number.isFinite(v)) return null;
  const unit = m[2] || '亿';
  if (unit === '万亿') return roundN(v * 10000, 1);
  if (unit === '万') return roundN(v / 10000, 2);
  return roundN(v, 1);
}

function makeEastmoneyBreadthBuckets(counts9) {
  const c = (i) => Math.max(0, Math.round(toNum(counts9?.[i], 0)));
  return [
    { id: 'zt',   label: '涨停',     short: '涨停',     count: c(0), dir: 'up',   extreme: true },
    { id: 'u5p',  label: '涨停-5%',  short: '涨停-5%',  count: c(1), dir: 'up' },
    { id: 'u1_5', label: '5-1%',     short: '5-1%',     count: c(2), dir: 'up' },
    { id: 'u0_1', label: '1-0%',     short: '1-0%',     count: c(3), dir: 'up' },
    { id: 'fl',   label: '平盘',     short: '平盘',     count: c(4), dir: 'flat' },
    { id: 'd0_1', label: '0-1%',     short: '0-1%',     count: c(5), dir: 'down' },
    { id: 'd1_5', label: '1-5%',     short: '1-5%',     count: c(6), dir: 'down' },
    { id: 'd5p',  label: '5%-跌停',  short: '5%-跌停',  count: c(7), dir: 'down' },
    { id: 'dt',   label: '跌停',     short: '跌停',     count: c(8), dir: 'down', extreme: true },
  ];
}

function buildEastmoneyBreadthBucketsFromFenbu(fenbuList) {
  if (!Array.isArray(fenbuList) || !fenbuList.length) return null;
  const map = {};
  for (const item of fenbuList) {
    if (item && typeof item === 'object') {
      for (const [k, v] of Object.entries(item)) {
        map[String(k)] = Math.max(0, Math.round(toNum(v, 0)));
      }
    }
  }
  const sumKeys = (keys) => keys.reduce((acc, k) => acc + (map[String(k)] || 0), 0);
  const zt = map['11'] || 0;
  const u5p = sumKeys([6, 7, 8, 9, 10]);
  const u1_5 = sumKeys([2, 3, 4, 5]);
  const u0_1 = map['1'] || 0;
  const flat = map['0'] || 0;
  const d0_1 = map['-1'] || 0;
  const d1_5 = sumKeys([-2, -3, -4, -5]);
  const d5p = sumKeys([-6, -7, -8, -9, -10]);
  const dt = map['-11'] || 0;
  const upTotal = zt + u5p + u1_5 + u0_1;
  const downTotal = dt + d5p + d1_5 + d0_1;
  if (upTotal + downTotal <= 0) return null;
  const counts = [zt, u5p, u1_5, u0_1, flat, d0_1, d1_5, d5p, dt];
  return {
    up: upTotal,
    down: downTotal,
    flat,
    limit_up: zt,
    limit_down: dt,
    counts,
    buckets: makeEastmoneyBreadthBuckets(counts),
  };
}

function buildBreadthBuckets(ud) {
  if (!ud) return [];
  const zt = Math.max(0, Math.round(toNum(ud.up_num, 0)));
  const dt = Math.max(0, Math.round(toNum(ud.down_num, 0)));
  const up10 = Math.max(0, Math.round(toNum(ud.up_10, 0)));
  const up8 = Math.max(0, Math.round(toNum(ud.up_8, 0)));
  const up6 = Math.max(0, Math.round(toNum(ud.up_6, 0)));
  const up4 = Math.max(0, Math.round(toNum(ud.up_4, 0)));
  const up2 = Math.max(0, Math.round(toNum(ud.up_2, 0)));
  const dn10 = Math.max(0, Math.round(toNum(ud.down_10, 0)));
  const dn8 = Math.max(0, Math.round(toNum(ud.down_8, 0)));
  const dn6 = Math.max(0, Math.round(toNum(ud.down_6, 0)));
  const dn4 = Math.max(0, Math.round(toNum(ud.down_4, 0)));
  const dn2 = Math.max(0, Math.round(toNum(ud.down_2, 0)));
  const flat = Math.max(0, Math.round(toNum(ud.flat_num, 0)));
  const riseTot = Math.max(zt, Math.round(toNum(ud.rise_num, up10 + up8 + up6 + up4 + up2)));
  const fallTot = Math.max(dt, Math.round(toNum(ud.fall_num, dn10 + dn8 + dn6 + dn4 + dn2)));
  const u5p = Math.max(0, up10 + up8 + Math.round(up6 * 0.5) - zt);
  const u0_1 = Math.min(Math.max(0, riseTot - zt - u5p), Math.round(up2 * 0.58));
  const u1_5 = Math.max(0, riseTot - zt - u5p - u0_1);
  const d5p = Math.max(0, dn10 + dn8 + Math.round(dn6 * 0.5) - dt);
  const d0_1 = Math.min(Math.max(0, fallTot - dt - d5p), Math.round(dn2 * 0.58));
  const d1_5 = Math.max(0, fallTot - dt - d5p - d0_1);
  return makeEastmoneyBreadthBuckets([zt, u5p, u1_5, u0_1, flat, d0_1, d1_5, d5p, dt]);
}

function classifyEastmoneyEmotion(score) {
  const s = Math.round(toNum(score, 50));
  if (s >= 80) return '沸腾';
  if (s >= 60) return '升温';
  if (s >= 40) return '平稳';
  if (s >= 20) return '降温';
  return '冰点';
}

// Zero-WAF cached list of EastMoney's ~195 A-share ST stocks (`BOARD_CODE=511` on
// `datacenter-web.eastmoney.com`), complementing `push2ex/getTopicZDFenBu` (which
// excludes ST stocks) so the 9-bucket histogram matches EastMoney App's full 沪深京
// 5,580-stock universe (`4759:110:711`) without hitting `push2.eastmoney.com`.
async function loadCnStSymbolList(stateDir = getDefaultStateDir()) {
  const memKey = 'cn_st_symbols_v1';
  const memHit = cacheGet(memKey, 6 * 3600 * 1000);
  if (Array.isArray(memHit) && memHit.length >= 80) return memHit;
  const sqlHit = getCachedDataset(stateDir, memKey, { maxAgeMs: 12 * 3600 * 1000 });
  if (Array.isArray(sqlHit?.payload) && sqlHit.payload.length >= 80) {
    return cacheSet(memKey, sqlHit.payload);
  }
  try {
    const flt = encodeURIComponent('(BOARD_CODE=511)');
    const url = `https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_F10_CORETHEME_BOARDTYPE&columns=SECUCODE,SECURITY_CODE&filter=${flt}&pageNumber=1&pageSize=500`;
    const json = JSON.parse(await fetchText(url, { headers: EM_HEADERS, timeoutMs: 2600, retries: 0 }));
    const syms = [];
    const seen = new Set();
    for (const r of json?.result?.data || []) {
      const sc = String(r?.SECUCODE || '').trim().toUpperCase();
      let sym = '';
      if (/^\d{6}\.SH$/.test(sc)) sym = `sh${sc.slice(0, 6)}`;
      else if (/^\d{6}\.SZ$/.test(sc)) sym = `sz${sc.slice(0, 6)}`;
      else if (/^\d{6}\.BJ$/.test(sc)) sym = `bj${sc.slice(0, 6)}`;
      if (sym && !seen.has(sym)) {
        seen.add(sym);
        syms.push(sym);
      }
    }
    if (syms.length >= 80) {
      putCachedDataset(stateDir, memKey, syms);
      return cacheSet(memKey, syms);
    }
  } catch { /* fallback to local symbol_meta below */ }
  const staleHit = getCachedDataset(stateDir, memKey, { maxAgeMs: 30 * 24 * 3600 * 1000 });
  if (Array.isArray(staleHit?.payload) && staleHit.payload.length >= 50) {
    return cacheSet(memKey, staleHit.payload);
  }
  const localSt = (loadAllSymbolMeta(stateDir) || [])
    .filter((m) => /^(?:sh|sz|bj)\d{6}$/i.test(m.symbol) && /(?:ST|退)/i.test(String(m.name || '')))
    .map((m) => m.symbol);
  return localSt.length ? cacheSet(memKey, localSt) : [];
}

async function fetchTencentStBreadthBuckets(stateDir = getDefaultStateDir()) {
  const hit = cacheGet('st_breadth_buckets_v1', 2500);
  if (hit) return hit;
  const stSyms = await loadCnStSymbolList(stateDir);
  if (!stSyms.length) return null;
  const chunks = [];
  for (let i = 0; i < stSyms.length; i += 70) {
    chunks.push(stSyms.slice(i, i + 70));
  }
  const counts = [0, 0, 0, 0, 0, 0, 0, 0, 0];
  let activeCount = 0;
  await Promise.all(
    chunks.map(async (chunk) => {
      try {
        const txt = await fetchText(`https://qt.gtimg.cn/q=${chunk.join(',')}`, {
          encoding: 'gbk',
          timeoutMs: 2200,
          retries: 0,
        });
        for (const line of String(txt || '').split(/\r?\n/)) {
          const eq = line.indexOf('="');
          if (eq < 0) continue;
          const p = line.slice(eq + 2).replace(/";?\s*$/, '').split('~');
          if (p.length < 49) continue;
          const px = toNum(p[3], 0);
          const prev = toNum(p[4], 0);
          const vol = toNum(p[6], 0);
          const pct2 = toNum(p[32], 0);
          const ztPx = toNum(p[47], 0);
          const dtPx = toNum(p[48], 0);
          if (!(px > 0) || !(prev > 0) || !(vol > 0)) continue;
          activeCount += 1;
          if (ztPx > 0 && px >= ztPx - 1e-4) counts[0] += 1;
          else if (dtPx > 0 && px <= dtPx + 1e-4) counts[8] += 1;
          else if (Math.abs(px - prev) < 1e-4) counts[4] += 1;
          else if (px > prev) {
            if (pct2 > 5.0) counts[1] += 1;
            else if (pct2 >= 1.0) counts[2] += 1;
            else counts[3] += 1;
          } else {
            if (pct2 < -5.0) counts[7] += 1;
            else if (pct2 <= -1.0) counts[6] += 1;
            else counts[5] += 1;
          }
        }
      } catch { /* partial chunk fallback */ }
    })
  );
  return activeCount > 0 ? cacheSet('st_breadth_buckets_v1', counts) : null;
}

function reconcileFullUniverseBreadthCounts(baseCounts, stCounts, clsUd) {
  const c = baseCounts.map((n, idx) => Math.max(0, Math.round(n + (stCounts?.[idx] || 0))));
  const targetUp = clsUd && toNum(clsUd.rise_num, 0) > 0 ? Math.round(toNum(clsUd.rise_num, 0)) : null;
  const targetFl = clsUd && clsUd.flat_num != null ? Math.max(0, Math.round(toNum(clsUd.flat_num, 0))) : null;
  const targetDn = clsUd && toNum(clsUd.fall_num, 0) > 0 ? Math.round(toNum(clsUd.fall_num, 0)) : null;
  const targetZt = clsUd && clsUd.up_num != null ? Math.max(0, Math.round(toNum(clsUd.up_num, 0))) : null;
  const targetDt = clsUd && clsUd.down_num != null ? Math.max(0, Math.round(toNum(clsUd.down_num, 0))) : null;

  if (targetZt !== null && c[0] !== targetZt) {
    const diff = c[0] - targetZt;
    c[0] = targetZt;
    c[1] = Math.max(0, c[1] + diff);
  }
  if (targetDt !== null && c[8] !== targetDt) {
    const diff = c[8] - targetDt;
    c[8] = targetDt;
    c[7] = Math.max(0, c[7] + diff);
  }
  if (targetFl !== null) c[4] = targetFl;

  const scaleTriplet = (idxs, targetInner) => {
    const curInner = idxs.reduce((acc, k) => acc + c[k], 0);
    if (targetInner <= 0) {
      for (const k of idxs) c[k] = 0;
      return;
    }
    if (curInner === targetInner) return;
    if (curInner <= 0) {
      c[idxs[1]] = targetInner;
      return;
    }
    const raw = idxs.map((k) => (c[k] * targetInner) / curInner);
    const flr = raw.map((v) => Math.floor(v));
    let rem = targetInner - flr.reduce((a, b) => a + b, 0);
    const order = raw
      .map((v, i) => ({ i, frac: v - flr[i] }))
      .sort((a, b) => b.frac - a.frac);
    for (let j = 0; j < order.length && rem > 0; j += 1, rem -= 1) {
      flr[order[j].i] += 1;
    }
    idxs.forEach((k, i) => {
      c[k] = Math.max(0, flr[i]);
    });
  };

  if (targetUp !== null) scaleTriplet([1, 2, 3], Math.max(0, targetUp - c[0]));
  if (targetDn !== null) scaleTriplet([5, 6, 7], Math.max(0, targetDn - c[8]));
  return c;
}

// Single zero-WAF Sohu `hisHq` batch for `上证 + 深证综指 + 北证50` (`zs_000001,zs_399106,zs_899050`)
// returning exact 3-market daily turnover history (matches EastMoney App `13186亿 / +608亿 4.83% /
// 近60日平均 15773亿 -16.40%` to the exact integer and hundredth of a percent).
async function fetchThreeMarketTurnoverHistory(stateDir = getDefaultStateDir()) {
  const memKey = 'cn_3mkt_turnover_hist_v1';
  const memHit = cacheGet(memKey, 10 * 60 * 1000);
  if (Array.isArray(memHit) && memHit.length >= 20) return memHit;
  const sqlHit = getCachedDataset(stateDir, memKey, { maxAgeMs: 4 * 3600 * 1000 });
  if (Array.isArray(sqlHit?.payload) && sqlHit.payload.length >= 20) {
    return cacheSet(memKey, sqlHit.payload);
  }
  try {
    const endD = new Date();
    const startD = new Date(endD.getTime() - 140 * 24 * 3600 * 1000);
    const fmtCompact = (d) => d.toISOString().slice(0, 10).replace(/-/g, '');
    const url = `https://q.stock.sohu.com/hisHq?code=zs_000001,zs_399106,zs_899050&start=${fmtCompact(startD)}&end=${fmtCompact(endD)}&stat=1&order=D&period=d`;
    const arr = JSON.parse(await fetchText(url, { encoding: 'gbk', timeoutMs: 2800, retries: 0 }));
    if (Array.isArray(arr) && arr.length >= 2) {
      const byCode = {};
      for (const it of arr) {
        const code = String(it?.code || '');
        const map = {};
        for (const r of it?.hq || []) {
          const dt = String(r?.[0] || '').trim();
          const amtWan = toNum(r?.[8], 0);
          if (/^\d{4}-\d{2}-\d{2}$/.test(dt) && amtWan > 0) {
            map[dt] = amtWan / 1e4; // 万 -> 亿
          }
        }
        byCode[code] = map;
      }
      const shMap = byCode.zs_000001 || {};
      const szMap = byCode.zs_399106 || {};
      const bjMap = byCode.zs_899050 || {};
      const dates = Object.keys(shMap)
        .filter((d) => szMap[d] > 0)
        .sort((a, b) => (b > a ? 1 : b < a ? -1 : 0));
      const series = dates.slice(0, 68).map((d) => ({
        date: d,
        total_yi: roundN((shMap[d] || 0) + (szMap[d] || 0) + (bjMap[d] || 0), 2),
      }));
      if (series.length >= 20) {
        putCachedDataset(stateDir, memKey, series);
        return cacheSet(memKey, series);
      }
    }
  } catch { /* fallback to stale SQLite below */ }
  const stale = getCachedDataset(stateDir, memKey, { maxAgeMs: 14 * 24 * 3600 * 1000 });
  return Array.isArray(stale?.payload) ? cacheSet(memKey, stale.payload) : [];
}

let settledBreadthCache = null;

// Fast (~75ms) standalone A-share 3-market (`沪深京三市`, full ~5,580 universe incl. ST)
// breadth, volume delta vs yesterday, 60-day average turnover, and Eastmoney-standard
// 9-bucket rise/fall histogram. Freezes deterministically on weekends, holidays, and post-close.
async function fetchBreadthSnapshot(stateDir = getDefaultStateDir()) {
  const ckey = 'breadth_snapshot';
  const cached = cacheGet(ckey, 1500);
  if (cached) return cached;

  const shFmt = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Asia/Shanghai',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    second: '2-digit',
    weekday: 'short',
    hour12: false,
  });
  const shPts = Object.fromEntries(shFmt.formatToParts(new Date()).map((p) => [p.type, p.value]));
  const todayCompact = `${shPts.year}${shPts.month}${shPts.day}`;
  const shHour = shPts.hour === '24' ? '00' : shPts.hour;
  const shHm = `${shHour}:${shPts.minute}`;
  const shHms = `${shHour}:${shPts.minute}:${shPts.second || '00'}`;
  const isCnWeekday = !['Sat', 'Sun'].includes(shPts.weekday);
  const inPossibleTradingClock = isCnWeekday && shHm >= '09:14' && shHm <= '15:05';

  // Return immutable settled breadth immediately when outside trading hours, or on a
  // verified weekday holiday (re-checked at most once every 10 minutes).
  if (settledBreadthCache?.snapshot?.universe_v === 2) {
    if (!inPossibleTradingClock && settledBreadthCache.checkedCalendarDay === todayCompact) {
      return settledBreadthCache.snapshot;
    }
    if (
      settledBreadthCache.isHoliday &&
      settledBreadthCache.checkedCalendarDay === todayCompact &&
      Date.now() - settledBreadthCache.cachedAt < 10 * 60 * 1000
    ) {
      return settledBreadthCache.snapshot;
    }
  }

  const breadth = {
    universe_v: 2,
    up: 0,
    down: 0,
    flat: 0,
    turnover_yi: 0,
    turnover_delta_yi: null,
    turnover_delta_pct: null,
    turnover_delta_text: '',
    predicted_turnover_yi: null,
    preview_turnover_text: '',
    preview_delta_text: '',
    avg_60d_turnover_yi: null,
    avg_60d_delta_pct: null,
    limit_up: null,
    limit_up_natural: null,
    limit_down: null,
    broken_count: null,
    seal_rate_text: '',
    market_degree: null,
    emotion_score: null,
    emotion_label: '',
    avg_rise_pct: null,
    profit_ratio: '',
    main_net_inflow_yi: null,
    prev_zt_pct: null,
    prev_zt_text: '',
    is_closed: false,
    trade_date: '',
    checked_day: todayCompact,
    buckets: [],
    updated_at: shHms,
  };

  let gotEmotion = false;
  let gotEmFenbu = false;
  let emParsedObj = null;
  let clsUdObj = null;
  const [sinaIdxRes, emRes, clsRes, stBucketsRes, turnHistRes] = await Promise.allSettled([
    fetchSinaBatch(['sh000001', 'sz399106', 'bj899050']),
    fetchText('https://push2ex.eastmoney.com/getTopicZDFenBu?ut=7eea3edcaed734bea9cbfc24409ed989&dpt=wz.ztzt', {
      timeoutMs: 2800,
      retries: 1,
    }),
    fetchText('https://x-quote.cls.cn/v2/quote/a/stock/emotion?app=CailianpressWeb&os=web&sv=7.7.5', {
      timeoutMs: 2800,
      retries: 1,
    }),
    fetchTencentStBreadthBuckets(stateDir),
    fetchThreeMarketTurnoverHistory(stateDir),
  ]);

  let liveIndexTradeDate = '';
  let sinaTurnYi = 0;
  let sinaBjYi = 0;
  if (sinaIdxRes.status === 'fulfilled' && sinaIdxRes.value) {
    const sm = sinaIdxRes.value;
    const rawTd = String(sm.sh000001?.trade_date || sm.sz399106?.trade_date || '').replace(/-/g, '');
    if (/^\d{8}$/.test(rawTd)) liveIndexTradeDate = rawTd;
    sinaBjYi = Math.max(0, toNum(sm.bj899050?.amount, 0)) / 1e8;
    const sumAmt =
      Math.max(0, toNum(sm.sh000001?.amount, 0)) +
      Math.max(0, toNum(sm.sz399106?.amount, 0)) +
      Math.max(0, toNum(sm.bj899050?.amount, 0));
    if (sumAmt > 0) sinaTurnYi = sumAmt / 1e8;
  }

  const isHolidayToday = Boolean(
    /^\d{8}$/.test(liveIndexTradeDate) && liveIndexTradeDate < todayCompact
  );
  const isMarketClosed = !inPossibleTradingClock || isHolidayToday;

  let emQdate = '';
  if (emRes.status === 'fulfilled' && emRes.value) {
    try {
      const emData = JSON.parse(emRes.value)?.data;
      emQdate = String(emData?.qdate || '').trim();
      const refTradeDate = /^\d{8}$/.test(liveIndexTradeDate) ? liveIndexTradeDate : todayCompact;
      const fenbuStaleDuringAuction =
        !isMarketClosed &&
        !isHolidayToday &&
        /^\d{8}$/.test(emQdate) &&
        emQdate < refTradeDate &&
        shHm >= '09:15' &&
        shHm < '09:31';
      emParsedObj = !fenbuStaleDuringAuction
        ? buildEastmoneyBreadthBucketsFromFenbu(emData?.fenbu)
        : null;
      if (emParsedObj) {
        gotEmFenbu = true;
      }
    } catch { /* fallback to CLS buckets below */ }
  }

  if (clsRes.status === 'fulfilled' && clsRes.value) {
    try {
      const ed = JSON.parse(clsRes.value)?.data;
      if (ed) {
        gotEmotion = true;
        const ud = ed.up_down_dis;
        if (ud && (toNum(ud.rise_num, 0) + toNum(ud.fall_num, 0) > 0)) {
          clsUdObj = ud;
        }
        const turnYi = parseCnMoneyYi(ed.shsz_balance);
        if (turnYi != null && turnYi > 0) breadth.turnover_yi = Math.round(turnYi);
        const dTxt = String(ed.shsz_balance_change_px || '').trim();
        const dYi = parseCnMoneyYi(dTxt);
        if (dYi != null) {
          breadth.turnover_delta_yi = dYi;
          breadth.turnover_delta_text = dTxt || `${dYi >= 0 ? '+' : ''}${Math.round(dYi)}亿`;
        }
        const prevYi = parseCnMoneyYi(ed.preview_balance);
        if (prevYi != null && prevYi > 0) {
          breadth.predicted_turnover_yi = Math.round(prevYi + sinaBjYi);
        }
        breadth.preview_turnover_text = String(ed.preview_balance || '').trim();
        breadth.preview_delta_text = String(ed.preview_balance_change_px || '').trim();
        breadth.seal_rate_text = String(ed.up_ratio || '').trim();
        breadth.broken_count = ed.up_open_num != null ? Math.round(toNum(ed.up_open_num, 0)) : null;
        breadth.market_degree = toNum(ed.market_degree);
        breadth.profit_ratio = String(ed.profit_ratio || '').trim();
        const perfRaw = String(ed.performance || '').trim();
        if (perfRaw) {
          const perfNum = parseFloat(perfRaw.replace('%', ''));
          if (Number.isFinite(perfNum)) {
            breadth.prev_zt_pct = roundN(perfNum, 2);
            breadth.prev_zt_text = `${perfNum >= 0 ? '+' : ''}${perfNum.toFixed(2)}%`;
          }
        }
        const pScore = parseFloat(breadth.profit_ratio);
        const effScore = Number.isFinite(pScore)
          ? Math.round(pScore)
          : breadth.market_degree != null
            ? Math.round(breadth.market_degree)
            : null;
        if (effScore !== null) {
          breadth.emotion_score = effScore;
          breadth.emotion_label = classifyEastmoneyEmotion(effScore);
        }
      }
    } catch { /* fallback below */ }
  }

  // Merge non-ST `getTopicZDFenBu` (`5389` stocks) + ST live quotes (`~191` active ST stocks)
  // reconciled with CLS full-universe `rise_num / flat_num / fall_num / up_num / down_num`
  // -> 100% EastMoney App `沪深京三市` full-universe parity (`4759:110:711`)!
  const stCounts = stBucketsRes.status === 'fulfilled' ? stBucketsRes.value : null;
  if (emParsedObj) {
    breadth.limit_up_natural = emParsedObj.limit_up;
    const mergedCounts = (stCounts || clsUdObj)
      ? reconcileFullUniverseBreadthCounts(emParsedObj.counts, stCounts, clsUdObj)
      : emParsedObj.counts;
    breadth.limit_up = mergedCounts[0];
    breadth.limit_down = mergedCounts[8];
    breadth.flat = mergedCounts[4];
    breadth.up = mergedCounts[0] + mergedCounts[1] + mergedCounts[2] + mergedCounts[3];
    breadth.down = mergedCounts[5] + mergedCounts[6] + mergedCounts[7] + mergedCounts[8];
    breadth.buckets = makeEastmoneyBreadthBuckets(mergedCounts);
  } else if (clsUdObj) {
    breadth.up = Math.round(toNum(clsUdObj.rise_num, 0));
    breadth.down = Math.round(toNum(clsUdObj.fall_num, 0));
    breadth.flat = Math.round(toNum(clsUdObj.flat_num, 0));
    breadth.limit_up = clsUdObj.up_num != null ? Math.round(toNum(clsUdObj.up_num, 0)) : null;
    breadth.limit_down = clsUdObj.down_num != null ? Math.round(toNum(clsUdObj.down_num, 0)) : null;
    breadth.buckets = buildBreadthBuckets(clsUdObj);
  }

  if (sinaTurnYi > 0) {
    breadth.turnover_yi = Math.round(sinaTurnYi);
  }

  // Populate 3-market main net inflow (`主力净流入` card in EastMoney `市场概况` popover)
  if (breadth.main_net_inflow_yi === null) {
    try {
      const db = openMarketDb(stateDir);
      if (db) {
        const mfRow = db.prepare(
          `SELECT COUNT(main_inflow) AS cnt, ROUND(SUM(main_inflow) / 100000000.0, 2) AS net_yi
           FROM security_quotes
           WHERE (symbol GLOB 'sh6*' OR symbol GLOB 'sz0*' OR symbol GLOB 'sz3*' OR symbol GLOB 'bj*')`
        ).get();
        if (mfRow && Number(mfRow.cnt) >= 500 && Number.isFinite(mfRow.net_yi)) {
          breadth.main_net_inflow_yi = roundN(Number(mfRow.net_yi), 2);
        }
        if (breadth.prev_zt_pct === null) {
          const pztRow = db.prepare(
            `SELECT change_pct FROM boards WHERE name = '昨日涨停' AND change_pct IS NOT NULL LIMIT 1`
          ).get();
          if (pztRow && Number.isFinite(pztRow.change_pct)) {
            breadth.prev_zt_pct = roundN(Number(pztRow.change_pct), 2);
            breadth.prev_zt_text = `${breadth.prev_zt_pct >= 0 ? '+' : ''}${breadth.prev_zt_pct.toFixed(2)}%`;
          }
        }
      }
    } catch { /* optional local DB */ }
  }

  if (!gotEmotion || breadth.up + breadth.down === 0 || breadth.avg_rise_pct === null) {
    try {
      const clsHome = JSON.parse(
        await fetchText('https://x-quote.cls.cn/quote/index/home?app=CailianpressWeb&os=web&sv=7.7.5', {
          timeoutMs: 2400,
          retries: 0,
        })
      );
      const ud = clsHome?.data?.up_down_dis;
      if (ud) {
        if (ud.average_rise != null) {
          breadth.avg_rise_pct = roundN(toNum(ud.average_rise, 0) * 100, 2);
        }
        if (breadth.up + breadth.down === 0 && (toNum(ud.rise_num, 0) + toNum(ud.fall_num, 0) > 0)) {
          breadth.up = Math.round(toNum(ud.rise_num, 0));
          breadth.down = Math.round(toNum(ud.fall_num, 0));
          breadth.flat = Math.round(toNum(ud.flat_num, 0));
          breadth.limit_up = ud.up_num != null ? Math.round(toNum(ud.up_num, 0)) : breadth.limit_up;
          breadth.limit_down = ud.down_num != null ? Math.round(toNum(ud.down_num, 0)) : breadth.limit_down;
          breadth.buckets = buildBreadthBuckets(ud);
        }
      }
    } catch { /* optional */ }
  }

  const rawDate = /^\d{8}$/.test(emQdate)
    ? emQdate
    : (/^\d{8}$/.test(liveIndexTradeDate) ? liveIndexTradeDate : '');
  const tradeDateFmt = rawDate
    ? `${rawDate.slice(0, 4)}-${rawDate.slice(4, 6)}-${rawDate.slice(6, 8)}`
    : '';
  breadth.trade_date = tradeDateFmt;
  breadth.is_closed = Boolean(isMarketClosed);

  // Exact 3-Market (`沪 + 深 + 北`) full-day delta & 60-day moving average turnover
  const turnHist = turnHistRes.status === 'fulfilled' && Array.isArray(turnHistRes.value)
    ? turnHistRes.value
    : [];
  if (turnHist.length >= 2) {
    const hasTodayInHist = tradeDateFmt && turnHist[0].date === tradeDateFmt;
    const effTodayYi = sinaTurnYi > 0
      ? sinaTurnYi
      : hasTodayInHist
        ? turnHist[0].total_yi
        : breadth.turnover_yi;
    const prevDayEntry = hasTodayInHist ? turnHist[1] : turnHist[0];
    const prevDayYi = prevDayEntry?.total_yi || 0;
    if (isMarketClosed && effTodayYi > 0) {
      breadth.turnover_yi = Math.round(effTodayYi);
      breadth.predicted_turnover_yi = Math.round(effTodayYi);
      breadth.preview_turnover_text = `${Math.round(effTodayYi)}亿`;
      if (prevDayYi > 0) {
        const dYiExact = effTodayYi - prevDayYi;
        const dYiRound = Math.round(dYiExact);
        breadth.turnover_delta_yi = dYiRound;
        breadth.turnover_delta_pct = roundN((dYiExact / prevDayYi) * 100, 2);
        breadth.turnover_delta_text = `${dYiRound >= 0 ? '+' : ''}${dYiRound}亿`;
        breadth.preview_delta_text = breadth.turnover_delta_text;
      }
    } else if (!isMarketClosed && breadth.turnover_delta_yi != null && effTodayYi > 0) {
      const sameMinPrev = effTodayYi - breadth.turnover_delta_yi;
      if (sameMinPrev > 20) {
        breadth.turnover_delta_pct = roundN((breadth.turnover_delta_yi / sameMinPrev) * 100, 2);
      }
    }
    const refFullYi = isMarketClosed
      ? effTodayYi
      : (breadth.predicted_turnover_yi || effTodayYi);
    const window60 = hasTodayInHist
      ? [effTodayYi, ...turnHist.slice(1, 60).map((x) => x.total_yi)]
      : refFullYi > 0
        ? [refFullYi, ...turnHist.slice(0, 59).map((x) => x.total_yi)]
        : turnHist.slice(0, 60).map((x) => x.total_yi);
    if (window60.length >= 10) {
      const avg60 = window60.reduce((a, b) => a + b, 0) / window60.length;
      if (avg60 > 0) {
        breadth.avg_60d_turnover_yi = Math.round(avg60);
        if (refFullYi > 0) {
          breadth.avg_60d_delta_pct = roundN(((refFullYi / avg60) - 1) * 100, 2);
        }
      }
    }
  }

  if (breadth.emotion_score === null && breadth.up + breadth.down > 0) {
    const sc = Math.round((breadth.up / Math.max(1, breadth.up + breadth.down + breadth.flat)) * 82);
    breadth.emotion_score = sc;
    breadth.emotion_label = classifyEastmoneyEmotion(sc);
  }

  if (isMarketClosed) {
    breadth.updated_at = tradeDateFmt ? `${tradeDateFmt} 收盘` : '已休市';
  }

  if (breadth.up + breadth.down > 0) {
    if (isMarketClosed && (gotEmFenbu || gotEmotion)) {
      settledBreadthCache = {
        tradeDate: rawDate,
        checkedCalendarDay: todayCompact,
        isHoliday: isHolidayToday,
        cachedAt: Date.now(),
        snapshot: breadth,
      };
    } else if (!isMarketClosed) {
      settledBreadthCache = null;
    }
    lastGoodSet('last_breadth_snapshot', breadth);
    return cacheSet(ckey, breadth);
  }
  const prev = lastGoodGet('last_breadth_snapshot');
  return prev || breadth;
}

async function fetchSectorsAndBreadth(boardKind = 'industry', stateDir = getDefaultStateDir()) {
  const kind = boardKind === 'concept' ? 'concept' : 'industry';
  const ckey = `sectors_breadth:${kind}`;
  const dsKey = `boards:${kind}`;
  const cached = cacheGet(ckey, 6000);
  if (cached) return cached;
  if (isCnPostCloseSettled()) {
    const sqlHit = getCachedDataset(stateDir, dsKey, { maxAgeMs: 15 * 60 * 1000 });
    if (sqlHit?.payload?.sectors?.length && isCnPostCloseSettled('', sqlHit.updated_at)) {
      const hadV2 = sqlHit.payload?.breadth?.universe_v === 2;
      const freshBr = await fetchBreadthSnapshot(stateDir).catch(() => null);
      if (freshBr && freshBr.up + freshBr.down > 0) {
        sqlHit.payload.breadth = freshBr;
        if (!hadV2) {
          putCachedDataset(stateDir, dsKey, sqlHit.payload);
        }
      }
      return cacheSet(ckey, sqlHit.payload);
    }
  }

  let sectors = [];
  let breadth = { up: 0, down: 0, flat: 0, turnover_yi: 0 };
  const fs = kind === 'concept' ? 'm:90+t:3+f:!50' : 'm:90+s:4';
  const pages = kind === 'industry' ? [1, 2] : [1];

  await Promise.all([
    (async () => {
      // Primary: real-time CLS boards (zero Eastmoney push2 WAF drops, live during call auction & open!)
      try {
        sectors = await loadClsBoards(kind);
      } catch { /* fallback below */ }
      if (!sectors.length) {
        try {
          const fields = 'f12,f14,f2,f3,f6,f8,f20,f62,f104,f105,f128,f140,f141,f136';
          const pagePayloads = await Promise.all(
            pages.map((pn) =>
              fetchEmJsonWithMirror(
                `https://push2.eastmoney.com/api/qt/clist/get?pn=${pn}&pz=100&po=1&np=1&ut=bd1d9ddb04089700cf9c27f6f7426281&fltt=2&invt=2&fid=f3&fs=${fs}&fields=${fields}`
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
      }
      if (!sectors.length) {
        try {
          sectors = await loadSinaBoardsFallback(kind);
        } catch { /* ignore */ }
      }
    })(),
    (async () => {
      try {
        breadth = await fetchBreadthSnapshot();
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

  const settledTd = resolveSettledTradeDate(stateDir, 'sh000001');
  if (!sectors.length) {
    const dbBoards = queryBoardsView(stateDir, kind, 100);
    const dbBreadth = getMarketDailySnapshot(stateDir, '', 'breadth')?.summary;
    if (dbBoards.length) {
      return cacheSet(ckey, {
        kind,
        sectors: dbBoards,
        breadth: dbBreadth && (dbBreadth.up + dbBreadth.down > 0) ? dbBreadth : breadth,
        from_local_db: true,
      });
    }
    const stale = lastGoodGet(ckey) || getCachedDataset(stateDir, dsKey)?.payload;
    if (stale?.sectors?.length) return stale;
  }
  const out = { kind, sectors, breadth };
  if (sectors.length) {
    upsertBoardsAndMembers(stateDir, sectors, null, settledTd);
    if (breadth && (breadth.up + breadth.down > 0)) {
      upsertMarketDailySnapshot(stateDir, settledTd, 'breadth', breadth, []);
    }
  }
  return cacheSet(ckey, out);
}

const SCREENER_PRESETS = {
  all_cn: { fs: 'm:0+t:6,m:0+t:80,m:1+t:2,m:1+t:23', fid: 'f3', po: 1, market: 'CN' },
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

function matchesBreadthBucket(r, bucketId) {
  if (!bucketId) return true;
  const pct = toNum(r?.change_pct);
  if (pct === null) return false;
  const sym = String(r?.symbol || '');
  const nm = String(r?.name || '');
  const prev = toNum(r?.prev_close);
  const last = toNum(r?.last);
  const ratio = /^bj/i.test(sym)
    ? 0.30
    : /^(sh68[89]|sz30)/i.test(sym)
      ? 0.20
      : /ST/i.test(nm)
        ? 0.05
        : 0.10;
  const ztPx = prev && prev > 0 ? roundN(prev * (1 + ratio), 2) : null;
  const dtPx = prev && prev > 0 ? roundN(prev * (1 - ratio), 2) : null;
  const isZt =
    (ztPx && last && last >= ztPx - 0.005) ||
    pct >= ratio * 100 - 0.25;
  const isDt =
    (dtPx && last && last <= dtPx + 0.005) ||
    pct <= -(ratio * 100 - 0.25);
  switch (bucketId) {
    case 'zt': return isZt;
    case 'u5p': return pct > 5.0 && !isZt;
    case 'u1_5': return pct >= 1.0 && pct <= 5.0 && !isZt;
    case 'u0_1': return pct > 0.0 && pct < 1.0;
    case 'fl':
    case 'flat': return Math.abs(pct) < 0.005;
    case 'd0_1': return pct < 0.0 && pct > -1.0;
    case 'd1_5': return pct <= -1.0 && pct >= -5.0 && !isDt;
    case 'd5p': return pct < -5.0 && !isDt;
    case 'dt': return isDt;
    case 'gt7': return pct >= 7.0 && !isZt;
    case '5_7':
    case '5to7': return pct >= 5.0 && pct < 7.0 && !isZt;
    case '3_5':
    case '2to5': return pct >= 3.0 && pct < 5.0;
    case '0_3':
    case '0to2': return pct > 0.0 && pct < 3.0;
    case 'n0_3':
    case 'n0to2': return pct < 0.0 && pct > -3.0;
    case 'n3_5':
    case 'n2to5': return pct <= -3.0 && pct > -5.0;
    case 'n5_7':
    case 'n5to7': return pct <= -5.0 && pct > -7.0 && !isDt;
    case 'lt7': return pct <= -7.0 && !isDt;
    default: return true;
  }
}

function synthesizeLocalWarehouseCnRows(stateDir, dailyCached, metaMap) {
  const rows = [];
  for (const d of dailyCached) {
    const sym = String(d?.symbol || '').toLowerCase();
    if (!/^(sh6|sz0|sz3|bj[489])\d{5}$/.test(sym)) continue;
    try {
      const hit = queryOhlcvBars(stateDir, sym, '1D', 'qfq', { limit: 2 });
      const bars = hit?.bars || [];
      if (!bars.length) continue;
      const lastBar = bars[bars.length - 1];
      const prevBar = bars.length >= 2 ? bars[bars.length - 2] : null;
      const last = toNum(lastBar?.close);
      if (!last || last <= 0) continue;
      const prev = toNum(prevBar?.close) ?? toNum(lastBar?.open) ?? last;
      const chg = toNum(lastBar?.change_amt) ?? (prev > 0 ? roundN(last - prev, 2) : 0);
      const pct = toNum(lastBar?.change_pct) ?? (prev > 0 ? roundN(((last - prev) / prev) * 100, 2) : 0);
      const hi = toNum(lastBar?.high, last);
      const lo = toNum(lastBar?.low, last);
      const amt = toNum(lastBar?.amount);
      const vol = toNum(lastBar?.volume);
      const meta = metaMap.get(sym);
      rows.push({
        symbol: sym,
        code: sym.slice(2),
        name: meta?.name || sym,
        market: 'CN',
        industry: meta?.industry || (sym.startsWith('sh68') ? '科创板' : sym.startsWith('sz30') ? '创业板' : sym.startsWith('bj') ? '北交所' : '沪深主板'),
        decimals: 2,
        last,
        prev_close: prev,
        open: toNum(lastBar?.open, last),
        high: hi,
        low: lo,
        change: chg,
        change_pct: pct,
        volume: vol && vol > 0 ? vol : null,
        amount: amt && amt > 0 ? amt : null,
        amount_yi: amt && amt > 0 ? roundN(amt / 1e8, 2) : null,
        turnover_pct: toNum(lastBar?.turnover),
        amplitude_pct: toNum(lastBar?.amplitude) ?? (prev > 0 && hi !== null && lo !== null ? roundN(((hi - lo) / prev) * 100, 2) : null),
        trade_date: String(lastBar?.day || '').slice(0, 10),
      });
    } catch { /* skip corrupt series */ }
  }
  rows.sort((a, b) => (b.change_pct ?? -999) - (a.change_pct ?? -999));
  return rows;
}

async function fetchFullMarketCnScreenerRows(stateDir, { forceNetwork = false, fullWarehouseEnrich = false } = {}) {
  const ckey = 'scr:all_cn_full_v2';
  const settledTd = resolveSettledTradeDate(stateDir, 'sh000001');
  if (!forceNetwork) {
    const hit = cacheGet(ckey, 15000);
    if (Array.isArray(hit) && hit.length >= 1000) return hit;
    // Direct relational `v_security_overview` query (`< 3 ms`, zero 5MB JSON blob parse!)
    if (cnSessionInfo().isPostClose) {
      const sqlView = queryScreenerView(stateDir, { preset: 'all_cn', limit: 5600 });
      if (
        Array.isArray(sqlView?.rows) &&
        sqlView.rows.length >= 3000 &&
        sqlView.trade_date >= settledTd
      ) {
        cacheSet(ckey, sqlView.rows);
        lastGoodSet(ckey, sqlView.rows);
        return sqlView.rows;
      }
    }
  }

  const dailyCached = listCachedDailySymbols(stateDir, { minCount: 1 });
  const hasDailyBarsSet = new Set();
  const symSet = new Set();
  for (const row of dailyCached) {
    const s = String(row?.symbol || '').toLowerCase();
    if (/^(sh6|sz0|sz3|bj[489])\d{5}$/.test(s)) {
      symSet.add(s);
      if (Number(row?.count) >= 4) hasDailyBarsSet.add(s);
    }
  }
  const persistedUni = getCachedDataset(stateDir, 'universe:all_cn', { maxAgeMs: 7 * 86400 * 1000 })?.payload;
  if (Array.isArray(persistedUni)) {
    for (const s of persistedUni) {
      if (/^(sh6|sz0|sz3|bj[489])\d{5}$/.test(s)) symSet.add(s);
    }
  }
  try {
    const db = openMarketDb(stateDir);
    if (db) {
      const dbSyms = db.prepare(
        `SELECT symbol FROM securities WHERE market = 'CN' AND asset_type = 'equity'`
      ).all();
      for (const r of dbSyms) {
        const s = String(r?.symbol || '').toLowerCase();
        if (/^(sh6|sz0|sz3|bj[489])\d{5}$/.test(s)) symSet.add(s);
      }
    }
  } catch { /* optional */ }
  if (symSet.size < 4500) {
    const fetchedUni = await fetchActiveCnUniverseSymbols(5500).catch(() => []);
    for (const s of fetchedUni) {
      if (/^(sh6|sz0|sz3|bj[489])\d{5}$/.test(s)) symSet.add(s);
    }
    if (symSet.size >= 3000) {
      putCachedDataset(stateDir, 'universe:all_cn', [...symSet], { scope: 'universe' });
    }
  }
  const allSyms = [...symSet];
  if (!allSyms.length) return [];

  const metaArr = loadAllSymbolMeta(stateDir) || [];
  const metaMap = new Map(metaArr.map((m) => [String(m.symbol || '').toLowerCase(), m]));
  const chunks = [];
  for (let i = 0; i < allSyms.length; i += 75) {
    chunks.push(allSyms.slice(i, i + 75));
  }
  const flowPromise = getSinaMoneyFlowMap().catch(() => ({}));
  const rows = [];
  let cursor = 0;
  const conc = 18;
  await Promise.all(
    Array.from({ length: Math.min(conc, chunks.length) }, async () => {
      while (cursor < chunks.length) {
        const chunk = chunks[cursor++];
        try {
          const txt = await fetchText(`https://qt.gtimg.cn/q=${chunk.join(',')}`, {
            encoding: 'gb18030',
            timeoutMs: 3600,
            retries: 1,
          });
          for (const rawLine of txt.split(';')) {
            const line = rawLine.trim();
            if (!line.startsWith('v_')) continue;
            const eq = line.indexOf('=');
            if (eq < 0) continue;
            const sym = line.slice(2, eq).trim().toLowerCase();
            const f = line.slice(eq + 1).trim().replace(/^"|"$/g, '').split('~');
            if (f.length < 47) continue;
            const last = toNum(f[3]);
            const prev = toNum(f[4]);
            if (!last || last <= 0) continue;
            const name = String(f[1] || sym).trim();
            const code = String(f[2] || sym.slice(2)).trim();
            const pe = toNum(f[39]);
            const rawPb = toNum(f[46]);
            const pb = rawPb !== null && rawPb !== 0 ? rawPb : null;
            const amtNorm = normalizeProviderAmount(sym, f[37], 'tencent-quote');
            const volNorm = normalizeProviderVolume(sym, f[6], 'tencent-quote');
            const fcapYi = toNum(f[44]);
            const tcapYi = toNum(f[45]);
            const meta = metaMap.get(sym);
            const rec = {
              symbol: sym,
              code,
              name,
              market: 'CN',
              industry: meta?.industry || (sym.startsWith('sh68') ? '科创板' : sym.startsWith('sz30') ? '创业板' : sym.startsWith('bj') ? '北交所' : '沪深主板'),
              decimals: 2,
              last,
              prev_close: prev,
              open: toNum(f[5]),
              high: toNum(f[33]),
              low: toNum(f[34]),
              change: toNum(f[31]) ?? (prev ? roundN(last - prev, 2) : 0),
              change_pct: toNum(f[32]) ?? (prev && prev > 0 ? roundN(((last - prev) / prev) * 100, 2) : 0),
              volume: volNorm > 0 ? volNorm : null,
              amount: amtNorm !== null && amtNorm > 0 ? amtNorm : null,
              amount_yi: amtNorm !== null && amtNorm > 0 ? roundN(amtNorm / 1e8, 2) : null,
              turnover_pct: toNum(f[38]),
              amplitude_pct: toNum(f[43]),
              vol_ratio: toNum(f[49]),
              outer_vol: toNum(f[7]),
              inner_vol: toNum(f[8]),
              avg_price: toNum(f[51]),
              limit_up: toNum(f[47]),
              limit_down: toNum(f[48]),
              speed_pct: 0,
              pe_ttm: pe,
              pe_dyn: toNum(f[52]) ?? pe,
              pe_static: toNum(f[53]),
              pb,
              roe: pe && Math.abs(pe) > 0.05 && pb && pb > 0 ? roundN((pb / pe) * 100, 1) : null,
              float_cap: fcapYi && fcapYi > 0 ? Math.round(fcapYi * 1e8) : null,
              total_cap: tcapYi && tcapYi > 0 ? Math.round(tcapYi * 1e8) : null,
              mcap_yi: tcapYi,
              trade_date: String(f[30] || '').length >= 8
                ? `${String(f[30]).slice(0, 4)}-${String(f[30]).slice(4, 6)}-${String(f[30]).slice(6, 8)}`
                : '',
            };
            // Never execute 5,451 cold synchronous B-tree seeks across 1GB `ohlcv_bars`
            // on an interactive UI click; use warm RAM cache here and enrich visible
            // top rows (or full warehouse during offline `data_sync_run`) after sort!
            if (hasDailyBarsSet.has(sym)) {
              deriveLocalPeriodReturnsAndSpeed(sym, rec, stateDir, { warmOnly: !fullWarehouseEnrich });
            }
            rows.push(rec);
          }
        } catch { /* skip transient chunk error */ }
      }
    })
  );
  const flowMap = await flowPromise;
  for (const r of rows) {
    if (flowMap[r.symbol] != null) {
      r.inflow_wan = flowMap[r.symbol];
      r.main_inflow = Math.round(flowMap[r.symbol] * 1e4);
    } else if (
      r.main_inflow == null &&
      Number.isFinite(r.outer_vol) &&
      Number.isFinite(r.inner_vol) &&
      r.outer_vol + r.inner_vol > 0 &&
      Number.isFinite(r.amount) &&
      r.amount > 0
    ) {
      const ratio = (r.outer_vol - r.inner_vol) / (r.outer_vol + r.inner_vol);
      r.main_inflow = Math.round(ratio * r.amount * 0.38);
      r.inflow_wan = roundN(r.main_inflow / 1e4, 0);
    }
  }
  rows.sort((a, b) => (b.change_pct ?? -999) - (a.change_pct ?? -999));
  // Enrich top 90 sorted leaders from local `ohlcv_bars` (`~14 ms` total) so visible
  // multi-period columns (`5日%/20日%/年内%`) are populated immediately on first open
  if (!fullWarehouseEnrich && rows.length) {
    const capN = Math.min(90, rows.length);
    for (let i = 0; i < capN; i++) {
      const r = rows[i];
      if (hasDailyBarsSet.has(r.symbol)) {
        deriveLocalPeriodReturnsAndSpeed(r.symbol, r, stateDir, { warmOnly: false });
      }
    }
  }
  if (rows.length >= 200) {
    let dominantTd = '';
    for (let i = 0; i < Math.min(25, rows.length); i++) {
      if (rows[i].trade_date && rows[i].trade_date > dominantTd) {
        dominantTd = rows[i].trade_date;
      }
    }
    upsertSecurityQuotes(stateDir, rows, dominantTd || settledTd);
    cacheSet(ckey, rows);
    lastGoodSet(ckey, rows);
    return rows;
  }
  const sqlFallback = queryScreenerView(stateDir, { preset: 'all_cn', limit: 5600 });
  if (Array.isArray(sqlFallback?.rows) && sqlFallback.rows.length >= 200) {
    return sqlFallback.rows;
  }
  if (dailyCached.length > 0) {
    const synth = synthesizeLocalWarehouseCnRows(stateDir, dailyCached, metaMap);
    if (synth.length > 0) return synth;
  }
  return lastGoodGet(ckey) || [];
}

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
          const rawPb = toNum(f[46]);
          const pb = rawPb !== null && rawPb !== 0 && !isCnFundSym(sym) ? rawPb : null;
          const amtNorm = normalizeProviderAmount(sym, f[37], 'tencent-quote');
          const volNorm = normalizeProviderVolume(sym, f[6], 'tencent-quote');
          const fcapYi = toNum(f[44]);
          const tcapYi = toNum(f[45]);
          out[sym] = {
            last: toNum(f[3]),
            prev_close: toNum(f[4]),
            open: toNum(f[5]),
            high: toNum(f[33]),
            low: toNum(f[34]),
            change: toNum(f[31]),
            change_pct: toNum(f[32]),
            volume: volNorm > 0 ? volNorm : null,
            amount: amtNorm !== null && amtNorm > 0 ? amtNorm : null,
            amount_yi: amtNorm !== null && amtNorm > 0 ? roundN(amtNorm / 1e8, 2) : null,
            turnover_pct: toNum(f[38]),
            amplitude_pct: toNum(f[43]),
            pe_ttm: pe,
            pe_dyn: pe,
            float_cap: fcapYi && fcapYi > 0 ? Math.round(fcapYi * 1e8) : null,
            total_cap: tcapYi && tcapYi > 0 ? Math.round(tcapYi * 1e8) : null,
            mcap_yi: tcapYi,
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
    marketTag === 'CN' || marketTag === 'ETF'
      ? await Promise.all([
          fetchTencentCnQuotesMap(syms),
          marketTag === 'CN' ? getSinaMoneyFlowMap() : Promise.resolve({}),
        ])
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
      const nmcYi = toNum(it.nmc) ? roundN(toNum(it.nmc, 0) / 1e4, 1) : null;
      const roe =
        tc.roe ?? (pe && pe > 0 && pb && pb > 0 ? roundN((pb / pe) * 100, 1) : null);
      const amt = tc.amount ?? (toNum(it.amount) > 0 ? toNum(it.amount) : null);
      const vol =
        tc.volume ??
        (toNum(it.volume) > 0 ? normalizeProviderVolume(sym, it.volume, 'sina-quote') : null);
      return {
        symbol: sym,
        code: String(it.code || sym.replace(/^[a-z]+/i, '')),
        name: String(it.name || sym),
        market: marketTag,
        industry: industryLabel,
        last,
        prev_close: tc.prev_close ?? (toNum(it.settlement) > 0 ? toNum(it.settlement) : null),
        open: tc.open ?? (toNum(it.open) > 0 ? toNum(it.open) : null),
        high: tc.high ?? (toNum(it.high) > 0 ? toNum(it.high) : null),
        low: tc.low ?? (toNum(it.low) > 0 ? toNum(it.low) : null),
        change_pct: tc.change_pct ?? roundN(toNum(it.changepercent, 0), 2),
        change: tc.change ?? roundN(toNum(it.pricechange, 0), 3),
        volume: vol,
        amount: amt,
        amount_yi: amt ? roundN(amt / 1e8, 2) : null,
        amplitude_pct: tc.amplitude_pct ?? null,
        turnover_pct: tc.turnover_pct ?? roundN(toNum(it.turnoverratio), 2),
        vol_ratio: tc.vol_ratio ?? null,
        inflow_wan: flowMap[sym] ?? null,
        float_cap: tc.float_cap ?? (nmcYi && nmcYi > 0 ? Math.round(nmcYi * 1e8) : null),
        total_cap: tc.total_cap ?? (mcapYi && mcapYi > 0 ? Math.round(mcapYi * 1e8) : null),
        mcap_yi: mcapYi,
        pe_ttm: pe,
        pe_dyn: pe,
        pb,
        roe,
        ytd_pct: null,
      };
    })
    .filter(Boolean);
}

async function fetchEmDatacenterBoardStocks(boardCode = '', boardName = '') {
  const rawCode = String(boardCode || '').trim();
  const cleanNm = cleanBoardName(boardName);
  const INDEX_RAW_ALIAS = {
    沪深300: 'HS300_',
    中证500: 'ZZ500_',
    上证50: '上证50_',
    上证180: '上证180_',
    上证380: '上证380_',
    深成500: '深成500_',
    央视50: '央视50_',
  };
  const filters = [];
  const f10Match = rawCode.match(/^f10:(\d+)$/i);
  if (f10Match) {
    filters.push(`(BOARD_CODE="${f10Match[1]}")`);
  } else if (/^BK\d+$/i.test(rawCode)) {
    const bkNorm = `BK${rawCode.slice(2).padStart(4, '0')}`.toUpperCase();
    filters.push(`(NEW_BOARD_CODE="${bkNorm}")`);
  }
  if (cleanNm) {
    if (INDEX_RAW_ALIAS[cleanNm]) {
      filters.push(`(BOARD_NAME="${INDEX_RAW_ALIAS[cleanNm]}")`);
    }
    filters.push(`(BOARD_NAME="${cleanNm}")`);
    if (!cleanNm.endsWith('_')) {
      filters.push(`(BOARD_NAME="${cleanNm}_")`);
    }
  }
  if (!filters.length) return [];

  let items = [];
  let matchedBoardLabel = cleanNm;
  for (const flt of filters) {
    try {
      const u = `https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_F10_CORETHEME_BOARDTYPE&columns=SECURITY_CODE,SECUCODE,SECURITY_NAME_ABBR,BOARD_NAME,BOARD_CODE,NEW_BOARD_CODE&filter=${encodeURIComponent(flt)}&pageNumber=1&pageSize=180`;
      const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 4200 }));
      const rows = j?.result?.data;
      if (Array.isArray(rows) && rows.length > 0) {
        items = rows;
        if (!matchedBoardLabel && rows[0]?.BOARD_NAME) {
          matchedBoardLabel = cleanBoardName(rows[0].BOARD_NAME);
        }
        break;
      }
    } catch { /* try next filter */ }
  }
  if (!items.length) return [];

  const seen = new Set();
  const candidates = [];
  for (const r of items) {
    const sc = String(r.SECUCODE || '').trim().toUpperCase();
    const code6 = String(r.SECURITY_CODE || sc.split('.')[0] || '').trim();
    if (!/^\d{6}$/.test(code6)) continue;
    const sym = sc.endsWith('.SH')
      ? `sh${code6}`
      : sc.endsWith('.BJ')
        ? `bj${code6}`
        : sc.endsWith('.SZ')
          ? `sz${code6}`
          : /^(6|5)/.test(code6)
            ? `sh${code6}`
            : /^(920|8[378]|43)/.test(code6)
              ? `bj${code6}`
              : `sz${code6}`;
    if (seen.has(sym)) continue;
    seen.add(sym);
    candidates.push({
      sym,
      code: code6,
      name: String(r.SECURITY_NAME_ABBR || sym),
    });
  }
  if (!candidates.length) return [];

  const chunks = [];
  for (let i = 0; i < candidates.length; i += 75) {
    chunks.push(candidates.slice(i, i + 75).map((c) => c.sym));
  }
  const [quoteMaps, flowMap] = await Promise.all([
    Promise.all(chunks.map((ch) => fetchTencentCnQuotesMap(ch).catch(() => ({})))),
    fetchText(
      'https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/MoneyFlow.ssl_bkzj_ssggzj?page=1&num=120&sort=netamount&asc=0&bankuai=&shichang=',
      { headers: SINA_HEADERS, timeoutMs: 2600 }
    )
      .then((t) => {
        const arr = JSON.parse(t);
        const m = {};
        for (const it of Array.isArray(arr) ? arr : []) {
          const s = normalizeSync(it.symbol);
          if (s && toNum(it.netamount) !== null) {
            m[s] = roundN(toNum(it.netamount, 0) / 1e4, 0);
          }
        }
        return m;
      })
      .catch(() => ({})),
  ]);
  const tcMap = Object.assign({}, ...quoteMaps);
  const out = candidates
    .map((c) => {
      const tc = tcMap[c.sym] || {};
      const last = tc.last ?? null;
      if (!last || last <= 0) return null;
      const pe = tc.pe_ttm ?? null;
      const pb = tc.pb ?? null;
      const roe =
        tc.roe ?? (pe && pe > 0 && pb && pb > 0 ? roundN((pb / pe) * 100, 1) : null);
      return {
        symbol: c.sym,
        code: c.code,
        name: tc.name || c.name,
        market: 'CN',
        industry: matchedBoardLabel || '板块成分',
        last,
        change_pct: tc.change_pct ?? 0,
        change: tc.change ?? 0,
        amount_yi: tc.amount_yi ?? null,
        turnover_pct: tc.turnover_pct ?? null,
        vol_ratio: tc.vol_ratio ?? null,
        inflow_wan: flowMap[c.sym] ?? null,
        mcap_yi: tc.mcap_yi ?? null,
        pe_ttm: pe,
        pb,
        roe,
        ytd_pct: null,
      };
    })
    .filter(Boolean);
  out.sort((a, b) => (b.change_pct ?? -999) - (a.change_pct ?? -999));
  return out;
}

async function fetchSinaScreenerFallback(presetKey, boardCode = '', boardName = '') {
  if (boardCode || boardName) {
    const dcRows = await fetchEmDatacenterBoardStocks(boardCode, boardName);
    if (dcRows.length > 0) return dcRows;
    const sinaNode = await resolveSinaBoardNode(boardCode, boardName);
    if (sinaNode) {
      const lbl = boardName || sinaBoardNameByCode.get(sinaNode) || '板块成分';
      return await fetchSinaMarketCenterRows(sinaNode, 'changepercent', 80, lbl, 'CN');
    }
    // Never fall through to an unrelated default market preset when a specific board was requested!
    return [];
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
            industry: '',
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
      return await fetchSinaMarketCenterRows('hs_a', 'changepercent', 80, '', 'CN');
    case 'cn_active':
      return await fetchSinaMarketCenterRows('hs_a', 'amount', 80, '', 'CN');
    case 'cn_value':
      return await fetchSinaMarketCenterRows('hs_a', 'mktcap', 100, '', 'CN');
    case 'cn_kcb':
      return await fetchSinaMarketCenterRows('kcb', 'amount', 80, '', 'CN');
    case 'cn_cyb':
      return await fetchSinaMarketCenterRows('cyb', 'amount', 80, '', 'CN');
    case 'etf_core': {
      const rows = await fetchSinaMarketCenterRows('etf_hq_fund', 'amount', 120, '', 'ETF');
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
            industry: '',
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

async function fetchConvertibleBondScreener(stateDir, { forceNetwork = false } = {}) {
  const effStateDir = stateDir || getDefaultStateDir();
  const wlSet = new Set(loadWatchlist(effStateDir));
  const settledCnTd = resolveSettledTradeDate(effStateDir, 'sh000001');
  if (!forceNetwork && cnSessionInfo().isPostClose) {
    const localCb = queryConvertibleBondsView(effStateDir, 80);
    if (
      localCb.length >= 15 &&
      localCb.some((r) => String(r.trade_date || '') >= settledCnTd)
    ) {
      const mapped = localCb.map((r) => {
        const sname = String(r.underlying_name || '');
        const spct = toNum(r.underlying_change_pct);
        return {
          symbol: r.symbol,
          code: r.code || String(r.symbol || '').replace(/^(sh|sz|bj)/i, ''),
          name: r.name || r.symbol,
          market: 'CBOND',
          decimals: r.decimals ?? 3,
          trade_date: r.trade_date || settledCnTd,
          industry: sname
            ? `${sname}${spct !== null ? ` (${spct >= 0 ? '+' : ''}${roundN(spct, 1)}%)` : ''}`
            : '可转债',
          stock_symbol: r.underlying_symbol || '',
          stock_name: sname || '—',
          stock_chg_pct: spct,
          transfer_price: toNum(r.transfer_price),
          conv_value: toNum(r.conv_value),
          premium_pct: toNum(r.premium_pct),
          double_low: toNum(r.double_low),
          rating: r.rating || '—',
          last: toNum(r.last, 0),
          change_pct: toNum(r.change_pct, 0),
          change: toNum(r.change_amt, 0),
          amount_yi: toNum(r.amount_yi),
          mcap_yi: toNum(r.conv_value),
          pe_ttm: toNum(r.premium_pct),
          pb: toNum(r.double_low),
          roe: spct,
          in_watchlist: wlSet.has(r.symbol),
        };
      });
      return {
        preset: 'cbond',
        board_code: null,
        board_name: null,
        total: mapped.length,
        from_local_view: true,
        rows: mapped,
      };
    }
  }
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
  if (rows.length) {
    try {
      const underQuotes = Object.values(sqMap).filter((q) => q?.symbol && toNum(q.last, 0) > 0);
      if (underQuotes.length) {
        upsertSecurityQuotes(effStateDir, underQuotes, settledCnTd);
      }
      upsertSecurityQuotes(
        effStateDir,
        rows.map((r) => ({
          symbol: r.symbol,
          code: r.code,
          name: r.name,
          market: 'CN',
          asset_type: 'bond',
          decimals: 3,
          trade_date: settledCnTd,
          last: r.last,
          change_pct: r.change_pct,
          change: r.change,
          amount: Number.isFinite(r.amount_yi) ? Math.round(r.amount_yi * 1e8) : 0,
        })),
        settledCnTd
      );
      upsertConvertibleBonds(effStateDir, rows);
    } catch { /* best-effort relational write-through */ }
  }
  return {
    preset: 'cbond',
    board_code: null,
    board_name: null,
    total: rows.length,
    rows: rows.slice(0, 80),
  };
}

async function finalizeScreenerRowsTongdaxin(rawRows, wlSet) {
  if (!Array.isArray(rawRows) || !rawRows.length) return [];
  const rows = rawRows.map((r) => ({ ...r }));
  // Pull base live quote for any HK/US/fallback row still missing intraday OHLC
  const needQuoteSyms = [];
  for (const r of rows) {
    if (
      r.symbol &&
      (r.open == null || r.high == null || r.low == null || r.prev_close == null) &&
      (r.symbol.startsWith('hk') || r.symbol.startsWith('yh_'))
    ) {
      needQuoteSyms.push(r.symbol);
    }
  }
  if (needQuoteSyms.length) {
    const qmap = await fetchQuotesMap(needQuoteSyms).catch(() => ({}));
    for (const r of rows) {
      const q = qmap[r.symbol];
      if (!q) continue;
      if (r.prev_close == null && q.prev_close != null) r.prev_close = q.prev_close;
      if (r.open == null && q.open != null) r.open = q.open;
      if (r.high == null && q.high != null) r.high = q.high;
      if (r.low == null && q.low != null) r.low = q.low;
      if (r.volume == null && q.volume != null) r.volume = q.volume;
      if (r.amount == null && q.amount != null) r.amount = q.amount;
      if (r.pe_ttm == null && (q.pe_dyn ?? q.pe) != null) r.pe_ttm = q.pe_dyn ?? q.pe;
      if (r.mcap_yi == null && q.mcap_yi != null) r.mcap_yi = q.mcap_yi;
      if (r.total_cap == null && q.total_cap != null) r.total_cap = q.total_cap;
      if (r.speed_pct == null && q.speed_pct != null) r.speed_pct = q.speed_pct;
      if (r.chg_5d == null && q.chg_5d != null) r.chg_5d = q.chg_5d;
      if (r.ytd_pct == null && q.chg_ytd != null) r.ytd_pct = q.chg_ytd;
      if ((!r.industry || /^(?:—|CN|HK|US|ETF)$/.test(r.industry)) && q.industry) {
        r.industry = q.industry;
      }
    }
  }

  // Run shared Tongdaxin batch enrichment (`qt.gtimg.cn` + `s_pk` + `datacenter-web` industry + SQLite 5d/YTD/speed)
  const bySym = {};
  const syms = [];
  for (const r of rows) {
    if (!r.symbol) continue;
    // Clear placeholder industry tag (`CN`/`ETF`) before enrichment so real sector fills in
    if (/^(?:CN|HK|US|ETF)$/.test(String(r.industry || '').trim())) {
      r._fallbackIndustry = r.industry;
      r.industry = '';
    }
    bySym[r.symbol] = r;
    syms.push(r.symbol);
  }
  await enrichBatchQuoteMetrics(bySym, syms);

  for (const r of rows) {
    const sym = r.symbol || '';
    r.decimals = r.decimals ?? (isCnFundSym(sym) ? 3 : sym.startsWith('hk') ? 3 : 2);
    if (r.amount == null && Number.isFinite(r.amount_yi) && r.amount_yi > 0) {
      r.amount = Math.round(r.amount_yi * 1e8);
    }
    if (r.amount_yi == null && Number.isFinite(r.amount) && r.amount > 0) {
      r.amount_yi = roundN(r.amount / 1e8, 2);
    }
    if (r.main_inflow == null && Number.isFinite(r.inflow_wan)) {
      r.main_inflow = Math.round(r.inflow_wan * 1e4);
    }
    if (r.inflow_wan == null && Number.isFinite(r.main_inflow)) {
      r.inflow_wan = roundN(r.main_inflow / 1e4, 0);
    }
    if (r.total_cap == null && Number.isFinite(r.mcap_yi) && r.mcap_yi > 0) {
      r.total_cap = Math.round(r.mcap_yi * 1e8);
    }
    if (r.mcap_yi == null && Number.isFinite(r.total_cap) && r.total_cap > 0) {
      r.mcap_yi = roundN(r.total_cap / 1e8, 1);
    }
    if (r.pe_ttm == null && Number.isFinite(r.pe_dyn)) r.pe_ttm = r.pe_dyn;
    if (r.pe_dyn == null && Number.isFinite(r.pe_ttm)) r.pe_dyn = r.pe_ttm;
    if (r.roe == null && Number.isFinite(r.pe_ttm) && r.pe_ttm > 0 && Number.isFinite(r.pb) && r.pb > 0) {
      r.roe = roundN((r.pb / r.pe_ttm) * 100, 1);
    }
    if (r.ytd_pct == null && Number.isFinite(r.chg_ytd)) r.ytd_pct = r.chg_ytd;
    if (r.chg_ytd == null && Number.isFinite(r.ytd_pct)) r.chg_ytd = r.ytd_pct;
    if (
      r.amplitude_pct == null &&
      Number.isFinite(r.high) &&
      Number.isFinite(r.low) &&
      Number.isFinite(r.prev_close) &&
      r.prev_close > 0 &&
      r.high >= r.low
    ) {
      r.amplitude_pct = roundN(((r.high - r.low) / r.prev_close) * 100, 2);
    }
    if (!r.industry) r.industry = r._fallbackIndustry || '—';
    delete r._fallbackIndustry;
    if (wlSet) r.in_watchlist = wlSet.has(sym);
  }
  return rows;
}

async function fetchTechnicalPatternScreener(stateDir, presetKey, params = {}) {
  const effStateDir = stateDir || getDefaultStateDir();
  const mcapF = String(params.mcap || 'all');
  const peF = String(params.pe || 'all');
  const chgF = String(params.chg || 'all');
  const turnF = String(params.turn || 'all');
  const patDsKey = `scr3:${presetKey}:::$(mcapF):$(peF):$(chgF):$(turnF)`
    .replace('$(mcapF)', mcapF)
    .replace('$(peF)', peF)
    .replace('$(chgF)', chgF)
    .replace('$(turnF)', turnF);
  if (!params.force_network) {
    const sqlPat = getCachedDataset(effStateDir, patDsKey);
    if (Array.isArray(sqlPat?.payload?.rows) && sqlPat.payload.rows.length > 0) {
      const ageMs = Date.now() - (Number(sqlPat.updated_at) || 0);
      if (ageMs < 15000 || isCnPostCloseSettled(sqlPat.trade_date, sqlPat.updated_at)) {
        return sqlPat.payload;
      }
    }
  }
  const wl = loadWatchlist(effStateDir);
  if (!params.force_network && cnSessionInfo().isPostClose) {
    const sqlPatView = queryPatternScreenerView(effStateDir, presetKey, {
      mcap: mcapF,
      pe: peF,
      chg: chgF,
      turn: turnF,
      limit: 65,
    });
    if (sqlPatView && sqlPatView.scanned_count >= 100) {
      const wlFastSet = new Set(wl);
      const fastRows = (sqlPatView.rows || []).map((r) => ({
        ...r,
        in_watchlist: wlFastSet.has(r.symbol),
      }));
      return {
        preset: presetKey,
        pattern_mode: true,
        pattern_title: PATTERN_PRESETS[presetKey]?.label || '形态选股',
        scanned_count: sqlPatView.scanned_count,
        strict_count: sqlPatView.strict_count,
        board_code: null,
        board_name: null,
        total: fastRows.length,
        from_local_view: true,
        rows: fastRows,
      };
    }
  }
  const holdings = loadRealHoldingsRaw(effStateDir).map((h) => normalizeSync(h?.symbol)).filter(Boolean);
  let cachedList = listCachedDailySymbols(effStateDir, { minCount: 40 });

  // Zero-friction bootstrap: if local SQLite has < 24 equities with >= 40 daily bars,
  // warm up top 36 active A-shares + user's watchlist into `ohlcv_bars` on the spot!
  const cnCachedCount = cachedList.filter(
    (x) => /^(sh6|sz0|sz3|bj[489])\d{5}$/i.test(x.symbol)
  ).length;
  if (cnCachedCount < 24) {
    const seedTargets = [
      ...new Set([
        ...wl.filter((s) => /^(sh|sz|bj)\d{6}$/i.test(s) && !/^(sh000|sz399|bj899)/i.test(s)),
        ...holdings.filter((s) => /^(sh|sz|bj)\d{6}$/i.test(s)),
        ...(await fetchActiveCnUniverseSymbols(36).catch(() => [])),
      ]),
    ].slice(0, 40);
    let idx = 0;
    await Promise.all(
      Array.from({ length: Math.min(6, Math.max(1, seedTargets.length)) }, async () => {
        while (idx < seedTargets.length) {
          const sym = seedTargets[idx++];
          try {
            await fetchKline(sym, {
              period: '1D',
              days: 140,
              adj: 'qfq',
              include_f5: false,
              state_dir: effStateDir,
              background: true,
            });
          } catch { /* best-effort seed */ }
        }
      })
    );
    cachedList = listCachedDailySymbols(effStateDir, { minCount: 40 });
  }

  const metaNameMap = new Map(
    (loadAllSymbolMeta(effStateDir) || []).map((m) => [m.symbol, m.name])
  );
  const wlSet = new Set(wl);
  // Compute freshness floor (10 calendar days before newest cached daily bar)
  // so stale multi-week-old cached symbols without recent bars never produce ghost signals.
  let maxLastDay = '';
  for (const it of cachedList) {
    const ld = String(it?.last_day || '');
    if (ld > maxLastDay) maxLastDay = ld;
  }
  let minFreshDay = '';
  if (/^\d{4}-\d{2}-\d{2}$/.test(maxLastDay)) {
    const d0 = new Date(`${maxLastDay}T00:00:00Z`);
    d0.setUTCDate(d0.getUTCDate() - 10);
    minFreshDay = d0.toISOString().slice(0, 10);
  }

  const candidateBarsMap = new Map();
  const prelimHits = [];
  let scannedCount = 0;

  for (const item of cachedList) {
    const sym = item.symbol;
    if (/^(sh000|sz399|bj899|fx_|hf_|nf_|yh_\^)/i.test(sym)) continue;
    if (minFreshDay && item.last_day && String(item.last_day) < minFreshDay) continue;
    const series = queryOhlcvBars(effStateDir, sym, '1D', 'qfq', { limit: 130 });
    if (!series?.bars || series.bars.length < 40) continue;
    scannedCount += 1;
    const ev = evaluateTechnicalPattern(series.bars, presetKey, { allowNear: true });
    if (!ev) continue;
    candidateBarsMap.set(sym, series.bars);
    prelimHits.push({ symbol: sym, ...ev });
  }

  prelimHits.sort((a, b) => (b.matched ? 1 : 0) - (a.matched ? 1 : 0) || b.score - a.score);
  const preCandidates = prelimHits.slice(0, 75);
  const qmap = preCandidates.length
    ? await fetchQuotesMap(preCandidates.map((x) => x.symbol)).catch(() => ({}))
    : {};

  // Re-verify against today's live quote candle so `最新价 / 涨跌幅 / 突破颈线` are 100% consistent!
  const strictHits = [];
  const nearHits = [];
  for (const pre of preCandidates) {
    const sym = pre.symbol;
    const baseBars = candidateBarsMap.get(sym);
    if (!baseBars?.length) continue;
    const q = qmap[sym];
    let evalBars = baseBars;
    if (q && toNum(q.last) > 0) {
      const lastB = baseBars[baseBars.length - 1];
      const lastDay = String(lastB?.day || '');
      const qtd = String(q.trade_date || '');
      const liveCandle = {
        day: qtd || lastDay,
        open: toNum(q.open) ?? toNum(q.last),
        high: Math.max(toNum(q.high) ?? toNum(q.last), toNum(q.last)),
        low: Math.min(toNum(q.low) ?? toNum(q.last), toNum(q.last)),
        close: toNum(q.last),
        volume: toNum(q.volume) > 0 ? toNum(q.volume) : toNum(lastB?.volume, 0),
        change_pct: toNum(q.change_pct),
      };
      if (qtd && qtd > lastDay) {
        evalBars = [...baseBars, liveCandle];
      } else {
        evalBars = [...baseBars.slice(0, -1), { ...lastB, ...liveCandle, day: lastDay }];
      }
    }
    const ev = evaluateTechnicalPattern(evalBars, presetKey, { allowNear: true });
    if (!ev) continue;
    const finB = evalBars[evalBars.length - 1];
    const rec = {
      symbol: sym,
      last_bar_close: toNum(finB?.close),
      last_bar_chg: toNum(finB?.change_pct, 0),
      ...ev,
    };
    if (ev.matched) strictHits.push(rec);
    else if (ev.near) nearHits.push(rec);
  }

  strictHits.sort((a, b) => b.score - a.score || (b.vol_mult || 0) - (a.vol_mult || 0));
  nearHits.sort((a, b) => b.score - a.score || (b.vol_mult || 0) - (a.vol_mult || 0));
  const combined =
    strictHits.length >= 6
      ? strictHits.slice(0, 65)
      : [...strictHits, ...nearHits.slice(0, Math.max(0, 20 - strictHits.length))].slice(0, 65);

  const mcapFilter = String(params.mcap || 'all');
  const peFilter = String(params.pe || 'all');
  const chgFilter = String(params.chg || 'all');
  const turnFilter = String(params.turn || 'all');

  const rows = [];
  for (const hit of combined) {
    const sym = hit.symbol;
    const q = qmap[sym] || {};
    const last = toNum(q.last) ?? hit.last_bar_close;
    if (!(last > 0)) continue;
    const pct = toNum(q.change_pct) ?? hit.last_bar_chg ?? 0;
    const mcapYi = q.total_cap ? roundN(toNum(q.total_cap, 0) / 1e8, 1) : toNum(q.mcap_yi);
    const pe = toNum(q.pe_dyn) ?? toNum(q.pe);
    const turn = toNum(q.turnover_pct);
    if (mcapFilter === 'mid' && (mcapYi === null || mcapYi < 100 || mcapYi > 500)) continue;
    if (mcapFilter === 'large' && (mcapYi === null || mcapYi < 500)) continue;
    if (mcapFilter === 'mega' && (mcapYi === null || mcapYi < 1000)) continue;
    if (peFilter === 'low' && (pe === null || pe <= 0 || pe > 20)) continue;
    if (peFilter === 'mid' && (pe === null || pe <= 20 || pe > 45)) continue;
    if (chgFilter === 'strong' && pct <= 3.0) continue;
    if (chgFilter === 'up' && pct <= 0) continue;
    if (chgFilter === 'down' && pct >= 0) continue;
    if (turnFilter === 'active' && (turn === null || turn <= 3.0)) continue;
    if (turnFilter === 'hot' && (turn === null || turn <= 8.0)) continue;

    rows.push({
      symbol: sym,
      code: sym.replace(/^(sh|sz|bj|hk|yh_)/i, ''),
      name: String(q.name || metaNameMap.get(sym) || sym),
      market: q.market || marketTagOf(sym),
      decimals: q.decimals ?? (isCnFundSym(sym) ? 3 : 2),
      industry: q.industry || '—',
      last,
      prev_close: toNum(q.prev_close),
      open: toNum(q.open),
      high: toNum(q.high),
      low: toNum(q.low),
      change_pct: roundN(pct, 2),
      change: toNum(q.change, 0),
      speed_pct: toNum(q.speed_pct),
      volume: toNum(q.volume),
      amount: toNum(q.amount),
      amount_yi: q.amount ? roundN(toNum(q.amount, 0) / 1e8, 2) : null,
      amplitude_pct: toNum(q.amplitude_pct),
      turnover_pct: turn,
      vol_ratio: toNum(q.vol_ratio) ?? hit.vol_mult,
      main_inflow: toNum(q.main_inflow),
      inflow_wan: q.main_inflow != null ? roundN(toNum(q.main_inflow, 0) / 1e4, 0) : null,
      float_cap: toNum(q.float_cap),
      total_cap: toNum(q.total_cap),
      mcap_yi: mcapYi,
      pe_ttm: pe,
      pe_dyn: pe,
      pb: toNum(q.pb),
      roe: toNum(q.roe),
      chg_5d: toNum(q.chg_5d),
      chg_ytd: toNum(q.chg_ytd),
      ytd_pct: toNum(q.chg_ytd),
      pattern_id: presetKey,
      pattern_label: hit.pattern_label,
      pattern_matched: Boolean(hit.matched),
      score: hit.score,
      breakout_level: hit.breakout_level,
      stop_level: hit.stop_level,
      vol_mult: hit.vol_mult,
      pos_60d_pct: hit.pos_60d_pct,
      box_amp_pct: hit.box_amp_pct,
      summary: hit.summary,
      in_watchlist: wlSet.has(sym),
    });
  }

  const enrichedRows = await finalizeScreenerRowsTongdaxin(rows, wlSet);
  const patOut = {
    preset: presetKey,
    pattern_mode: true,
    pattern_title: PATTERN_PRESETS[presetKey]?.label || '形态选股',
    scanned_count: scannedCount,
    strict_count: strictHits.length,
    board_code: null,
    board_name: null,
    total: enrichedRows.length,
    rows: enrichedRows,
  };
  return patOut;
}

async function fetchScreener(stateDir, params = {}) {
  const effStateDir = stateDir || getDefaultStateDir();
  const presetKey = typeof params.preset === 'string' ? params.preset : 'cn_inflow';
  if (presetKey.startsWith('pat_') && !params.board_code && !params.board_name) {
    return await fetchTechnicalPatternScreener(effStateDir, presetKey, params);
  }
  if (presetKey === 'cbond' && !params.board_code && !params.board_name) {
    const ckey = 'scr:cbond_double_low';
    const hit = !params.force_network ? cacheGet(ckey, 15000) : null;
    if (hit) return hit;
    try {
      const cbOut = await fetchConvertibleBondScreener(effStateDir, {
        forceNetwork: Boolean(params.force_network),
      });
      return cacheSet(ckey, cbOut);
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
  const pctBucket = typeof params.pct_bucket === 'string' ? params.pct_bucket.trim() : '';
  const isFullAllCn = (presetKey === 'all_cn' || Boolean(pctBucket)) && !boardCode && !boardName;
  const minPe = toNum(params.min_pe);
  const maxPe = toNum(params.max_pe);
  const minPb = toNum(params.min_pb);
  const maxPb = toNum(params.max_pb);
  const minRoe = toNum(params.min_roe);
  const minMcap = toNum(params.min_mcap);
  const maxMcap = toNum(params.max_mcap);
  const minChg = toNum(params.min_chg);
  const maxChg = toNum(params.max_chg);
  const minTurn = toNum(params.min_turn);
  const maxTurn = toNum(params.max_turn);
  const minInflowWan = toNum(params.min_inflow_wan);
  const sortBy = typeof params.sort_by === 'string' ? params.sort_by.trim() : '';
  const kwList = Array.isArray(params.keywords)
    ? params.keywords.map((s) => String(s || '').trim()).filter(Boolean)
    : typeof params.keywords === 'string' && params.keywords.trim()
      ? params.keywords.trim().split(/[\s,，、|/]+/).filter(Boolean)
      : [];
  const hasQuantFilters =
    minPe !== null || maxPe !== null || minPb !== null || maxPb !== null ||
    minRoe !== null || minMcap !== null || maxMcap !== null ||
    minChg !== null || maxChg !== null || minTurn !== null || maxTurn !== null ||
    minInflowWan !== null || kwList.length > 0;

  const isBkBoard = Boolean(boardCode && /^BK\d+$/i.test(boardCode));
  const isF10Board = Boolean(boardCode && /^f10:\d+$/i.test(boardCode));
  const isSinaBoard = Boolean(boardCode && /^(new_|gn_|sw_)/i.test(boardCode));
  const isClsBoard = /^cls\d+$/i.test(boardCode);
  const wantSpecificBoard = Boolean(boardCode || boardName);
  let fromBoardEndpoint = isBkBoard || isF10Board || isSinaBoard || isClsBoard;
  const baseCfg = isBkBoard
    ? { fs: `b:${boardCode}+f:!50`, fid: 'f3', po: 1, market: 'CN' }
    : SCREENER_PRESETS[presetKey] || SCREENER_PRESETS.cn_inflow;
  const sortFidMap = {
    roe: 'f37',
    inflow: 'f62',
    change_pct: 'f3',
    turnover: 'f8',
    amount: 'f6',
    mcap: 'f20',
  };
  const effFid =
    hasQuantFilters && baseCfg.market === 'CN'
      ? sortFidMap[sortBy] ||
        (minRoe !== null ? 'f37' : minInflowWan !== null ? 'f62' : maxPe !== null || maxPb !== null ? 'f37' : baseCfg.fid)
      : baseCfg.fid;
  const cfg = { ...baseCfg, fid: effFid };
  const pz = hasQuantFilters
    ? 250
    : presetKey === 'cn_value' || mcapFilter !== 'all' || peFilter !== 'all' || (!boardCode && boardName)
      ? 180
      : 80;
  const multiPage = Boolean(hasQuantFilters && !isBkBoard && cfg.market === 'CN');
  const ckey = isFullAllCn
    ? 'scr3:all_cn_master'
    : `scr3:${boardCode || (boardName ? `bn:${boardName}` : presetKey)}:${cfg.fid}:${pz}:${multiPage ? 2 : 1}`;
  let rawRows = isFullAllCn
    ? await fetchFullMarketCnScreenerRows(effStateDir, {
        forceNetwork: Boolean(params.force_network),
        fullWarehouseEnrich: Boolean(params.full_warehouse_enrich),
      })
    : cacheGet(ckey, 10000);
  // Direct `< 2 ms` relational `v_security_overview` + `board_members` fast path when post-close settled!
  const settledCnTd = resolveSettledTradeDate(effStateDir, 'sh000001');
  if (
    !rawRows &&
    !params.force_network &&
    (cfg.market === 'CN' || cfg.market === 'ETF' || cfg.market === 'HK' || cfg.market === 'US') &&
    cnSessionInfo().isPostClose
  ) {
    if (wantSpecificBoard) {
      const bRows = queryBoardConstituentsView(effStateDir, boardCode, boardName, 200);
      if (bRows.length >= 5 && bRows[0]?.trade_date >= settledCnTd) {
        rawRows = bRows;
        fromBoardEndpoint = true;
      }
    } else {
      const vSort =
        sortBy === 'roe'
          ? 'roe'
          : sortBy === 'inflow' || presetKey === 'cn_inflow'
            ? 'inflow_wan'
            : sortBy === 'amount' || presetKey === 'cn_active' || presetKey === 'cn_kcb' || presetKey === 'cn_cyb' || presetKey === 'etf_core' || presetKey === 'hk_hot'
              ? 'amount_yi'
              : sortBy === 'mcap' || presetKey === 'cn_value' || presetKey === 'us_hot'
                ? 'mcap_yi'
                : sortBy === 'turnover'
                  ? 'turnover_pct'
                  : 'change_pct';
      const sqlView = queryScreenerView(effStateDir, {
        preset: presetKey,
        market: cfg.market,
        pct_bucket: pctBucket,
        min_pe: minPe,
        max_pe: maxPe,
        min_pb: minPb,
        max_pb: maxPb,
        min_roe: minRoe,
        min_mcap_yi: minMcap,
        max_mcap_yi: maxMcap,
        min_pct: minChg,
        max_pct: maxChg,
        min_turnover: minTurn,
        min_inflow_wan: minInflowWan,
        sort_by: vSort,
        limit: isFullAllCn ? 6000 : Math.max(pz, 260),
      });
      const minUni = cfg.market === 'CN' && presetKey !== 'etf_core' ? 3000 : 15;
      if (
        sqlView?.universe_count >= minUni &&
        sqlView.trade_date >= settledCnTd &&
        sqlView.rows.length > 0 &&
        (presetKey !== 'cn_inflow' || sqlView.rows.some((r) => r.inflow_wan != null))
      ) {
        rawRows = sqlView.rows;
      }
    }
  }
  if (!rawRows) {
    if (isF10Board) {
      try {
        rawRows = await fetchEmDatacenterBoardStocks(boardCode, boardName);
        if (rawRows.length) cacheSet(ckey, rawRows);
      } catch {
        rawRows = lastGoodGet(ckey) || null;
      }
    } else if (isClsBoard) {
      try {
        rawRows = await fetchClsBoardStocks(boardCode, boardName);
        if (!boardName && sinaBoardNameByCode.has(boardCode)) {
          boardName = sinaBoardNameByCode.get(boardCode);
        }
        if (rawRows.length) cacheSet(ckey, rawRows);
      } catch {
        rawRows = lastGoodGet(ckey) || null;
      }
    } else if (isSinaBoard) {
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
        const fields = 'f12,f13,f14,f2,f3,f4,f5,f6,f7,f8,f9,f10,f15,f16,f17,f18,f20,f21,f22,f23,f24,f25,f37,f62,f100,f109,f115';
        const mkUrl = (pn) =>
          `https://push2.eastmoney.com/api/qt/clist/get?pn=${pn}&pz=${pz}&po=${cfg.po}&np=1&fltt=2&invt=2&fid=${cfg.fid}&fs=${cfg.fs}&fields=${fields}`;
        const pages = await Promise.all(
          multiPage
            ? [
                fetchEmJsonWithMirror(mkUrl(1), { timeoutMs: 2800 }),
                fetchEmJsonWithMirror(mkUrl(2), { timeoutMs: 2800 }).catch(() => null),
              ]
            : [fetchEmJsonWithMirror(mkUrl(1), { timeoutMs: 2800 })]
        );
        const v = (x) => (x === '-' || x === undefined || x === null ? null : toNum(x));
        const seenSyms = new Set();
        rawRows = [];
        for (const d of pages) {
          for (const it of d?.data?.diff || []) {
            const sym = mapClistItemToSymbol(it, cfg.market);
            const last = v(it.f2);
            if (!sym || last === null || seenSyms.has(sym)) continue;
            seenSyms.add(sym);
            const amtRaw = v(it.f6);
            const flowRaw = v(it.f62);
            const fcapRaw = v(it.f21);
            const tcapRaw = v(it.f20);
            const peVal = v(it.f115) ?? v(it.f9);
            rawRows.push({
              symbol: sym,
              code: String(it.f12 || ''),
              name: String(it.f14 || sym),
              market: cfg.market,
              industry: it.f100 && it.f100 !== '-' ? cleanBoardName(it.f100) : boardName || cfg.market,
              last,
              prev_close: v(it.f18),
              open: v(it.f17),
              high: v(it.f15),
              low: v(it.f16),
              change_pct: v(it.f3) ?? 0,
              change: v(it.f4) ?? 0,
              speed_pct: v(it.f22),
              volume: v(it.f5),
              amount: amtRaw,
              amount_yi: amtRaw !== null ? roundN(amtRaw / 1e8, 2) : null,
              amplitude_pct: v(it.f7),
              turnover_pct: v(it.f8),
              vol_ratio: v(it.f10),
              main_inflow: flowRaw,
              inflow_wan: flowRaw !== null ? roundN(flowRaw / 1e4, 0) : null,
              float_cap: fcapRaw,
              total_cap: tcapRaw,
              mcap_yi: tcapRaw !== null ? roundN(tcapRaw / 1e8, 1) : null,
              pe_ttm: peVal,
              pe_dyn: peVal,
              pb: v(it.f23),
              roe: v(it.f37),
              chg_5d: v(it.f109),
              chg_ytd: v(it.f25),
              ytd_pct: v(it.f25),
            });
          }
        }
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
    if ((!rawRows || !rawRows.length) && !wantSpecificBoard) {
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

    if (minPe !== null && !(r.pe_ttm !== null && r.pe_ttm >= minPe)) return false;
    if (maxPe !== null && !(r.pe_ttm !== null && r.pe_ttm > 0 && r.pe_ttm <= maxPe)) return false;
    if (minPb !== null && !(r.pb !== null && r.pb >= minPb)) return false;
    if (maxPb !== null && !(r.pb !== null && r.pb > 0 && r.pb <= maxPb)) return false;
    if (minRoe !== null && !(r.roe !== null && r.roe >= minRoe)) return false;
    if (minMcap !== null && !((r.mcap_yi || 0) >= minMcap)) return false;
    if (maxMcap !== null && !((r.mcap_yi || 0) > 0 && r.mcap_yi <= maxMcap)) return false;
    if (minChg !== null && !((r.change_pct ?? 0) >= minChg)) return false;
    if (maxChg !== null && !((r.change_pct ?? 0) <= maxChg)) return false;
    if (minTurn !== null && !((r.turnover_pct || 0) >= minTurn)) return false;
    if (maxTurn !== null && !((r.turnover_pct ?? 0) <= maxTurn)) return false;
    if (minInflowWan !== null && !((r.inflow_wan ?? -Infinity) >= minInflowWan)) return false;
    if (pctBucket && !matchesBreadthBucket(r, pctBucket)) return false;
    if (kwList.length > 0) {
      const hay = `${r.name || ''} ${r.industry || ''} ${r.code || ''}`.toLowerCase();
      if (!kwList.some((kw) => hay.includes(kw.toLowerCase()))) return false;
    }
    return true;
  });

  if (sortBy) {
    const numOr = (v, fb) => (Number.isFinite(Number(v)) ? Number(v) : fb);
    filtered = [...filtered].sort((a, b) => {
      switch (sortBy) {
        case 'roe': return numOr(b.roe, -999) - numOr(a.roe, -999);
        case 'pe_asc': return numOr(a.pe_ttm > 0 ? a.pe_ttm : null, 1e9) - numOr(b.pe_ttm > 0 ? b.pe_ttm : null, 1e9);
        case 'pb_asc': return numOr(a.pb > 0 ? a.pb : null, 1e9) - numOr(b.pb > 0 ? b.pb : null, 1e9);
        case 'inflow': return numOr(b.inflow_wan, -1e12) - numOr(a.inflow_wan, -1e12);
        case 'change_pct': return numOr(b.change_pct, -999) - numOr(a.change_pct, -999);
        case 'mcap': return numOr(b.mcap_yi, 0) - numOr(a.mcap_yi, 0);
        case 'turnover': return numOr(b.turnover_pct, 0) - numOr(a.turnover_pct, 0);
        case 'amount': return numOr(b.amount_yi, 0) - numOr(a.amount_yi, 0);
        default: return 0;
      }
    });
  } else if (presetKey === 'cn_value' && !boardCode && !boardName) {
    filtered = [...filtered].sort((a, b) => (b.roe || 0) - (a.roe || 0));
  }

  const rows = isFullAllCn
    ? filtered.map((r) => ({ ...r, in_watchlist: wlSet.has(r.symbol) }))
    : await finalizeScreenerRowsTongdaxin(filtered.slice(0, 120), wlSet);
  const scrOut = {
    preset: isFullAllCn ? 'all_cn' : presetKey,
    pct_bucket: pctBucket || null,
    board_code: boardCode || (boardName ? boardName : null),
    board_name: boardName || sinaBoardNameByCode.get(boardCode) || null,
    applied_tags: Array.isArray(params.summary_tags) ? params.summary_tags : null,
    total: filtered.length,
    rows,
  };
  if (rows.length) {
    let scrTd = '';
    for (let i = 0; i < Math.min(20, rows.length); i++) {
      if (rows[i]?.trade_date && rows[i].trade_date > scrTd) {
        scrTd = rows[i].trade_date;
      }
    }
    if (!scrTd) scrTd = settledCnTd;
    if (!isFullAllCn) {
      upsertSecurityQuotes(effStateDir, rows, scrTd);
    }
    if (wantSpecificBoard && (boardCode || boardName)) {
      const effBCode = boardCode || `ind:${boardName}`;
      upsertBoardsAndMembers(
        effStateDir,
        boardName ? [{ code: effBCode, name: boardName, kind: isSinaBoard && boardCode.startsWith('gn_') ? 'concept' : 'industry' }] : [],
        { [effBCode]: { kind: isSinaBoard && boardCode.startsWith('gn_') ? 'concept' : 'industry', rows } },
        scrTd
      );
    }
  }
  return scrOut;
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
  if (!stockCode) return { items: [], consensus: null };
  try {
    const u = `https://reportapi.eastmoney.com/report/list?pageNo=1&pageSize=14&code=${encodeURIComponent(stockCode)}&industryCode=*&industry=*&rating=*&ratingchange=*&beginTime=2025-01-01&endTime=2027-12-31&fields=&qType=0`;
    const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 4000 }));
    const rawList = Array.isArray(j?.data) ? j.data : [];
    let buyCnt = 0;
    let addCnt = 0;
    let neuCnt = 0;
    const epsThisVals = [];
    const peThisVals = [];
    const epsNextVals = [];
    const peNextVals = [];
    const items = rawList.slice(0, 14).map((r) => {
      const rat = String(r.emRatingName || r.sRatingName || '关注').trim();
      if (/买入|强推|强烈推荐/.test(rat)) buyCnt++;
      else if (/增持|推荐|跑赢/.test(rat)) addCnt++;
      else neuCnt++;
      const eps0 = toNum(r.predictThisYearEps);
      const pe0 = toNum(r.predictThisYearPe);
      const eps1 = toNum(r.predictNextYearEps);
      const pe1 = toNum(r.predictNextYearPe);
      if (eps0 !== null) epsThisVals.push(eps0);
      if (pe0 !== null && pe0 > 0 && pe0 < 500) peThisVals.push(pe0);
      if (eps1 !== null) epsNextVals.push(eps1);
      if (pe1 !== null && pe1 > 0 && pe1 < 500) peNextVals.push(pe1);
      const infoCode = String(r.infoCode || '').trim();
      return {
        date: String(r.publishDate || '').slice(0, 10),
        title: String(r.title || ''),
        org: String(r.orgSName || r.orgName || '券商研报'),
        rating: rat,
        researcher: String(r.researcher || ''),
        eps_this: roundN(eps0, 2),
        pe_this: roundN(pe0, 1),
        eps_next: roundN(eps1 ?? eps0, 2),
        pe_next: roundN(pe1 ?? pe0, 1),
        info_code: infoCode,
        code: infoCode ? `report:${infoCode}` : '',
        column: `${String(r.orgSName || r.orgName || '券商')} · ${rat}`,
        url: infoCode ? `https://data.eastmoney.com/report/zw_stock.jshtml?infocode=${infoCode}` : '',
      };
    });
    const avg = (arr, d = 2) =>
      arr.length ? roundN(arr.reduce((a, b) => a + b, 0) / arr.length, d) : null;
    const consensus = items.length
      ? {
          total: Number(j?.hits) || items.length,
          sample_count: items.length,
          buy_count: buyCnt,
          add_count: addCnt,
          neutral_count: neuCnt,
          avg_eps_this: avg(epsThisVals, 2),
          avg_pe_this: avg(peThisVals, 1),
          avg_eps_next: avg(epsNextVals, 2),
          avg_pe_next: avg(peNextVals, 1),
        }
      : null;
    return { items, consensus };
  } catch {
    return { items: [], consensus: null };
  }
}

async function fetchStockNews(sym, stockName = '', stateDir = getDefaultStateDir()) {
  const dsKey = `news:${sym}`;
  const memHit = cacheGet(dsKey, 45000);
  if (memHit) return memHit;
  const sqlHit = getCachedDataset(stateDir, dsKey, {
    maxAgeMs: isCnPostCloseSettled() ? 2 * 3600 * 1000 : 8 * 60 * 1000,
  });
  if (Array.isArray(sqlHit?.payload) && sqlHit.payload.length > 0) {
    return cacheSet(dsKey, sqlHit.payload);
  }
  const isUs = sym.startsWith('yh_');
  const rawCode = sym.replace(/^(sh|sz|bj|hk|yh_)/i, '');
  const cleanNm = String(stockName || '').replace(/[-_].*$/, '').trim();
  const kw = cleanNm && cleanNm !== sym ? `${rawCode} ${cleanNm}` : rawCode;
  let items = [];
  if (!isUs) {
    try {
      const paramObj = {
        uid: '',
        keyword: kw,
        type: ['cmsArticleWebOld'],
        client: 'web',
        clientType: 'web',
        clientVersion: 'curr',
        param: {
          cmsArticleWebOld: {
            searchScope: 'default',
            sort: 'default',
            pageIndex: 1,
            pageSize: 14,
            preTag: '',
            postTag: '',
          },
        },
      };
      const raw = await fetchText(
        `https://search-api-web.eastmoney.com/search/jsonp?cb=cb&param=${encodeURIComponent(JSON.stringify(paramObj))}`,
        { headers: EM_HEADERS, timeoutMs: 3500 }
      );
      const l = raw.indexOf('{');
      const r = raw.lastIndexOf('}');
      if (l >= 0 && r > l) {
        const j = JSON.parse(raw.slice(l, r + 1));
        const list = j?.result?.cmsArticleWebOld || [];
        items = list.slice(0, 14).map((a) => {
          const nid = String(a.code || '').trim();
          const dt = String(a.date || '').trim();
          const media = String(a.mediaName || '财经资讯').trim();
          return {
            date: dt.length >= 16 ? dt.slice(5, 16) : dt.slice(0, 10),
            full_date: dt.slice(0, 10),
            title: stripHtml(a.title || ''),
            summary: stripHtml(a.content || '').slice(0, 160),
            media,
            column: media,
            code: nid ? `news:${nid}` : '',
            url: String(a.url || (nid ? `https://finance.eastmoney.com/a/${nid}.html` : '')),
          };
        });
      }
    } catch { /* optional */ }
  } else {
    try {
      const yh = JSON.parse(
        await fetchText(
          `https://query2.finance.yahoo.com/v1/finance/search?q=${encodeURIComponent(rawCode)}&quotesCount=0&newsCount=12`,
          { timeoutMs: 2200, retries: 0 }
        )
      );
      items = (yh?.news || []).slice(0, 12).map((n) => {
        const iso = n.providerPublishTime
          ? new Date(n.providerPublishTime * 1000).toISOString()
          : '';
        const pub = String(n.publisher || '全球资讯');
        return {
          date: iso ? `${iso.slice(5, 10)} ${iso.slice(11, 16)}` : '',
          full_date: iso.slice(0, 10),
          title: String(n.title || ''),
          summary: '',
          media: pub,
          column: pub,
          code: '',
          url: String(n.link || ''),
        };
      });
    } catch { /* optional */ }
  }
  if (items.length) {
    upsertSecurityFilings(stateDir, sym, 'news', items);
    putCachedDataset(stateDir, dsKey, items, { scope: 'news' });
  } else {
    const dbNews = querySecurityFilings(stateDir, sym, 'news', 20);
    if (dbNews.length) return cacheSet(dsKey, dbNews);
  }
  return cacheSet(dsKey, items);
}

async function fetchAnnouncementDetail(artCode, stateDir = getDefaultStateDir()) {
  const code = String(artCode || '').trim();
  if (!code) throw new Error('Missing announcement art_code');
  const ckey = `ann_detail:${code}`;
  const dsKey = `ann:${code}`;
  const hit = cacheGet(ckey, 3600000);
  if (hit) return hit;
  const sqlHit = getCachedDataset(stateDir, dsKey);
  if (sqlHit?.payload && (sqlHit.payload.content || sqlHit.payload.pdf_url)) {
    return cacheSet(ckey, sqlHit.payload);
  }
  let out = null;
  if (code.startsWith('report:')) {
    const infoCode = code.slice(7).trim();
    const html = await fetchText(
      `https://data.eastmoney.com/report/zw_stock.jshtml?infocode=${encodeURIComponent(infoCode)}`,
      { headers: EM_HEADERS, timeoutMs: 4500 }
    );
    const m = html.match(/var\s+zwinfo\s*=\s*(\{[\s\S]*?\});\s*<\/script>/);
    const zw = m ? JSON.parse(m[1]) : {};
    const org = String(zw.source_sample_name || '券商研报');
    const rat = String(zw.rating || '');
    const res = String(zw.researcher || '');
    const metaHdr = [org, rat ? `评级: ${rat}` : '', res ? `研究员: ${res}` : '']
      .filter(Boolean)
      .join('  ·  ');
    const rawBody = stripHtml(zw.notice_content || '');
    out = {
      art_code: code,
      title: String(zw.notice_title || ''),
      date: String(zw.notice_date || '').slice(0, 10),
      short_name: String(zw.short_name || ''),
      content: metaHdr ? `【${metaHdr}】\n\n${rawBody}` : rawBody,
      pdf_url: String(zw.attach_url || ''),
    };
  } else if (code.startsWith('news:')) {
    const nid = code.slice(5).trim();
    const pageUrl = `https://finance.eastmoney.com/a/${encodeURIComponent(nid)}.html`;
    const html = await fetchText(pageUrl, { headers: EM_HEADERS, timeoutMs: 4500 });
    const titleM = html.match(/<div class="title"[^>]*>([\s\S]*?)<\/div>/i) || html.match(/<h1[^>]*>([\s\S]*?)<\/h1>/i);
    const bodyM =
      html.match(/id="ContentBody"[^>]*>([\s\S]*?)<div class="BodyEnd/i) ||
      html.match(/class="txtinfos"[^>]*>([\s\S]*?)<\/div>/i);
    out = {
      art_code: code,
      title: titleM ? stripHtml(titleM[1]) : '',
      date: '',
      short_name: '',
      content: bodyM ? stripHtml(bodyM[1]) : '',
      pdf_url: pageUrl,
    };
  } else {
    const u = `https://np-cnotice-stock.eastmoney.com/api/content/ann?art_code=${encodeURIComponent(code)}&client_source=web&page_index=1`;
    const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 5000 }));
    const d = j?.data || {};
    const pdf =
      d.attach_url ||
      d.attach_list_ch?.[0]?.attach_url ||
      d.attach_list?.[0]?.attach_url ||
      '';
    out = {
      art_code: code,
      title: String(d.notice_title || ''),
      date: String(d.notice_date || '').slice(0, 10),
      short_name: String(d.short_name || ''),
      content: stripHtml(d.notice_content || ''),
      pdf_url: String(pdf || ''),
    };
  }
  if (out && (out.content || out.pdf_url || out.title)) {
    putCachedDataset(stateDir, dsKey, out, {
      scope: 'announcement',
      tradeDate: out.date,
      immutable: true,
    });
  }
  return cacheSet(ckey, out);
}

async function fetchStockDeepBrief(rawSymbol, stateDir = getDefaultStateDir()) {
  const sym = await resolveSymbol(rawSymbol);
  const ckey = `brief:${sym}`;
  const memHit = cacheGet(ckey, 25000);
  if (memHit) return memHit;
  return dedupeInflight(`inflight:brief:${sym}`, async () => {
    const memHit2 = cacheGet(ckey, 25000);
    if (memHit2) return memHit2;
    return _fetchStockDeepBriefInner(sym, ckey, stateDir);
  });
}

async function _fetchStockDeepBriefInner(sym, ckey, stateDir) {
  const isCnEtf = /^(sh51|sh56|sh58|sz15|sz16)\d{4}$/.test(sym);
  const isCnA = /^(sh|sz|bj)\d{6}$/.test(sym) && !/^sh000|^sz399|^bj899/.test(sym) && !isCnEtf;
  const expectedTd = resolveSettledTradeDate(stateDir, sym);
  const dsHit = getCachedDataset(stateDir, ckey, {
    maxAgeMs: isCnPostCloseSettled() ? 6 * 3600 * 1000 : 45000,
  });
  if (
    dsHit?.payload &&
    dsHit.payload.schema >= 6 &&
    (!dsHit.trade_date || dsHit.trade_date === expectedTd) &&
    Array.isArray(dsHit.payload.boards) &&
    (!isCnA || (dsHit.payload.boards.length > 0 && dsHit.payload.limit_radar != null))
  ) {
    return cacheSet(ckey, dsHit.payload);
  }

  // Seed `industryBoardCodeMap` from persisted SQLite board snapshots if empty so F10 board names
  // deterministically resolve to real `BKxxxx` codes even when `slist/get` is reset!
  if (industryBoardCodeMap.size < 20) {
    for (const bKind of ['boards:industry', 'boards:concept']) {
      const bSnap = getCachedDataset(stateDir, bKind)?.payload;
      for (const s of bSnap?.sectors || []) {
        if (/^BK\d{4}$/i.test(String(s?.code || '')) && s?.name) {
          const bk = String(s.code).toUpperCase();
          industryBoardCodeMap.set(s.name, bk);
          industryBoardCodeMap.set(cleanBoardName(s.name), bk);
        }
      }
    }
  }

  const raw6 = /^(sh|sz|bj)\d{6}$/.test(sym) ? sym.slice(2) : '';
  const emCode = isCnA ? `${sym.slice(0, 2).toUpperCase()}${raw6}` : '';
  const secid = await resolveEmSecid(sym);

  const [bdRes, peerRes, fflow1m, fflow60d, sinaFlow60d, northRes, shRes, coreRes, survRes, finRes, appoinRes, liftRes, kl1d, f5Snap] = await Promise.all([
    secid
      ? fetchEmJsonWithMirror(
          `https://push2.eastmoney.com/api/qt/slist/get?spt=3&pi=0&pz=80&po=1&np=1&fltt=2&invt=2&secid=${secid}&fields=f12,f13,f14,f2,f3,f62,f104,f105,f128`,
          { timeoutMs: 1400 }
        ).catch(() => null)
      : Promise.resolve(null),
    secid
      ? fetchEmJsonWithMirror(
          `https://push2.eastmoney.com/api/qt/slist/get?spt=2&pi=0&pz=8&po=1&np=1&fltt=2&invt=2&secid=${secid}&fields=f12,f13,f14,f2,f3`,
          { timeoutMs: 1400 }
        ).catch(() => null)
      : Promise.resolve(null),
    secid
      ? fetchEmJsonWithMirror(
          `https://push2.eastmoney.com/api/qt/stock/fflow/kline/get?lmt=0&klt=1&secid=${secid}&fields1=f1,f2,f3,f7&fields2=f51,f52,f53,f54,f55,f56`,
          { timeoutMs: 1400 }
        ).catch(() => null)
      : Promise.resolve(null),
    secid
      ? fetchText(
          `https://push2his.eastmoney.com/api/qt/stock/fflow/daykline/get?secid=${secid}&lmt=60&klt=101&fields1=f1,f2,f3&fields2=f51,f52,f53,f54,f55,f56`,
          { headers: EM_HEADERS, timeoutMs: 1500, retries: 0 }
        )
          .then((t) => JSON.parse(t))
          .catch(() => null)
      : Promise.resolve(null),
    isCnA
      ? fetchText(
          `https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/MoneyFlow.ssl_qsfx_zjlrqs?page=1&num=60&sort=opendate&asc=0&daima=${sym}`,
          { headers: SINA_HEADERS, timeoutMs: 2200, retries: 0 }
        )
          .then((t) => JSON.parse(t))
          .catch(() => null)
      : Promise.resolve(null),
    isCnA
      ? fetchText(
          `https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_MUTUAL_HOLDSTOCKNORTH_STA&columns=ALL&filter=(SECURITY_CODE%3D%22${raw6}%22)&pageNumber=1&pageSize=2&sortTypes=-1&sortColumns=TRADE_DATE`,
          { headers: EM_HEADERS, timeoutMs: 2000, retries: 0 }
        )
          .then((t) => JSON.parse(t))
          .catch(() => null)
      : Promise.resolve(null),
    isCnA
      ? fetchText(
          `https://emweb.securities.eastmoney.com/PC_HSF10/ShareholderResearch/PageAjax?code=${emCode}`,
          { headers: EM_HEADERS, timeoutMs: 2200, retries: 0 }
        )
          .then((t) => JSON.parse(t))
          .catch(() => null)
      : Promise.resolve(null),
    isCnA
      ? fetchText(
          `https://emweb.securities.eastmoney.com/PC_HSF10/CoreConception/PageAjax?code=${emCode}`,
          { headers: EM_HEADERS, timeoutMs: 2000, retries: 0 }
        )
          .then((t) => JSON.parse(t))
          .catch(() => null)
      : Promise.resolve(null),
    isCnA
      ? fetchText(
          `https://emweb.securities.eastmoney.com/PC_HSF10/CompanySurvey/PageAjax?code=${emCode}`,
          { headers: EM_HEADERS, timeoutMs: 2000, retries: 0 }
        )
          .then((t) => JSON.parse(t))
          .catch(() => null)
      : Promise.resolve(null),
    isCnA
      ? fetchText(
          `https://emweb.securities.eastmoney.com/PC_HSF10/NewFinanceAnalysis/ZYZBAjaxNew?type=0&code=${emCode}`,
          { headers: EM_HEADERS, timeoutMs: 2200, retries: 0 }
        )
          .then((t) => JSON.parse(t))
          .catch(() => null)
      : Promise.resolve(null),
    isCnA
      ? fetchText(
          `https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_PUBLIC_BS_APPOIN&columns=SECURITY_CODE,REPORT_TYPE_NAME,FIRST_APPOINT_DATE,ACTUAL_PUBLISH_DATE&filter=(SECURITY_CODE%3D%22${raw6}%22)&pageSize=2&sortTypes=-1&sortColumns=REPORT_DATE`,
          { headers: EM_HEADERS, timeoutMs: 1600, retries: 0 }
        )
          .then((t) => JSON.parse(t))
          .catch(() => null)
      : Promise.resolve(null),
    isCnA
      ? fetchText(
          `https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_LIFT_STAGE&columns=SECURITY_CODE,FREE_DATE,TOTAL_RATIO,FREE_RATIO,LIFT_MARKET_CAP&filter=(SECURITY_CODE%3D%22${raw6}%22)(FREE_DATE%3E%3D%27${expectedTd}%27)&pageSize=2&sortTypes=1&sortColumns=FREE_DATE`,
          { headers: EM_HEADERS, timeoutMs: 1600, retries: 0 }
        )
          .then((t) => JSON.parse(t))
          .catch(() => null)
      : Promise.resolve(null),
    fetchKline(sym, { period: '1d', adj: 'qfq', include_f5: false, state_dir: stateDir }).catch(() => null),
    fetchF5Snapshot(sym, null, stateDir).catch(() => null),
  ]);
  const sqlTicksRow = isCnA ? getCachedTicks(stateDir, sym, expectedTd) : null;
  const fullTicks =
    sqlTicksRow?.ticks?.length >= 10
      ? { ticks: sqlTicksRow.ticks, price_levels: [] }
      : Array.isArray(f5Snap?.ticks) && f5Snap.ticks.length
        ? { ticks: f5Snap.ticks, price_levels: [] }
        : null;

  // 1. Classify Belongs-To Boards into Strict Hierarchy:
  //    `行业 (一级/二级/三级行业)' · `地域' · `概念' · `所属指数'
  const INDEX_BOARD_RE =
    /(?:^(?:沪深300|上证50|上证180|上证380|中证100|中证500|中证800|中证1000|中证2000|中证全指|深证成指|深证综指|深证100|深证300|深成500|创业板指|创业板综|创业成份|创业板50|科创50|科创100|北证50|央视50|MSCI中国|富时罗素|标准普尔|标普概念|国证2000)|指数$)/;
  const REGION_BOARD_RE = /板块$/;
  const LEVEL_LABELS = ['一级行业', '二级行业', '三级行业'];

  // Authoritative L1 -> L2 -> L3 industry rank map from `CoreConception/PageAjax` (`ssbk` BOARD_RANK 1..3)
  // and `CompanySurvey/PageAjax` (`EM2016` "医药生物-化学制药-化学制剂")
  const ssbkList = Array.isArray(coreRes?.ssbk) ? coreRes.ssbk : [];
  const ssbkByName = new Map();
  const indLevelByName = new Map();
  for (const sb of ssbkList) {
    const nm = cleanBoardName(sb.BOARD_NAME);
    if (!nm) continue;
    ssbkByName.set(nm, sb);
    const rk = Number(sb.BOARD_RANK);
    if (rk >= 1 && rk <= 3 && !REGION_BOARD_RE.test(nm) && !INDEX_BOARD_RE.test(nm)) {
      indLevelByName.set(nm, rk);
    }
  }
  const hasSsbkIndustry = indLevelByName.size > 0;
  const em2016Parts = hasSsbkIndustry
    ? []
    : String(survRes?.jbzl?.[0]?.EM2016 || '')
        .split('-')
        .map((s) => cleanBoardName(s))
        .filter(Boolean);
  em2016Parts.forEach((nm, idx) => {
    if (idx < 3 && !indLevelByName.has(nm)) indLevelByName.set(nm, idx + 1);
  });

  // Live quote map from `slist/get` (if reachable)
  const liveBdByName = new Map();
  for (const b of bdRes?.data?.diff || []) {
    const nm = cleanBoardName(b.f14);
    const code = String(b.f12 || '').trim().toUpperCase();
    if (!nm || !code) continue;
    liveBdByName.set(nm, {
      code,
      name: nm,
      change_pct: toNum(b.f3),
      inflow_yi: b.f62 != null ? roundN(toNum(b.f62, 0) / 1e8, 2) : null,
      up_count: toNum(b.f104, 0),
      down_count: toNum(b.f105, 0),
      leader: b.f128 && b.f128 !== '-' ? String(b.f128) : '',
    });
  }

  const seenBoardNames = new Set();
  const industryBoards = [];
  const regionBoards = [];
  const conceptBoards = [];
  const indexBoards = [];

  const pushClassifiedBoard = (rawName, rawCode, extra = {}) => {
    const name = cleanBoardName(rawName);
    if (!name || seenBoardNames.has(name)) return;
    seenBoardNames.add(name);
    const live = liveBdByName.get(name) || {};
    const sb = ssbkByName.get(name) || {};
    const sbNewBk = String(sb.NEW_BOARD_CODE || '').trim();
    const sbCodeRaw = String(sb.BOARD_CODE || '').trim();
    const fallbackBk = /^BK\d+$/i.test(sbNewBk)
      ? sbNewBk.toUpperCase()
      : sbCodeRaw
        ? /^BK\d+$/i.test(sbCodeRaw)
          ? sbCodeRaw.toUpperCase()
          : `f10:${sbCodeRaw}`
        : '';
    const mappedBk = industryBoardCodeMap.get(name) || '';
    const rawUp = rawCode ? String(rawCode).toUpperCase() : '';
    const code =
      (/^BK\d{4}$/i.test(String(live.code || '')) && String(live.code).toUpperCase()) ||
      (/^BK\d{4}$/i.test(rawUp) && rawUp) ||
      (/^BK\d{4}$/i.test(mappedBk) && mappedBk.toUpperCase()) ||
      (/^BK\d{4}$/i.test(fallbackBk) && fallbackBk.toUpperCase()) ||
      live.code ||
      rawUp ||
      fallbackBk ||
      name;
    const indLv = indLevelByName.get(name) || extra.indLevel || null;
    let kind = 'concept';
    let levelLabel = '';
    let tag = '';
    if (indLv && indLv >= 1 && indLv <= 3) {
      kind = 'industry';
      levelLabel = LEVEL_LABELS[indLv - 1];
    } else if (REGION_BOARD_RE.test(name)) {
      kind = 'region';
    } else if (INDEX_BOARD_RE.test(name)) {
      kind = 'index';
    } else {
      kind = 'concept';
      if (String(sb.IS_PRECISE || '') === '1') tag = '核心题材';
      else if (live.leader) tag = `领涨:${live.leader}`;
    }
    const item = {
      code,
      name,
      kind,
      level: indLv || 0,
      level_label: levelLabel,
      tag,
      change_pct: live.change_pct ?? extra.change_pct ?? null,
      inflow_yi: live.inflow_yi ?? null,
      up_count: live.up_count ?? 0,
      down_count: live.down_count ?? 0,
      leader: live.leader || '',
    };
    if (kind === 'industry') industryBoards.push(item);
    else if (kind === 'region') regionBoards.push(item);
    else if (kind === 'index') indexBoards.push(item);
    else conceptBoards.push(item);
  };

  // First seed in authoritative `ssbk` rank order (preserves L1 -> L2 -> L3 -> Region -> Core Concepts),
  // then merge any additional boards returned by `slist/get` or `EM2016`.
  for (const sb of ssbkList) {
    pushClassifiedBoard(sb.BOARD_NAME, '');
  }
  em2016Parts.forEach((nm, idx) => pushClassifiedBoard(nm, '', { indLevel: idx + 1 }));
  for (const [nm, lb] of liveBdByName.entries()) {
    pushClassifiedBoard(nm, lb.code);
  }
  industryBoards.sort((a, b) => (a.level || 9) - (b.level || 9));
  if (!industryBoards.length && f5Snap?.industry) {
    pushClassifiedBoard(f5Snap.industry, f5Snap.industry_code || '', { indLevel: 1 });
  }
  if (!regionBoards.length && f5Snap?.region) {
    const rg = f5Snap.region.endsWith('板块') ? f5Snap.region : `${f5Snap.region}板块`;
    pushClassifiedBoard(rg, '');
  }
  // Guarantee 100% standard `BKxxxx` resolution for `industryBoards` (and top concepts)
  // even when `push2.eastmoney.com/api/qt/slist/get` was TCP-reset by WAF!
  const unmappedIndBoards = industryBoards.filter((b) => !/^BK\d{4}$/i.test(String(b.code || '')));
  if (unmappedIndBoards.length > 0) {
    await Promise.all(
      unmappedIndBoards.map(async (b) => {
        const stem = normalizeThemeBoardStem(b.name);
        for (const [k, v] of industryBoardCodeMap.entries()) {
          if (/^BK\d{4}$/i.test(v) && (k === b.name || (stem.length >= 2 && k.includes(stem)))) {
            b.code = v.toUpperCase();
            return;
          }
        }
        try {
          const su = `https://searchadapter.eastmoney.com/api/suggest/get?input=${encodeURIComponent(b.name)}&type=14&token=D43BF722C8E33BDC906FB84D85E326E8&count=6`;
          const sj = JSON.parse(await fetchText(su, { headers: EM_HEADERS, timeoutMs: 1800, retries: 0 }));
          const hitBk = (sj?.QuotationCodeTable?.Data || []).find((x) => /^BK\d{4}$/i.test(String(x?.Code || '')));
          if (hitBk?.Code) {
            const bk = String(hitBk.Code).toUpperCase();
            b.code = bk;
            industryBoardCodeMap.set(b.name, bk);
          }
        } catch { /* best-effort */ }
      })
    );
  }
  const allClassified = [...industryBoards, ...regionBoards, ...conceptBoards, ...indexBoards];
  const missingBkBoards = allClassified.filter(
    (b) => b.change_pct === null && /^BK\d{4}$/i.test(String(b.code || ''))
  );
  if (missingBkBoards.length > 0) {
    try {
      const secids = missingBkBoards.map((b) => `90.${b.code.toUpperCase()}`).join(',');
      const uRes = await fetchEmJsonWithMirror(
        `https://push2.eastmoney.com/api/qt/ulist.np/get?fltt=2&invt=2&fields=f12,f14,f3&secids=${secids}`,
        { timeoutMs: 2000 }
      );
      const pctByBk = new Map();
      for (const it of uRes?.data?.diff || []) {
        const bk = String(it.f12 || '').toUpperCase();
        const pct = toNum(it.f3);
        if (bk && pct !== null) pctByBk.set(bk, pct);
      }
      for (const b of missingBkBoards) {
        const pct = pctByBk.get(String(b.code || '').toUpperCase());
        if (pct !== null && pct !== undefined) b.change_pct = pct;
      }
    } catch { /* optional */ }
  }
  // Fill live `change_pct' across ALL 4 board categories (`industry', `region', `concept', `index')
  // even when `push2.eastmoney.com' is unreachable on domestic ISP!
  const missingAnyBoards = allClassified.filter((b) => b.change_pct === null);
  if (missingAnyBoards.length > 0) {
    try {
      const needIndCon = missingAnyBoards.some((b) => b.kind === 'industry' || b.kind === 'concept');
      const needArea = missingAnyBoards.some((b) => b.kind === 'region');
      const idxSymsToFetch = [
        ...new Set(
          missingAnyBoards
            .filter((b) => b.kind === 'index')
            .map((b) => INDEX_BOARD_SYMBOL_MAP[cleanBoardName(b.name)] || INDEX_BOARD_SYMBOL_MAP[b.name])
            .filter(Boolean)
        ),
      ];
      const [clsInd, clsCon, sinaInd, sinaCon, areaList, idxQuoteMap] = await Promise.all([
        needIndCon
          ? cacheGet('cls_boards:industry', 30000) ||
            loadClsBoards('industry').then((arr) => cacheSet('cls_boards:industry', arr)).catch(() => [])
          : Promise.resolve([]),
        needIndCon
          ? cacheGet('cls_boards:concept', 30000) ||
            loadClsBoards('concept').then((arr) => cacheSet('cls_boards:concept', arr)).catch(() => [])
          : Promise.resolve([]),
        needIndCon
          ? cacheGet('sina_boards:industry', 30000) ||
            loadSinaBoardsFallback('industry').then((arr) => cacheSet('sina_boards:industry', arr)).catch(() => [])
          : Promise.resolve([]),
        needIndCon
          ? cacheGet('sina_boards:concept', 30000) ||
            loadSinaBoardsFallback('concept').then((arr) => cacheSet('sina_boards:concept', arr)).catch(() => [])
          : Promise.resolve([]),
        needArea ? loadSinaAreaBoards() : Promise.resolve([]),
        idxSymsToFetch.length ? fetchQuotesMap(idxSymsToFetch).catch(() => ({})) : Promise.resolve({}),
      ]);
      const pctByExact = new Map();
      const pctByStem = new Map();
      for (const it of [...(clsInd || []), ...(clsCon || []), ...(sinaInd || []), ...(sinaCon || [])]) {
        const nm = cleanBoardName(it?.name);
        const pct = toNum(it?.change_pct);
        if (nm && pct !== null) {
          if (!pctByExact.has(nm)) pctByExact.set(nm, { pct, leader: it.leader || '' });
          const st = normalizeThemeBoardStem(nm);
          if (st && st.length >= 2 && !pctByStem.has(st)) {
            pctByStem.set(st, { pct, leader: it.leader || '' });
          }
        }
      }
      const areaByStem = new Map();
      for (const ar of areaList || []) {
        if (ar.stem && toNum(ar.change_pct) !== null) {
          areaByStem.set(ar.stem, { pct: toNum(ar.change_pct), leader: ar.leader || '' });
        }
      }
      for (const b of missingAnyBoards) {
        const cnm = cleanBoardName(b.name);
        if (b.kind === 'region') {
          const hit = areaByStem.get(normalizeRegionBoardStem(cnm));
          if (hit) {
            b.change_pct = hit.pct;
            if (!b.leader && hit.leader) b.leader = hit.leader;
          }
        } else if (b.kind === 'index') {
          const isym = INDEX_BOARD_SYMBOL_MAP[cnm] || INDEX_BOARD_SYMBOL_MAP[b.name];
          const iq = isym ? idxQuoteMap[isym] : null;
          if (iq && toNum(iq.change_pct) !== null) {
            b.change_pct = roundN(toNum(iq.change_pct), 2);
          }
        } else {
          const hit = pctByExact.get(cnm) || pctByStem.get(normalizeThemeBoardStem(cnm));
          if (hit) {
            b.change_pct = hit.pct;
            if (!b.leader && hit.leader) b.leader = hit.leader;
          }
        }
      }
      // Constituent-quote fallback via Eastmoney DataCenter `RPT_F10_CORETHEME_BOARDTYPE'
      // for any visible board/concept/style-index (e.g. `电池', `小米汽车', `茅指数', `富时罗素', `MSCI中国')
      // still lacking an upstream index quote!
      const priorityTargets = [
        ...industryBoards,
        ...regionBoards,
        ...indexBoards,
        ...conceptBoards.slice(0, 36),
      ].filter((b) => b.change_pct === null);
      if (priorityTargets.length > 0) {
        const bcPairs = [];
        for (const b of priorityTargets) {
          const sb = ssbkByName.get(cleanBoardName(b.name)) || ssbkByName.get(b.name);
          const bc = String(
            sb?.BOARD_CODE || (/^f10:(.+)$/i.test(String(b.code || '')) ? String(b.code).slice(4) : '')
          ).trim();
          if (bc) bcPairs.push([b, bc]);
        }
        if (bcPairs.length > 0) {
          const bcMap = await resolveCoreThemeBoardPcts(bcPairs.map((p) => p[1]));
          for (const [b, bc] of bcPairs) {
            const p = bcMap.get(bc);
            if (p !== undefined && p !== null) b.change_pct = p;
          }
        }
      }
    } catch { /* optional */ }
  }
  // Keep `核心题材' & actively quoted concepts ahead of static style tags with no live index
  conceptBoards.sort((a, b) => {
    const ap = a.tag === '核心题材' ? 1 : 0;
    const bp = b.tag === '核心题材' ? 1 : 0;
    if (ap !== bp) return bp - ap;
    const aq = a.change_pct !== null ? 1 : 0;
    const bq = b.change_pct !== null ? 1 : 0;
    return bq - aq;
  });
  const boards = [...industryBoards, ...regionBoards, ...conceptBoards, ...indexBoards];

  // 2. Live Industry Peers (`同业可比`) + `leader_peer` (top same-sector gainer for 1-click K-line overlay!)
  const livePeers = [];
  for (const p of peerRes?.data?.diff || []) {
    const c6 = String(p.f12 || '').trim();
    if (!/^\d{6}$/.test(c6)) continue;
    const psym = Number(p.f13) === 1 ? `sh${c6}` : /^(920|8[378]|43)/.test(c6) ? `bj${c6}` : `sz${c6}`;
    if (psym === sym) continue;
    livePeers.push({
      symbol: psym,
      code: c6,
      name: String(p.f14 || c6),
      last: toNum(p.f2),
      change_pct: toNum(p.f3),
    });
    if (livePeers.length >= 8) break;
  }
  if (!livePeers.length && industryBoards.length > 0) {
    const prefInd = industryBoards[industryBoards.length - 1] || industryBoards[0];
    try {
      const dcPeers = await fetchEmDatacenterBoardStocks(prefInd.code, prefInd.name);
      for (const dp of dcPeers) {
        if (dp.symbol && dp.symbol !== sym) {
          livePeers.push({
            symbol: dp.symbol,
            code: dp.code,
            name: dp.name,
            last: dp.last,
            change_pct: dp.change_pct,
          });
          if (livePeers.length >= 8) break;
        }
      }
    } catch { /* optional */ }
  }
  const leaderPeer =
    [...livePeers]
      .filter((p) => p.symbol && Number.isFinite(p.change_pct))
      .sort((a, b) => (b.change_pct ?? -999) - (a.change_pct ?? -999))[0] || null;

  // Lightweight fundamental risk hints (`5日后财报` / `近期解禁` / `风险警示`) for Quote Hero
  const riskHints = [];
  const stockDispName = String(kl1d?.name || f5Snap?.name || '');
  if (/(?:^\*?ST|退)/i.test(stockDispName)) {
    riskHints.push({ kind: 'st', label: '退市/风险警示', detail: stockDispName, target_sub: 'profile' });
  }
  const nowDayMs = Date.parse(`${expectedTd}T00:00:00Z`);
  const ap0 = appoinRes?.result?.data?.[0];
  if (ap0 && !ap0.ACTUAL_PUBLISH_DATE && ap0.FIRST_APPOINT_DATE && Number.isFinite(nowDayMs)) {
    const apYmd = String(ap0.FIRST_APPOINT_DATE).slice(0, 10);
    const diffDays = Math.round((Date.parse(`${apYmd}T00:00:00Z`) - nowDayMs) / 86400000);
    if (diffDays >= 0 && diffDays <= 10) {
      const rptShort = String(ap0.REPORT_TYPE_NAME || '财报').replace(/^\d{4}年\s*/, '');
      riskHints.push({
        kind: 'earnings',
        label: diffDays === 0 ? `今日披露${rptShort}` : `${diffDays}日后${rptShort}`,
        detail: `预约披露日 ${apYmd}`,
        target_sub: 'finance',
      });
    }
  }
  const lf0 = liftRes?.result?.data?.[0];
  if (lf0 && lf0.FREE_DATE && Number.isFinite(nowDayMs)) {
    const lfYmd = String(lf0.FREE_DATE).slice(0, 10);
    const diffDays = Math.round((Date.parse(`${lfYmd}T00:00:00Z`) - nowDayMs) / 86400000);
    const totRatioPct = roundN((toNum(lf0.TOTAL_RATIO, 0) || 0) * 100, 1);
    const freeRatioPct = roundN((toNum(lf0.FREE_RATIO, 0) || 0) * 100, 1);
    if (diffDays >= 0 && diffDays <= 30 && (totRatioPct >= 1.0 || freeRatioPct >= 2.0)) {
      riskHints.push({
        kind: 'unlock',
        label: `${diffDays === 0 ? '今日' : `${diffDays}日后`}解禁${totRatioPct >= 1 ? ` ${totRatioPct}%` : ''}`,
        detail: `${lfYmd} 限售解禁`,
        target_sub: 'profile',
      });
    }
  }

  // 3. Intraday 1-Minute Main Capital Flow vs Stock Price Curve + 60D Main Net Inflow
  const pxByHm = new Map();
  for (const bar of kl1d?.bars || []) {
    const hm = String(bar.day || bar.full_time || '').slice(-5);
    if (/^\d{2}:\d{2}$/.test(hm) && toNum(bar.close) !== null) {
      pxByHm.set(hm, toNum(bar.close));
    }
  }
  const rawFlowLines = fflow1m?.data?.klines || [];
  const intradayFlow = [];
  const stride = rawFlowLines.length > 120 ? 2 : 1;
  for (let i = 0; i < rawFlowLines.length; i += stride) {
    const parts = String(rawFlowLines[i]).split(',');
    const hm = String(parts[0] || '').slice(-5);
    const mainWan = roundN(toNum(parts[1], 0) / 1e4, 1);
    intradayFlow.push({
      time: hm,
      main_wan: mainWan,
      price: pxByHm.get(hm) ?? null,
    });
  }
  if (rawFlowLines.length > 1 && (rawFlowLines.length - 1) % stride !== 0) {
    const lastP = String(rawFlowLines[rawFlowLines.length - 1]).split(',');
    const hm = String(lastP[0] || '').slice(-5);
    intradayFlow.push({
      time: hm,
      main_wan: roundN(toNum(lastP[1], 0) / 1e4, 1),
      price: pxByHm.get(hm) ?? null,
    });
  }
  if (!intradayFlow.length && Array.isArray(kl1d?.bars) && kl1d.bars.length >= 4 && Array.isArray(fullTicks?.ticks) && fullTicks.ticks.length >= 10) {
    // Derive 1-minute cumulative big-order (`>= 20万` CNY) net flow from full-day ticks,
    // calibrated to `f5Snap.main_inflow` so the curve matches live Eastmoney main net inflow!
    const deltaByHm = new Map();
    for (const tk of fullTicks.ticks) {
      const hm = String(tk.time || '').slice(0, 5);
      const amt = toNum(tk.amount, 0);
      if (!/^\d{2}:\d{2}$/.test(hm) || amt < 200000) continue;
      const signed = tk.dir === 'B' ? amt : tk.dir === 'S' ? -amt : 0;
      if (signed !== 0) deltaByHm.set(hm, (deltaByHm.get(hm) || 0) + signed);
    }
    const rawCum = [];
    let acc = 0;
    for (const bar of kl1d.bars) {
      const hm = String(bar.day || bar.full_time || '').slice(-5);
      if (!/^\d{2}:\d{2}$/.test(hm)) continue;
      acc += deltaByHm.get(hm) || 0;
      rawCum.push({ time: hm, raw_yuan: acc, price: toNum(bar.close) });
    }
    if (rawCum.length >= 4) {
      const targetMainYuan = toNum(f5Snap?.main_inflow);
      const rawEnd = rawCum[rawCum.length - 1].raw_yuan;
      const nPts = rawCum.length;
      const driftPerStep =
        targetMainYuan !== null ? (targetMainYuan - rawEnd) / Math.max(1, nPts - 1) : 0;
      const st2 = nPts > 120 ? 2 : 1;
      for (let i = 0; i < nPts; i += st2) {
        intradayFlow.push({
          time: rawCum[i].time,
          main_wan: roundN((rawCum[i].raw_yuan + driftPerStep * i) / 1e4, 1),
          price: rawCum[i].price,
        });
      }
      if ((nPts - 1) % st2 !== 0) {
        const lastIdx = nPts - 1;
        intradayFlow.push({
          time: rawCum[lastIdx].time,
          main_wan: roundN((rawCum[lastIdx].raw_yuan + driftPerStep * lastIdx) / 1e4, 1),
          price: rawCum[lastIdx].price,
        });
      }
    }
  }
  let net5d = toNum(f5Snap?.net_5d);
  let net20d = null;
  let net60d = null;
  const f60Lines = fflow60d?.data?.klines || [];
  if (f60Lines.length) {
    let sum60 = 0;
    let sum20 = 0;
    let sum5 = 0;
    const start20 = Math.max(0, f60Lines.length - 20);
    const start5 = Math.max(0, f60Lines.length - 5);
    for (let i = 0; i < f60Lines.length; i++) {
      const val = toNum(String(f60Lines[i]).split(',')[1], 0);
      sum60 += val;
      if (i >= start20) sum20 += val;
      if (i >= start5) sum5 += val;
    }
    net60d = roundN(sum60, 0);
    net20d = roundN(sum20, 0);
    if (net5d === null) net5d = roundN(sum5, 0);
  } else if (Array.isArray(sinaFlow60d) && sinaFlow60d.length) {
    let sum60 = 0;
    let sum20 = 0;
    let sum5 = 0;
    for (let i = 0; i < sinaFlow60d.length; i++) {
      const val = toNum(sinaFlow60d[i]?.r0_net, 0);
      sum60 += val;
      if (i < 20) sum20 += val;
      if (i < 5) sum5 += val;
    }
    net60d = roundN(sum60, 0);
    net20d = roundN(sum20, 0);
    if (net5d === null) net5d = roundN(sum5, 0);
  }
  const latestHolderCount = toNum(shRes?.gdrs?.[0]?.HOLDER_TOTAL_NUM);

  // 4. Northbound (`沪股通/深股通`) Holdings & Share Change + Free-Float Shares
  let northbound = null;
  const n0 = northRes?.result?.data?.[0];
  const n1 = northRes?.result?.data?.[1];
  const hkClearing = (shRes?.sdltgd || []).find((x) => /香港中央结算有限公司/.test(String(x.HOLDER_NAME || '')));
  if (n0 || hkClearing) {
    const shares = toNum(n0?.HOLD_SHARES) ?? toNum(hkClearing?.HOLD_NUM);
    const prevShares = toNum(n1?.HOLD_SHARES);
    const chgShares =
      shares !== null && prevShares !== null
        ? shares - prevShares
        : toNum(hkClearing?.HOLD_NUM_CHANGE);
    northbound = {
      channel: sym.startsWith('sh') ? '沪股通' : '深股通',
      date: String(n0?.TRADE_DATE || hkClearing?.END_DATE || '').slice(0, 10),
      ratio_pct: roundN(toNum(n0?.FREE_SHARES_RATIO ?? hkClearing?.FREE_HOLDNUM_RATIO), 2),
      total_ratio_pct: roundN(toNum(n0?.TOTAL_SHARES_RATIO), 2),
      shares_wan: shares !== null ? roundN(shares / 1e4, 2) : null,
      mcap_yi: n0?.HOLD_MARKET_CAP != null ? roundN(toNum(n0.HOLD_MARKET_CAP, 0) / 1e8, 2) : null,
      change_wan: chgShares !== null ? roundN(chgShares / 1e4, 2) : null,
      change_text:
        chgShares !== null
          ? `${chgShares >= 0 ? '+' : ''}${roundN(chgShares / 1e4, 2)}万股`
          : formatShareChange(hkClearing?.HOLD_NUM_CHANGE),
    };
  }

  let strategicShares = 0;
  for (const h of shRes?.sdltgd || []) {
    const r = toNum(h.FREE_HOLDNUM_RATIO, 0);
    const nm = String(h.HOLDER_NAME || '');
    const stype = String(h.SHARES_TYPE || '');
    if (
      r >= 5.0 &&
      !/香港中央结算|HKSCC|证券投资基金|ETF|社保基金/i.test(nm) &&
      !/H股|境外/i.test(stype)
    ) {
      strategicShares += toNum(h.HOLD_NUM, 0);
    }
  }

  let fundamentals = null;
  const finRows = Array.isArray(finRes?.data) ? finRes.data : [];
  if (finRows.length) {
    const r0 = finRows[0];
    const r0Date = String(r0.REPORT_DATE || '').slice(0, 10);
    const r0Yr = Number(r0Date.slice(0, 4));
    const r0Md = r0Date.slice(5, 10);
    const curRev = toNum(r0.TOTALOPERATEREVE);
    let ttmRev = null;
    if (r0Md === '12-31') {
      ttmRev = curRev;
    } else if (curRev !== null && Number.isFinite(r0Yr)) {
      const prevAnnual = finRows.find((x) => String(x.REPORT_DATE || '').slice(0, 10) === `${r0Yr - 1}-12-31`);
      const prevSameQ = finRows.find((x) => String(x.REPORT_DATE || '').slice(0, 10) === `${r0Yr - 1}-${r0Md}`);
      if (toNum(prevAnnual?.TOTALOPERATEREVE) !== null && toNum(prevSameQ?.TOTALOPERATEREVE) !== null) {
        ttmRev = toNum(prevAnnual.TOTALOPERATEREVE) + curRev - toNum(prevSameQ.TOTALOPERATEREVE);
      } else {
        const qMult = r0Md === '09-30' ? 4 / 3 : r0Md === '06-30' ? 2 : r0Md === '03-31' ? 4 : 1;
        ttmRev = curRev * qMult;
      }
    }
    const totCap = toNum(f5Snap?.total_cap);
    fundamentals = {
      ps_ttm: totCap && ttmRev && ttmRev > 0 ? roundN(totCap / ttmRev, 2) : null,
      eps_ttm: toNum(f5Snap?.eps_ttm) ?? roundN(toNum(r0.EPSTTM ?? r0.EPSJB), 3),
      eps: roundN(toNum(r0.EPSJB), 3),
      bps: roundN(toNum(r0.BPS), 2),
      roe: roundN(toNum(r0.ROEJQ), 2),
      gross_margin: roundN(toNum(r0.XSMLL), 2),
      net_margin: roundN(toNum(r0.XSJLL), 2),
      debt_ratio: roundN(toNum(r0.ZCFZL), 2),
      revenue: curRev !== null ? roundN(curRev, 0) : null,
      rev_yoy: roundN(toNum(r0.TOTALOPERATEREVETZ), 2),
      profit_yoy: roundN(toNum(r0.PARENTNETPROFITTZ), 2),
    };
  } else {
    const cachedF9 = getCachedF9(stateDir, sym, 24 * 3600 * 1000);
    const f0 = cachedF9?.financials?.[0];
    if (f0) {
      fundamentals = {
        ps_ttm: null,
        eps_ttm: f0.eps ?? null,
        eps: f0.eps ?? null,
        bps: f0.bps ?? null,
        roe: f0.roe ?? cachedF9?.overview?.roe ?? null,
        gross_margin: f0.gross_margin ?? cachedF9?.overview?.gross_margin ?? null,
        net_margin: f0.net_margin ?? cachedF9?.overview?.net_margin ?? null,
        debt_ratio: f0.debt_ratio ?? cachedF9?.overview?.debt_ratio ?? null,
        revenue: f0.revenue_yi != null ? roundN(f0.revenue_yi * 1e8, 0) : null,
        rev_yoy: f0.rev_yoy ?? null,
        profit_yoy: f0.profit_yoy ?? null,
      };
    }
  }

  // 5. ETFs & Mutual Funds Holding This Stock (prioritizing tradable on-exchange ETFs/LOFs!)
  const rawFunds = Array.isArray(shRes?.jjcg) ? shRes.jjcg : [];
  const parsedFunds = rawFunds.map((f) => {
    const derive = String(f.FUND_DERIVECODE || '').trim();
    const fcode = String(f.FUND_CODE || f.HOLDER_CODE || '').trim();
    const onExch =
      /\.(SH|SZ)$/i.test(derive) || /^(51|56|58|159|16\d)\d{3,4}$/.test(fcode);
    const fsym = onExch
      ? derive.toUpperCase().endsWith('.SH') || /^(51|56|58)/.test(fcode)
        ? `sh${fcode}`
        : `sz${fcode}`
      : '';
    return {
      code: fcode,
      symbol: fsym,
      name: String(f.HOLDER_NAME || fcode),
      on_exchange: onExch,
      nav_ratio_pct: roundN(toNum(f.NETVALUE_RATIO), 2),
      float_ratio_pct: roundN(toNum(f.FREESHARES_RATIO), 2),
      shares_wan: f.TOTAL_SHARES != null ? roundN(toNum(f.TOTAL_SHARES, 0) / 1e4, 1) : null,
      value_yi: f.HOLD_VALUE != null ? roundN(toNum(f.HOLD_VALUE, 0) / 1e8, 2) : null,
      report_date: String(f.REPORT_DATE || '').slice(0, 10),
    };
  });
  parsedFunds.sort((a, b) => {
    if (a.on_exchange !== b.on_exchange) return a.on_exchange ? -1 : 1;
    return (b.nav_ratio_pct || 0) - (a.nav_ratio_pct || 0);
  });
  const topFunds = parsedFunds.slice(0, 8);
  const etfSyms = topFunds.map((f) => f.symbol).filter(Boolean);
  const etfQuotes = etfSyms.length ? await fetchQuotesMap(etfSyms).catch(() => ({})) : {};
  for (const f of topFunds) {
    if (f.symbol && etfQuotes[f.symbol]) {
      f.last = etfQuotes[f.symbol].last;
      f.change_pct = etfQuotes[f.symbol].change_pct;
    }
  }

  // 6. `短线盯盘` (Short-Term Intraday Tape Anomalies, Big-Order Balance & Key Volume Clusters)
  const lastSpot =
    toNum(kl1d?.quote?.last) ??
    toNum(kl1d?.bars?.[kl1d.bars.length - 1]?.close) ??
    null;
  const limUp = toNum(f5Snap?.limit_up);
  const limDn = toNum(f5Snap?.limit_down);
  let shortTerm = null;
  if (Array.isArray(fullTicks?.ticks) && fullTicks.ticks.length > 0) {
    const bigCut = (toNum(f5Snap?.total_cap, 0) || 0) >= 8e10 ? 500000 : 250000;
    let bigBuyCnt = 0;
    let bigSellCnt = 0;
    let bigBuyAmt = 0;
    let bigSellAmt = 0;
    const tapeEvents = [];
    for (const tk of fullTicks.ticks) {
      const amt = toNum(tk.amount, 0);
      const px = toNum(tk.price);
      const vol = toNum(tk.vol, 0);
      if (amt >= bigCut) {
        if (tk.dir === 'B') {
          bigBuyCnt++;
          bigBuyAmt += amt;
          tapeEvents.push({
            time: String(tk.time || ''),
            tag: amt >= bigCut * 3 ? '主力主买' : '大笔买入',
            bull: true,
            price: px,
            vol,
            amt_wan: roundN(amt / 1e4, 1),
            detail: `${vol}手 · ${roundN(amt / 1e4, 0)}万`,
          });
        } else if (tk.dir === 'S') {
          bigSellCnt++;
          bigSellAmt += amt;
          tapeEvents.push({
            time: String(tk.time || ''),
            tag: amt >= bigCut * 3 ? '主力主卖' : '大笔卖出',
            bull: false,
            price: px,
            vol,
            amt_wan: roundN(amt / 1e4, 1),
            detail: `${vol}手 · ${roundN(amt / 1e4, 0)}万`,
          });
        }
      }
      if (limUp && px && Math.abs(px - limUp) <= 0.005 && amt >= 100000) {
        tapeEvents.push({
          time: String(tk.time || ''),
          tag: tk.dir === 'S' ? '撬开板口' : '触及涨停',
          bull: tk.dir !== 'S',
          price: px,
          vol,
          amt_wan: roundN(amt / 1e4, 1),
          detail: `涨停价 ${px}`,
        });
      }
    }
    // Detect rapid 3-minute momentum surges/drops from 1m bars
    const b1m = Array.isArray(kl1d?.bars) ? kl1d.bars : [];
    for (let i = 3; i < b1m.length; i += 3) {
      const c0 = toNum(b1m[i - 3]?.close);
      const c1 = toNum(b1m[i]?.close);
      if (!c0 || !c1 || c0 <= 0) continue;
      const dpct = ((c1 - c0) / c0) * 100;
      if (Math.abs(dpct) >= 1.15) {
        const hm = String(b1m[i].day || b1m[i].full_time || '').slice(-5);
        tapeEvents.push({
          time: `${hm}:00`,
          tag: dpct > 0 ? '快速拉升' : '快速回落',
          bull: dpct > 0,
          price: c1,
          vol: toNum(b1m[i]?.volume, 0),
          amt_wan: null,
          detail: `3分钟 ${dpct > 0 ? '+' : ''}${roundN(dpct, 2)}%`,
        });
      }
    }
    tapeEvents.sort((a, b) => String(b.time).localeCompare(String(a.time)));
    const rawLevels = Array.isArray(fullTicks.price_levels) ? fullTicks.price_levels : [];
    const topLevels = [...rawLevels]
      .sort((a, b) => (toNum(b.vol, 0) || 0) - (toNum(a.vol, 0) || 0))
      .slice(0, 6)
      .sort((a, b) => (toNum(b.price, 0) || 0) - (toNum(a.price, 0) || 0))
      .map((lv) => {
        const lpx = toNum(lv.price);
        return {
          price: lpx,
          vol: toNum(lv.vol, 0),
          buy_vol: toNum(lv.buy_vol, 0),
          sell_vol: toNum(lv.sell_vol, 0),
          ratio_pct: roundN(toNum(lv.ratio_pct, 0), 1),
          role: lastSpot && lpx ? (lpx <= lastSpot ? '支撑' : '压力') : '密集',
        };
      });
    shortTerm = {
      threshold_wan: roundN(bigCut / 1e4, 0),
      big_buy_count: bigBuyCnt,
      big_sell_count: bigSellCnt,
      big_buy_wan: roundN(bigBuyAmt / 1e4, 0),
      big_sell_wan: roundN(bigSellAmt / 1e4, 0),
      big_net_wan: roundN((bigBuyAmt - bigSellAmt) / 1e4, 0),
      events: tapeEvents.slice(0, 18),
      key_levels: topLevels,
    };
  }

  // 7. `涨停雷达` (Limit-Up Radar: Distance to Limit, Seal Strength & 1-Year Limit-Up Gene)
  let limitRadar = null;
  {
    let db1D = stateDir ? queryOhlcvBars(stateDir, sym, '1D', 'qfq', { limit: 255 })?.bars : null;
    if (!Array.isArray(db1D) || db1D.length < 15) {
      const pulled1D = await fetchKline(sym, {
        period: '1D',
        days: 255,
        adj: 'qfq',
        include_f5: false,
        state_dir: stateDir,
      }).catch(() => null);
      db1D = pulled1D?.bars || [];
    }
    const limRatio = /^bj/.test(sym)
      ? 0.30
      : /^(sh68[89]|sz30[01])/.test(sym)
        ? 0.20
        : /ST/i.test(String(kl1d?.name || ''))
          ? 0.05
          : 0.10;
    let ztCount1y = 0;
    let touchCount1y = 0;
    let maxStreak = 0;
    let curStreak = 0;
    let runStreak = 0;
    let lastZtDate = '';
    let ampSum20 = 0;
    let ampCnt20 = 0;
    let maxGain20 = null;
    const nD = Array.isArray(db1D) ? db1D.length : 0;
    const start20 = Math.max(1, nD - 20);
    for (let i = 1; i < nD; i++) {
      const pc = toNum(db1D[i - 1]?.close);
      const hi = toNum(db1D[i]?.high);
      const lo = toNum(db1D[i]?.low);
      const cl = toNum(db1D[i]?.close);
      if (!pc || pc <= 0 || !cl) continue;
      const ztPx = roundN(pc * (1 + limRatio), isCnEtf ? 3 : 2);
      const touched = isCnA && hi !== null && ztPx !== null && hi >= ztPx - 0.01;
      const sealed = isCnA && ztPx !== null && cl >= ztPx - 0.01;
      if (touched) touchCount1y++;
      if (sealed) {
        ztCount1y++;
        runStreak++;
        if (runStreak > maxStreak) maxStreak = runStreak;
        lastZtDate = String(db1D[i]?.day || '');
      } else {
        runStreak = 0;
      }
      if (i === nD - 1) curStreak = runStreak;
      if (i >= start20) {
        if (hi !== null && lo !== null && hi >= lo) {
          ampSum20 += ((hi - lo) / pc) * 100;
          ampCnt20++;
        }
        const gpct = ((cl - pc) / pc) * 100;
        if (maxGain20 === null || gpct > maxGain20) maxGain20 = gpct;
      }
    }
    const zbCount1y = Math.max(0, touchCount1y - ztCount1y);
    const bid1Vol = toNum(f5Snap?.bids?.[0]?.vol, 0);
    const isZtNow = Boolean(limUp && lastSpot && Math.abs(lastSpot - limUp) <= 0.005);
    const sealWan = isZtNow && bid1Vol > 0 && limUp ? roundN((bid1Vol * 100 * limUp) / 1e4, 0) : 0;
    const hotBoards = [...boards]
      .filter((b) => b.change_pct !== null && b.kind !== 'index')
      .sort((a, b) => (b.change_pct || -99) - (a.change_pct || -99))
      .slice(0, 4);
    limitRadar = {
      limit_rule: f5Snap?.limit_rule || (isCnA ? `±${Math.round(limRatio * 100)}%` : '无涨跌幅限制'),
      limit_up: limUp,
      limit_down: limDn,
      dist_up_pct: limUp && lastSpot && lastSpot > 0 ? roundN(((limUp - lastSpot) / lastSpot) * 100, 2) : null,
      dist_down_pct: limDn && lastSpot && lastSpot > 0 ? roundN(((lastSpot - limDn) / lastSpot) * 100, 2) : null,
      is_zt_now: isZtNow,
      seal_lots: isZtNow ? bid1Vol : 0,
      seal_wan: sealWan,
      zt_count_1y: ztCount1y,
      zb_count_1y: zbCount1y,
      seal_rate_pct: touchCount1y > 0 ? roundN((ztCount1y / touchCount1y) * 100, 1) : null,
      max_streak_1y: maxStreak,
      cur_streak: curStreak,
      last_zt_date: lastZtDate || '近一年无',
      avg_amp_20d: ampCnt20 > 0 ? roundN(ampSum20 / ampCnt20, 2) : null,
      max_gain_20d: maxGain20 !== null ? roundN(maxGain20, 2) : null,
      hot_boards: hotBoards,
    };
  }

  const out = {
    schema: 6,
    symbol: sym,
    trade_date: expectedTd,
    boards,
    industry_boards: industryBoards,
    region_boards: regionBoards,
    concept_boards: conceptBoards,
    index_boards: indexBoards,
    live_peers: livePeers,
    leader_peer: leaderPeer,
    risk_hints: riskHints,
    intraday_flow: intradayFlow,
    net_5d: net5d,
    net_20d: net20d,
    net_60d: net60d,
    holder_count: latestHolderCount,
    strategic_shares: strategicShares > 0 ? strategicShares : null,
    fundamentals,
    northbound,
    fund_holders: topFunds,
    short_term: shortTerm,
    limit_radar: limitRadar,
  };
  if (
    boards.length > 0 ||
    intradayFlow.length > 0 ||
    net60d != null ||
    fundamentals != null ||
    limitRadar != null ||
    livePeers.length > 0 ||
    northbound ||
    topFunds.length > 0
  ) {
    upsertSecurityFundamentals(stateDir, sym, {
      fundamentals,
      boards,
      industry: industryBoards[0]?.name || '',
    });
  }
  return cacheSet(ckey, out);
}

async function fetchF9Profile(rawSymbol, stateDir = getDefaultStateDir()) {
  const sym = await resolveSymbol(rawSymbol);
  const ckey = `f9:${sym}`;
  const cached = cacheGet(ckey, 45000);
  if (cached) return cached;
  return dedupeInflight(`inflight:f9:${sym}`, async () => {
    const cached2 = cacheGet(ckey, 45000);
    if (cached2) return cached2;
    return _fetchF9ProfileInner(sym, ckey, stateDir);
  });
}

async function _fetchF9ProfileInner(sym, ckey, stateDir) {
  const sqlF9 =
    getCachedF9(stateDir, sym, isCnPostCloseSettled() ? 18 * 3600 * 1000 : 12 * 60 * 1000) ||
    getCachedDataset(stateDir, ckey, {
      maxAgeMs: isCnPostCloseSettled() ? 18 * 3600 * 1000 : 12 * 60 * 1000,
    })?.payload ||
    null;
  if (
    sqlF9?.schema >= 4 &&
    sqlF9?.overview &&
    (sqlF9.financials?.length || sqlF9.segments?.length || sqlF9.shareholders?.length)
  ) {
    const needBrief =
      !Array.isArray(sqlF9.boards) ||
      (!sqlF9.boards.length && /^(sh|sz|bj)\d{6}$/.test(sym) && !/^(sh000|sz399|bj899)/.test(sym));
    const [qmap, brPatch] = await Promise.all([
      fetchQuotesMap([sym]).catch(() => ({})),
      needBrief ? fetchStockDeepBrief(sym, stateDir).catch(() => null) : Promise.resolve(null),
    ]);
    const liveQ = qmap[sym] || sqlF9.quote;
    const merged = {
      ...sqlF9,
      quote: liveQ,
      boards: brPatch?.boards?.length ? brPatch.boards : sqlF9.boards || [],
      industry_boards: brPatch?.industry_boards?.length ? brPatch.industry_boards : sqlF9.industry_boards || [],
      region_boards: brPatch?.region_boards?.length ? brPatch.region_boards : sqlF9.region_boards || [],
      concept_boards: brPatch?.concept_boards?.length ? brPatch.concept_boards : sqlF9.concept_boards || [],
      index_boards: brPatch?.index_boards?.length ? brPatch.index_boards : sqlF9.index_boards || [],
      northbound: brPatch?.northbound || sqlF9.northbound || null,
      fund_holders: brPatch?.fund_holders?.length ? brPatch.fund_holders : sqlF9.fund_holders || [],
      overview: {
        ...sqlF9.overview,
        total_cap_yi: liveQ?.mcap_yi ?? sqlF9.overview.total_cap_yi,
        pe_ttm: sqlF9.overview.pe_ttm ?? liveQ?.pe ?? null,
      },
    };
    if (brPatch?.boards?.length) {
      putCachedF9(stateDir, sym, merged);
    }
    return cacheSet(ckey, merged);
  }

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
    fetchF5Snapshot(sym, null, stateDir),
    fetchKline(sym, { period: '1D', days: 750, adj: 'qfq', include_f5: false, state_dir: stateDir }).catch(() => null),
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
  let reportConsensus = null;

  if (isCnA) {
    const [surv, fin, biz, sh, fflow, ann, repBundle] = await Promise.all([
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
        `https://np-anotice-stock.eastmoney.com/api/security/ann?sr=-1&page_size=14&page_index=1&ann_type=A&stock_list=${raw6}`,
        { headers: EM_HEADERS, timeoutMs: 4000 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchSellSideReports(raw6),
    ]);
    reports = repBundle?.items || [];
    reportConsensus = repBundle?.consensus || null;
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
    announcements = (ann?.data?.list || []).slice(0, 14).map((a) => ({
      date: String(a.notice_date || '').slice(0, 10),
      title: String(a.title || ''),
      code: String(a.art_code || ''),
      column: a.columns?.[0]?.column_name || '公告',
      url: a.art_code ? `https://data.eastmoney.com/notices/detail/${raw6}/${a.art_code}.html` : '',
    }));
  } else if (isHkEq) {
    const [hkProf, hkCore, hkFin, hkSh, hkAnn] = await Promise.all([
      fetchText(`https://emweb.securities.eastmoney.com/PC_HKF10/CompanyProfile/PageAjax?code=${hk5}`, {
        headers: EM_HEADERS,
        timeoutMs: 4500,
      })
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchText(`https://emweb.securities.eastmoney.com/PC_HKF10/CoreReading/PageAjax?code=${hk5}`, {
        headers: EM_HEADERS,
        timeoutMs: 3500,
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
    const gszl = hkProf?.gszl || hkCore?.gszl || {};
    const zqzl = hkProf?.zqzl || hkCore?.zqzl || {};
    overview = {
      ...overview,
      org_name: gszl.gsmc || gszl.ywmc || overview.org_name,
      industry: gszl.sshy || overview.industry || '港股主板',
      region: gszl.zcd || '中国香港',
      chairman: gszl.dsz || '',
      secretary: gszl.gsms || '',
      employees: toNum(String(gszl.ygrs || gszl.gyrs || '').replace(/,/g, '')),
      list_date: zqzl.ssrq ? String(zqzl.ssrq).split(' ')[0].replace(/\//g, '-') : '',
      website: gszl.gswz || '',
      profile: String(gszl.gsjs || gszl.gsjj || hkCore?.ywhg?.des || '').trim(),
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
      overview.roe = roundN(toNum(latestFin0.ROE_AVG ?? latestFin0.ROE_YEARLY), 2) ?? overview.roe;
      overview.gross_margin = roundN(toNum(latestFin0.GROSS_PROFIT_RATIO), 2) ?? overview.gross_margin;
      overview.net_margin = roundN(toNum(latestFin0.NET_PROFIT_RATIO), 2) ?? overview.net_margin;
      overview.debt_ratio = roundN(toNum(latestFin0.DEBT_ASSET_RATIO), 2) ?? overview.debt_ratio;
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
    const [usOrg, usFin, usVal, yhSearch] = await Promise.all([
      fetchText(
        `https://datacenter.eastmoney.com/securities/api/data/v1/get?reportName=RPT_USF10_INFO_ORGPROFILE&columns=ALL&filter=(SECURITY_CODE%3D%22${encodeURIComponent(usTicker)}%22)&pageNumber=1&pageSize=1&source=SECURITIES&client=PC`,
        { headers: EM_HEADERS, timeoutMs: 3500 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchText(
        `https://datacenter.eastmoney.com/securities/api/data/v1/get?reportName=RPT_USF10_FN_GMAININDICATOR&columns=ALL&filter=(SECURITY_CODE%3D%22${encodeURIComponent(usTicker)}%22)&pageNumber=1&pageSize=8&sortTypes=-1&sortColumns=REPORT_DATE&source=SECURITIES&client=PC`,
        { headers: EM_HEADERS, timeoutMs: 3500 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchText(
        `https://datacenter.eastmoney.com/securities/api/data/v1/get?reportName=RPT_USF10_DATA_MAININDICATOR&columns=ALL&filter=(SECURITY_CODE%3D%22${encodeURIComponent(usTicker)}%22)&pageNumber=1&pageSize=1&sortTypes=-1&sortColumns=REPORT_DATE&source=SECURITIES&client=PC`,
        { headers: EM_HEADERS, timeoutMs: 3000, retries: 0 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
      fetchText(
        `https://query2.finance.yahoo.com/v1/finance/search?q=${encodeURIComponent(usTicker)}&quotesCount=0&newsCount=8`,
        { timeoutMs: 1200, retries: 0 }
      )
        .then((t) => JSON.parse(t))
        .catch(() => null),
    ]);
    const org0 = usOrg?.result?.data?.[0] || {};
    const finRows = usFin?.result?.data || [];
    const uf0 = finRows[0] || {};
    const uv0 = usVal?.result?.data?.[0] || {};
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
        uv0.TOTAL_MARKET_CAP != null
          ? roundN(toNum(uv0.TOTAL_MARKET_CAP, 0) / 1e8, 1)
          : overview.total_cap_yi,
      pe_ttm: overview.pe_ttm ?? roundN(toNum(uv0.PE_TTM), 2),
      pb: overview.pb ?? roundN(toNum(uv0.PB), 2),
      roe: roundN(toNum(uf0.ROE_AVG), 2) ?? overview.roe,
      gross_margin: roundN(toNum(uf0.GROSS_PROFIT_RATIO ?? uv0.SALE_GPR), 2) ?? overview.gross_margin,
      net_margin: roundN(toNum(uf0.NET_PROFIT_RATIO ?? uv0.SALE_NPR), 2) ?? overview.net_margin,
      debt_ratio: roundN(toNum(uf0.DEBT_ASSET_RATIO ?? uv0.DEBT_ASSET_RATIO), 2) ?? overview.debt_ratio,
    };
    financials = finRows.slice(0, 8).map((r) => ({
      report: String(r.REPORT_DATA_TYPE || r.REPORT_TYPE || String(r.REPORT_DATE || '').slice(0, 10)).replace(/\s+/g, ''),
      revenue_yi: r.OPERATE_INCOME != null ? roundN(toNum(r.OPERATE_INCOME, 0) / 1e8, 2) : null,
      rev_yoy: roundN(toNum(r.OPERATE_INCOME_YOY), 2),
      profit_yi: r.PARENT_HOLDER_NETPROFIT != null ? roundN(toNum(r.PARENT_HOLDER_NETPROFIT, 0) / 1e8, 2) : null,
      profit_yoy: roundN(toNum(r.PARENT_HOLDER_NETPROFIT_YOY), 2),
      roe: roundN(toNum(r.ROE_AVG), 2),
      gross_margin: roundN(toNum(r.GROSS_PROFIT_RATIO), 2),
      net_margin: roundN(toNum(r.NET_PROFIT_RATIO), 2),
      debt_ratio: roundN(toNum(r.DEBT_ASSET_RATIO), 2),
      eps: roundN(toNum(r.BASIC_EPS), 3),
      bps: null,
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

  const [deepBrief, newsItems] = await Promise.all([
    fetchStockDeepBrief(sym, stateDir).catch(() => null),
    fetchStockNews(sym, overview.name || quote.name || '', stateDir).catch(() => []),
  ]);

  const out = {
    schema: 5,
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
    news: newsItems,
    announcements,
    reports,
    report_consensus: reportConsensus,
    peers,
    boards: deepBrief?.boards || [],
    industry_boards: deepBrief?.industry_boards || [],
    region_boards: deepBrief?.region_boards || [],
    concept_boards: deepBrief?.concept_boards || [],
    index_boards: deepBrief?.index_boards || [],
    northbound: deepBrief?.northbound || null,
    fund_holders: deepBrief?.fund_holders || [],
    short_term: deepBrief?.short_term || null,
    limit_radar: deepBrief?.limit_radar || null,
  };
  if (!financials.length && !segments.length && !shareholders.length && !valuationBand) {
    const stale = lastGoodGet(ckey) || getCachedF9(stateDir, sym, 0) || getCachedDataset(stateDir, ckey)?.payload;
    if (stale && (stale.financials?.length || stale.segments?.length)) {
      return { ...stale, quote, f5: f5 || stale.f5 };
    }
  }
  putCachedF9(stateDir, sym, out);
  if (Array.isArray(announcements) && announcements.length) {
    upsertSecurityFilings(stateDir, sym, 'announcement', announcements);
  }
  if (Array.isArray(reports) && reports.length) {
    upsertSecurityFilings(stateDir, sym, 'report', reports);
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
      const seedEnts = [];
      for (const st of it.stockList || []) {
        const sc = normalizeSync(st.code || st);
        if (sc) seedEnts.push({ symbol: sc, name: st.name || sc });
      }
      const entities = extractMentionedEntities(`${title} ${body}`, seedEnts);
      const related = entities.map((e) => e.symbol);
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
        related_symbols: related.slice(0, 4),
        related_entities: entities.slice(0, 4),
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
        const entities = extractMentionedEntities(`${title} ${body}`);
        const related = entities.map((e) => e.symbol);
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
          symbol: related[0] || '',
          related_symbols: related.slice(0, 4),
          related_entities: entities.slice(0, 4),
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
  8201: { label: '火箭发射', bull: true,  cat: 'surge' },
  8202: { label: '快速反弹', bull: true,  cat: 'surge' },
  8193: { label: '大笔买入', bull: true,  cat: 'big_order' },
  4:    { label: '封涨停板', bull: true,  cat: 'limit' },
  32:   { label: '打开跌停', bull: true,  cat: 'limit' },
  64:   { label: '有大买盘', bull: true,  cat: 'big_order' },
  8207: { label: '竞价上涨', bull: true,  cat: 'surge' },
  8209: { label: '高开5日线', bull: true, cat: 'surge' },
  8211: { label: '向上缺口', bull: true,  cat: 'surge' },
  8213: { label: '60日新高', bull: true,  cat: 'surge' },
  8215: { label: '60日大幅上涨', bull: true, cat: 'surge' },
  8204: { label: '加速下跌', bull: false, cat: 'surge' },
  8203: { label: '高台跳水', bull: false, cat: 'surge' },
  8194: { label: '大笔卖出', bull: false, cat: 'big_order' },
  8:    { label: '封跌停板', bull: false, cat: 'limit' },
  16:   { label: '打开涨停', bull: false, cat: 'limit' },
  128:  { label: '有大卖盘', bull: false, cat: 'big_order' },
  8208: { label: '竞价下跌', bull: false, cat: 'surge' },
  8212: { label: '向下缺口', bull: false, cat: 'surge' },
  8214: { label: '60日新低', bull: false, cat: 'surge' },
};

async function fetchMarketRadar(filterSym = '', opts = {}) {
  const effStateDir = opts.stateDir || getDefaultStateDir();
  const rawScope = String(opts.scope || 'all').trim();
  const isGroupScope = rawScope.startsWith('group:');
  const scope =
    ['all', 'watchlist', 'holdings', 'symbol'].includes(rawScope) || isGroupScope
      ? rawScope
      : 'all';
  const category = ['all', 'big_order', 'surge', 'limit'].includes(opts.category)
    ? opts.category
    : 'all';
  const ckey = 'review:radar_v2';
  let base = cacheGet(ckey, 5000);
  if (!base) {
    let items = [];
    try {
      const types = Object.keys(RADAR_TYPE_MAP).join(',');
      const u = `https://push2ex.eastmoney.com/getAllStockChanges?type=${types}&ut=7eea3edcaed734bea9cbfc24409ed989&pageindex=0&pagesize=140&dpt=wzchanges`;
      const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 4000 }));
      items = (j?.data?.allstock || []).map((it, idx) => {
        const code = String(it.c || '');
        const m = Number(it.m);
        const sym = m === 1 ? `sh${code}` : /^(920|8|4)/.test(code) ? `bj${code}` : `sz${code}`;
        const meta = RADAR_TYPE_MAP[Number(it.t)] || { label: '盘口异动', bull: true, cat: 'surge' };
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
          category: meta.cat,
          bull: meta.bull,
          detail,
        };
      });
    } catch {
      items = lastGoodGet(ckey)?.items || [];
    }
    base = cacheSet(ckey, { kind: 'radar', count: items.length, items });
    if (items.length) lastGoodSet(ckey, base);
  }

  let scopedItems = base.items || [];
  const allWatchList = [
    ...new Set([
      ...loadWatchlist(effStateDir),
      ...loadRealHoldingsRaw(effStateDir).map((h) => normalizeSync(h?.symbol)).filter(Boolean),
    ]),
  ];
  const wlSet = new Set(allWatchList.map((s) => String(s || '').toLowerCase()));

  let targetList = [];
  if (Array.isArray(opts.symbols) && opts.symbols.length) {
    targetList = [...new Set(opts.symbols.map((s) => normalizeSync(s) || String(s || '').trim()).filter(Boolean))];
  } else if (scope === 'holdings') {
    targetList = [...new Set(loadRealHoldingsRaw(effStateDir).map((h) => normalizeSync(h?.symbol)).filter(Boolean))];
  } else if (isGroupScope) {
    const gid = scope.slice(6);
    const grps = loadWatchlistGroups(effStateDir);
    const hitG = grps.find((g) => String(g?.id || '') === gid || String(g?.name || '') === gid);
    targetList = [...new Set((hitG?.symbols || []).map((s) => normalizeSync(s) || String(s || '').trim()).filter(Boolean))];
  } else if (scope === 'watchlist') {
    targetList = Array.isArray(opts.watchSymbols) && opts.watchSymbols.length ? opts.watchSymbols : allWatchList;
  }

  if (scope === 'symbol' && filterSym) {
    const clean = String(filterSym).toLowerCase();
    scopedItems = scopedItems.filter((x) => x.symbol.toLowerCase() === clean);
  } else if (scope === 'watchlist' || scope === 'holdings' || isGroupScope) {
    const targetSet = new Set(targetList.map((s) => String(s || '').toLowerCase()));
    scopedItems = scopedItems.filter((x) => targetSet.has(x.symbol.toLowerCase()));
    if (targetList.length > 0) {
      const qm = await fetchQuotesMap(targetList).catch(() => ({}));
      const seenSyms = new Set(scopedItems.map((x) => x.symbol.toLowerCase()));
      const derived = [];
      for (const sym of targetList) {
        if (seenSyms.has(sym.toLowerCase())) continue;
        const q = qm[sym];
        if (!q || !(toNum(q.last) > 0)) continue;
        const last = toNum(q.last, 0);
        const high = toNum(q.high, 0);
        const low = toNum(q.low, 0);
        const prev = toNum(q.prev_close, 0);
        const pct = toNum(q.change_pct, 0);
        const spd = toNum(q.speed_pct, 0);
        const vr = toNum(q.vol_ratio, 0);
        const flow = toNum(q.main_inflow, 0);
        const amp = prev > 0 && high > 0 && low > 0 ? ((high - low) / prev) * 100 : 0;
        let tag = '';
        let cat = 'surge';
        let bull = pct >= 0;
        let score = Math.abs(pct);
        let detail = `${pct >= 0 ? '+' : ''}${roundN(pct, 2)}%`;
        if (Math.abs(pct) >= 9.5) {
          tag = pct > 0 ? '冲击涨停' : '触及跌停';
          cat = 'limit';
          bull = pct > 0;
          score = 50 + Math.abs(pct);
        } else if (Math.abs(flow) >= 3.5e7) {
          tag = flow > 0 ? '主力大买' : '主力大卖';
          cat = 'big_order';
          bull = flow > 0;
          score = 30 + Math.abs(flow) / 1e7;
          detail = `${flow > 0 ? '+' : ''}${roundN(flow / 1e8, 2)}亿 · ${pct >= 0 ? '+' : ''}${roundN(pct, 2)}%`;
        } else if (Math.abs(spd) >= 0.3) {
          tag = spd > 0 ? '盘中急拉' : '盘中急挫';
          cat = 'surge';
          bull = spd > 0;
          score = 25 + Math.abs(spd) * 10;
          detail = `涨速${spd >= 0 ? '+' : ''}${roundN(spd, 2)}% · ${detail}`;
        } else if (vr >= 1.35 || Math.abs(pct) >= 1.6) {
          tag = pct >= 0 ? '放量异动' : '放量承压';
          cat = vr >= 1.55 ? 'big_order' : 'surge';
          bull = pct >= 0;
          score = 15 + vr * 3 + Math.abs(pct);
          detail = vr > 0 ? `量比${roundN(vr, 2)} · ${detail}` : detail;
        } else if (amp >= 2.5 && high > low && (last >= high * 0.998 || last <= low * 1.002)) {
          const nearHigh = last >= high * 0.998;
          tag = nearHigh ? '逼近日高' : '逼近日低';
          cat = 'surge';
          bull = nearHigh;
          score = 8 + amp;
          detail = `振幅${roundN(amp, 2)}% · ${detail}`;
        } else if ((isGroupScope || scope === 'holdings') && Math.abs(pct) >= 0.6) {
          tag = pct > 0 ? '组内领涨' : '组内走弱';
          cat = 'surge';
          bull = pct > 0;
          score = Math.abs(pct);
        }
        if (tag) {
          derived.push({
            id: `grp-${sym}-${q.time || 'now'}`,
            time: String(q.time || new Date().toTimeString().slice(0, 8)).slice(0, 8),
            symbol: sym,
            code: sym.replace(/^(sh|sz|bj|hk|yh_|hf_|nf_)/i, ''),
            name: String(q.name || sym),
            tag,
            category: cat,
            bull,
            detail,
            in_watchlist: wlSet.has(sym.toLowerCase()),
            _score: score,
          });
        }
      }
      derived.sort((a, b) => b._score - a._score);
      scopedItems = [...scopedItems, ...derived.map(({ _score, ...rest }) => rest)];
    }
  }

  for (const it of scopedItems) {
    if (it.in_watchlist === undefined) {
      it.in_watchlist = wlSet.has(String(it.symbol || '').toLowerCase());
    }
  }

  const filtered =
    category === 'all'
      ? scopedItems
      : scopedItems.filter((x) => (x.category || 'surge') === category);
  const bullCount = filtered.filter((x) => x.bull).length;
  const bearCount = filtered.length - bullCount;
  const bigCount = filtered.filter((x) => x.category === 'big_order').length;
  const cleanSym = filterSym ? String(filterSym).toLowerCase() : '';

  return {
    kind: 'radar',
    scope,
    category,
    count: filtered.length,
    bull_count: bullCount,
    bear_count: bearCount,
    big_order_count: bigCount,
    items: filtered,
    symbol_items: cleanSym
      ? (base.items || []).filter((x) => x.symbol.toLowerCase() === cleanSym)
      : [],
  };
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
    UDI: { cat: '汇率与美元', sym: 'yh_DX-Y.NYB' },
    USDCNH: { cat: '汇率与美元', sym: 'yh_USDCNH=X' },
    EURUSD: { cat: '汇率与美元', sym: 'yh_EURUSD=X' },
    USDJPY: { cat: '汇率与美元', sym: 'yh_USDJPY=X' },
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

async function fetchHotlistReview(stateDir = getDefaultStateDir(), opts = {}) {
  const subMkt = ['cn', 'hk', 'us'].includes(String(opts.market || '').toLowerCase())
    ? String(opts.market).toLowerCase()
    : 'cn';
  const rankType = String(opts.rank_type || 'hot').toLowerCase() === 'soar' ? 'soar' : 'hot';
  const ckey = `review:hotlist:${subMkt}:${rankType}`;
  const hit = !opts.force ? cacheGet(ckey, 15000) : null;
  if (hit) return hit;

  const settledTd = resolveSettledTradeDate(stateDir, 'sh000001');
  if (!opts.force && subMkt === 'cn' && isCnPostCloseSettled()) {
    const snap = getMarketDailySnapshot(stateDir, settledTd, ckey, 4 * 3600 * 1000);
    if (snap && Array.isArray(snap.rows) && snap.rows.length > 0) {
      const snapOut = {
        kind: 'hotlist',
        market: subMkt,
        rank_type: rankType,
        date: snap.trade_date || settledTd,
        updated_at: new Date(snap.updated_at || Date.now()).toTimeString().slice(0, 8),
        ...(snap.summary || {}),
        count: snap.rows.length,
        from_local_snapshot: true,
        rows: snap.rows,
      };
      return cacheSet(ckey, snapOut);
    }
  }

  const wlSet = new Set(loadWatchlist(stateDir));
  let rows = [];

  if (subMkt === 'cn') {
    let rankItems = [];
    try {
      const fetchRankPage = (pageNo) =>
        fetchText('https://emappdata.eastmoney.com/stockrank/getAllCurrentList', {
          method: 'POST',
          headers: { ...EM_HEADERS, 'Content-Type': 'application/json' },
          body: JSON.stringify({
            appId: 'appId01',
            globalId: '786e4c21-70dc-435a-93bb-38',
            marketType: '',
            pageNo,
            pageSize: rankType === 'soar' ? 100 : 60,
          }),
          timeoutMs: 3800,
        }).then((t) => JSON.parse(t)?.data || []);
      if (rankType === 'soar') {
        const [p1, p2] = await Promise.all([
          fetchRankPage(1).catch(() => []),
          fetchRankPage(2).catch(() => []),
        ]);
        rankItems = [...p1, ...p2];
      } else {
        rankItems = await fetchRankPage(1);
      }
    } catch { /* fallback below */ }

    if (Array.isArray(rankItems) && rankItems.length) {
      let parsed = rankItems
        .map((it, idx) => {
          const raw = String(it.sc || '').trim().toUpperCase();
          const m = raw.match(/^(SH|SZ|BJ)(\d{6})$/);
          const sym = m ? `${m[1].toLowerCase()}${m[2]}` : normalizeSync(raw);
          if (!sym) return null;
          return {
            symbol: sym,
            code: m ? m[2] : sym.replace(/^[a-z]+/i, ''),
            hot_rank: Number(it.rk) || idx + 1,
            rank: Number(it.rk) || idx + 1,
            rank_change: toNum(it.hisRc, 0) || 0,
          };
        })
        .filter(Boolean);
      if (rankType === 'soar') {
        parsed.sort((a, b) => (b.rank_change - a.rank_change) || (a.hot_rank - b.hot_rank));
        parsed = parsed.slice(0, 60).map((it, idx) => ({ ...it, rank: idx + 1 }));
      } else {
        parsed = parsed.slice(0, 60);
      }
      const syms = parsed.map((x) => x.symbol);
      const [qmap, radar] = await Promise.all([
        fetchQuotesMap(syms).catch(() => ({})),
        fetchMarketRadar('', { stateDir, scope: 'all', category: 'all' }).catch(() => null),
      ]);
      const radarBySym = new Map();
      for (const r of radar?.items || []) {
        if (r.symbol && !radarBySym.has(r.symbol)) {
          radarBySym.set(r.symbol, `${r.tag}${r.detail ? ` (${r.detail})` : ''}`);
        }
      }
      rows = parsed
        .map((p) => {
          const q = qmap[p.symbol] || {};
          const pct = toNum(q.change_pct, 0) || 0;
          const turn = toNum(q.turnover_pct);
          const amtRaw = toNum(q.amount);
          const amtYi = amtRaw ? roundN(amtRaw / 1e8, 2) : null;
          const flowWan = q.main_inflow != null ? roundN(toNum(q.main_inflow, 0) / 1e4, 0) : null;
          const cat =
            radarBySym.get(p.symbol) ||
            (pct >= 9.7 ? '封死涨停 · 全场人气焦点' :
             p.rank_change >= 20 ? `热度飙升 ↑${p.rank_change} 名 (总榜#${p.hot_rank})` :
             flowWan && flowWan >= 10000 ? `主力净买 +${roundN(flowWan / 1e4, 2)}亿` :
             turn && turn >= 15 ? `高换手活跃 (${turn}%)` :
             q.industry ? `${q.industry}人气前排` : '高关注活跃股');
          return {
            rank: p.rank,
            hot_rank: p.hot_rank,
            rank_change: p.rank_change,
            symbol: p.symbol,
            code: p.code,
            name: q.name || p.symbol,
            market: 'CN',
            industry: q.industry || '—',
            last: toNum(q.last),
            change_pct: pct,
            amount: amtRaw,
            amount_yi: amtYi,
            turnover_pct: turn,
            mcap_yi: q.mcap_yi ?? (q.total_cap ? roundN(q.total_cap / 1e8, 1) : null),
            tag: cat,
            catalyst: cat,
            in_watchlist: wlSet.has(p.symbol),
          };
        })
        .filter((r) => r.last !== null);
    }
    if (!rows.length) {
      const fb = await fetchSinaScreenerFallback(rankType === 'soar' ? 'cn_gainers' : 'cn_active');
      rows = fb.slice(0, 50).map((r, idx) => {
        const cat = r.amount_yi ? `成交额 ${r.amount_yi} 亿 · 资金活跃` : '市场活跃标的';
        return {
          rank: idx + 1,
          hot_rank: idx + 1,
          rank_change: rankType === 'soar' ? Math.max(8, 65 - idx) : 0,
          symbol: r.symbol,
          code: r.code,
          name: r.name,
          market: 'CN',
          industry: r.industry || '沪深活跃',
          last: r.last,
          change_pct: r.change_pct,
          amount: r.amount ?? (r.amount_yi ? Math.round(r.amount_yi * 1e8) : null),
          amount_yi: r.amount_yi,
          turnover_pct: r.turnover_pct,
          mcap_yi: r.mcap_yi,
          tag: cat,
          catalyst: cat,
          in_watchlist: wlSet.has(r.symbol),
        };
      });
    }
  } else if (subMkt === 'hk') {
    const hkRows = await fetchSinaScreenerFallback('hk_hot');
    const sortedHk = rankType === 'soar'
      ? [...hkRows].sort((a, b) => (b.change_pct ?? -999) - (a.change_pct ?? -999))
      : hkRows;
    rows = sortedHk.slice(0, 50).map((r, idx) => {
      const cat =
        Math.abs(r.change_pct || 0) >= 4
          ? `日内异动 ${r.change_pct >= 0 ? '+' : ''}${r.change_pct}% · 成交 ${r.amount_yi ?? '—'} 亿`
          : `南向与港股成交核心 (${r.amount_yi ?? '—'} 亿)`;
      return {
        rank: idx + 1,
        hot_rank: idx + 1,
        rank_change: rankType === 'soar' ? Math.max(4, 38 - idx) : 0,
        symbol: r.symbol,
        code: r.code,
        name: r.name,
        market: 'HK',
        industry: r.industry || '港股核心',
        last: r.last,
        change_pct: r.change_pct,
        amount: r.amount ?? (r.amount_yi ? Math.round(r.amount_yi * 1e8) : null),
        amount_yi: r.amount_yi,
        turnover_pct: r.turnover_pct,
        mcap_yi: r.mcap_yi,
        tag: cat,
        catalyst: cat,
        in_watchlist: wlSet.has(r.symbol),
      };
    });
  } else {
    const usBase = await fetchSinaScreenerFallback('us_hot');
    const topUs = usBase.slice(0, 45);
    const qmap = await fetchQuotesMap(topUs.map((r) => r.symbol)).catch(() => ({}));
    rows = topUs
      .map((r) => {
        const q = qmap[r.symbol] || {};
        const extLbl = q.ext_label && Number.isFinite(q.ext_change_pct)
          ? `${q.ext_label} ${q.ext_price} (${q.ext_change_pct >= 0 ? '+' : ''}${q.ext_change_pct}%)`
          : '';
        const amtYi = q.amount ? roundN(q.amount / 1e8, 2) : r.amount_yi;
        const chgP = q.change_pct ?? r.change_pct ?? 0;
        const cat = extLbl || `${r.industry || '美股科技/龙头'} · 成交活跃`;
        return {
          ...r,
          last: q.last ?? r.last,
          change_pct: chgP,
          amount: q.amount ?? (amtYi ? Math.round(amtYi * 1e8) : null),
          amount_yi: amtYi,
          mcap_yi: q.mcap_yi ?? r.mcap_yi,
          _score: rankType === 'soar'
            ? chgP
            : (q.amount || (r.amount_yi || 0) * 1e8) * (1 + Math.abs(chgP) * 0.15),
          tag: cat,
          catalyst: cat,
          in_watchlist: wlSet.has(r.symbol),
        };
      })
      .sort((a, b) => (b._score || 0) - (a._score || 0))
      .map(({ _score, ...r }, idx) => ({
        rank: idx + 1,
        hot_rank: idx + 1,
        rank_change: rankType === 'soar' ? Math.max(3, 30 - idx) : 0,
        symbol: r.symbol,
        code: r.code,
        name: r.name,
        market: 'US',
        industry: r.industry || '美股核心',
        last: r.last,
        change_pct: r.change_pct,
        amount: r.amount,
        amount_yi: r.amount_yi,
        turnover_pct: null,
        mcap_yi: r.mcap_yi,
        tag: r.tag,
        catalyst: r.catalyst,
        in_watchlist: r.in_watchlist,
      }));
  }

  let ztCnt = 0;
  let soarCnt = 0;
  let pctSum = 0;
  if (subMkt === 'cn' && rows.length) {
    try {
      const db = openMarketDb(stateDir);
      if (db) {
        const syms = rows.map((r) => r.symbol).filter(Boolean);
        if (syms.length) {
          const ph = syms.map(() => '?').join(',');
          const sqlRows = db
            .prepare(
              `SELECT symbol, name, industry_name, last, change_pct, amount, amount_yi, turnover_pct, mcap_yi
               FROM v_security_overview WHERE symbol IN (${ph})`
            )
            .all(...syms);
          const sqlMap = new Map(sqlRows.map((sr) => [sr.symbol, sr]));
          for (const r of rows) {
            const sr = sqlMap.get(r.symbol);
            if (!sr) continue;
            if (!r.name || r.name === r.symbol) r.name = sr.name || r.name;
            if (!r.industry || r.industry === '—') r.industry = sr.industry_name || r.industry;
            if (r.turnover_pct == null && sr.turnover_pct != null) r.turnover_pct = sr.turnover_pct;
            if (r.amount == null && sr.amount != null) r.amount = sr.amount;
            if (r.amount_yi == null && sr.amount_yi != null) r.amount_yi = sr.amount_yi;
            if (r.mcap_yi == null && sr.mcap_yi != null) r.mcap_yi = sr.mcap_yi;
          }
        }
      }
    } catch { /* optional local backfill */ }
  }
  const secCounts = new Map();
  for (const r of rows) {
    const p = Number(r.change_pct) || 0;
    pctSum += p;
    if (p >= 9.7) ztCnt += 1;
    if ((Number(r.rank_change) || 0) >= 15) soarCnt += 1;
    const ind = String(r.industry || '').trim();
    if (ind && !['—', 'CN', 'HK', 'US', '沪深活跃', '港股核心', '美股核心'].includes(ind)) {
      secCounts.set(ind, (secCounts.get(ind) || 0) + 1);
    }
  }
  let topSector = '';
  let topSecN = 0;
  for (const [k, n] of secCounts.entries()) {
    if (n > topSecN) {
      topSecN = n;
      topSector = k;
    }
  }
  const summary = {
    limit_up_count: ztCnt,
    soar_count: soarCnt,
    avg_change_pct: rows.length ? roundN(pctSum / rows.length, 2) : 0,
    top_sector: topSector,
  };
  if (rows.length > 0) {
    upsertMarketDailySnapshot(stateDir, settledTd, ckey, summary, rows);
  }

  return cacheSet(ckey, {
    kind: 'hotlist',
    market: subMkt,
    rank_type: rankType,
    date: settledTd || new Date().toISOString().slice(0, 10),
    updated_at: new Date().toTimeString().slice(0, 8),
    ...summary,
    count: rows.length,
    rows,
  });
}

async function fetchReviewDispatch(kind = 'telegraph', stateDir = getDefaultStateDir(), opts = {}) {
  const dsKey = kind === 'radar'
    ? `review:radar:${opts.scope || 'all'}:${opts.category || 'all'}`
    : kind === 'hotlist'
      ? `review:hotlist:${opts.market || 'cn'}:${String(opts.rank_type || 'hot').toLowerCase() === 'soar' ? 'soar' : 'hot'}`
      : `review:${kind}`;
  const dailySettledKind = ['limitup', 'lhb', 'margin', 'capital', 'calendar', 'hotlist'].includes(kind);
  if (dailySettledKind && isCnPostCloseSettled()) {
    const sqlHit = getCachedDataset(stateDir, dsKey, { maxAgeMs: 4 * 3600 * 1000 });
    const hasRows =
      Array.isArray(sqlHit?.payload?.rows) ? sqlHit.payload.rows.length > 0 : Boolean(sqlHit?.payload);
    if (hasRows && isCnPostCloseSettled(sqlHit.trade_date, sqlHit.updated_at)) {
      return sqlHit.payload;
    }
  }
  try {
    let res;
    if (kind === 'limitup') res = await fetchLimitUpReview();
    else if (kind === 'lhb') res = await fetchLhbReview();
    else if (kind === 'hotlist') res = await fetchHotlistReview(stateDir, opts);
    else if (kind === 'radar') res = await fetchMarketRadar(opts.symbol || '', { ...opts, stateDir });
    else if (kind === 'margin') res = await fetchMarginReview();
    else if (kind === 'capital') res = await fetchCapitalReview();
    else if (kind === 'calendar') res = await fetchCalendarReview();
    else if (kind === 'macro') res = await fetchMacroReview();
    else res = await fetchTelegraphFeed();
    const nonEmpty =
      (Array.isArray(res?.rows) && res.rows.length > 0) ||
      (Array.isArray(res?.items) && res.items.length > 0) ||
      (Array.isArray(res?.yield_series) && res.yield_series.length > 0) ||
      (Array.isArray(res?.assets) && res.assets.length > 0);
    if (nonEmpty) {
      putCachedDataset(stateDir, dsKey, res, {
        scope: 'review',
        tradeDate: String(res?.date || ''),
      });
    } else {
      const fallback = getCachedDataset(stateDir, dsKey)?.payload;
      if (fallback) return fallback;
    }
    return res;
  } catch (err) {
    const fallback = getCachedDataset(stateDir, dsKey)?.payload;
    if (fallback) return fallback;
    throw err;
  }
}


async function fetchMultiStockPk(stateDir, params = {}) {
  const effStateDir = stateDir || getDefaultStateDir();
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
  const dsKey = `pk:${resolved.join(',')}:${days}`;
  const sqlPk = getCachedDataset(effStateDir, dsKey, {
    maxAgeMs: isCnPostCloseSettled() ? 1800000 : 25000,
  });
  if (sqlPk?.payload?.rows?.length === resolved.length) {
    return sqlPk.payload;
  }

  const [qmap, klines, f9s] = await Promise.all([
    fetchQuotesMap(resolved).catch(() => ({})),
    Promise.all(
      resolved.map((s) =>
        fetchKline(s, { period: '1D', adj: 'qfq', days, state_dir: effStateDir }).catch(() => ({
          symbol: s,
          bars: [],
        }))
      )
    ),
    Promise.all(resolved.map((s) => fetchF9Profile(s, effStateDir).catch(() => null))),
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
  const outPk = { symbols: resolved, days, rows, series };
  return outPk;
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


// Bulk-sync all 5,450+ CN A-shares' financial statements (`ROE`, `EPS`, `BPS`, `Revenue`,
// `Profit`, `YoY`, `Gross/Net Margin`, `OCF/PS`) from EastMoney Datacenter `RPT_LICO_FN_CPD`
// in ~11 pages (~1.2s total, zero WAF), eliminating missing `—` dashes on loss-making & non-top-300 stocks.
async function syncAllCnBulkFundamentals(stateDir = getDefaultStateDir(), { force = false } = {}) {
  return dedupeInflight(`inflight:bulk_f9:${stateDir}`, async () => {
    if (!force && countCnFundamentalsCoverage(stateDir) >= 4800) {
      return { skipped: true, updated: 0 };
    }
    const cols =
      'SECUCODE,SECURITY_CODE,REPORTDATE,BASIC_EPS,BPS,WEIGHTAVG_ROE,TOTAL_OPERATE_INCOME,YSTZ,PARENT_NETPROFIT,SJLTZ,XSMLL,MGJYXJJE,ZXGXL';
    const probeUrl = `https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_LICO_FN_CPD&columns=REPORTDATE&pageNumber=1&pageSize=1&sortTypes=-1&sortColumns=REPORTDATE`;
    const probe = JSON.parse(await fetchText(probeUrl, { headers: EM_HEADERS, timeoutMs: 4500 }));
    const latestRaw = String(probe?.result?.data?.[0]?.REPORTDATE || '').slice(0, 10);
    if (!/^\d{4}-\d{2}-\d{2}$/.test(latestRaw)) {
      return { skipped: false, updated: 0 };
    }
    const dt = new Date(`${latestRaw}T00:00:00Z`);
    dt.setUTCMonth(dt.getUTCMonth() - 3);
    const prevY = dt.getUTCFullYear();
    const prevM = dt.getUTCMonth() + 1;
    const prevQEnd =
      prevM <= 3 ? `${prevY}-03-31` : prevM <= 6 ? `${prevY}-06-30` : prevM <= 9 ? `${prevY}-09-30` : `${prevY}-12-31`;

    const bySym = new Map();
    for (const repDate of [prevQEnd, latestRaw]) {
      const flt = encodeURIComponent(`(REPORTDATE='${repDate}')`);
      const mkPageUrl = (pn) =>
        `https://datacenter-web.eastmoney.com/api/data/v1/get?reportName=RPT_LICO_FN_CPD&columns=${cols}&filter=${flt}&pageNumber=${pn}&pageSize=500`;
      let firstJson = null;
      try {
        firstJson = JSON.parse(await fetchText(mkPageUrl(1), { headers: EM_HEADERS, timeoutMs: 5000 }));
      } catch {
        continue;
      }
      const totalPages = Math.min(16, Math.max(1, Number(firstJson?.result?.pages) || 1));
      const allPages = [firstJson];
      const restPns = [];
      for (let pn = 2; pn <= totalPages; pn += 1) restPns.push(pn);
      for (let i = 0; i < restPns.length; i += 4) {
        const wave = restPns.slice(i, i + 4);
        const resWave = await Promise.all(
          wave.map((pn) =>
            fetchText(mkPageUrl(pn), { headers: EM_HEADERS, timeoutMs: 5000 })
              .then((t) => JSON.parse(t))
              .catch(() => null)
          )
        );
        for (const j of resWave) {
          if (j) allPages.push(j);
        }
      }
      const mmdd = repDate.slice(5, 10);
      const repPeriod =
        mmdd === '03-31'
          ? `${repDate.slice(0, 4)}Q1`
          : mmdd === '06-30'
            ? `${repDate.slice(0, 4)}H1`
            : mmdd === '09-30'
              ? `${repDate.slice(0, 4)}Q3`
              : `${repDate.slice(0, 4)}FY`;
      for (const page of allPages) {
        for (const d of page?.result?.data || []) {
          const sec = String(d?.SECUCODE || '').trim().toUpperCase();
          let sym = '';
          if (/^\d{6}\.SH$/.test(sec)) sym = `sh${sec.slice(0, 6)}`;
          else if (/^\d{6}\.SZ$/.test(sec)) sym = `sz${sec.slice(0, 6)}`;
          else if (/^\d{6}\.BJ$/.test(sec)) sym = `bj${sec.slice(0, 6)}`;
          if (!sym) continue;
          const revRaw = toNum(d.TOTAL_OPERATE_INCOME);
          const profRaw = toNum(d.PARENT_NETPROFIT);
          const revYi = revRaw !== null ? roundN(revRaw / 1e8, 3) : null;
          const profYi = profRaw !== null ? roundN(profRaw / 1e8, 3) : null;
          const netMargin =
            revRaw !== null && Math.abs(revRaw) > 1e4 && profRaw !== null
              ? roundN((profRaw / revRaw) * 100, 2)
              : null;
          bySym.set(sym, {
            symbol: sym,
            report_period: repPeriod,
            report_date: repDate,
            roe: toNum(d.WEIGHTAVG_ROE) !== null ? roundN(toNum(d.WEIGHTAVG_ROE), 2) : null,
            div_yield: toNum(d.ZXGXL) !== null ? roundN(toNum(d.ZXGXL), 2) : null,
            eps_ttm: toNum(d.BASIC_EPS) !== null ? roundN(toNum(d.BASIC_EPS), 3) : null,
            bps: toNum(d.BPS) !== null ? roundN(toNum(d.BPS), 3) : null,
            ocf_ps: toNum(d.MGJYXJJE) !== null ? roundN(toNum(d.MGJYXJJE), 3) : null,
            revenue_yi: revYi,
            revenue_yoy: toNum(d.YSTZ) !== null ? roundN(toNum(d.YSTZ), 2) : null,
            profit_yi: profYi,
            profit_yoy: toNum(d.SJLTZ) !== null ? roundN(toNum(d.SJLTZ), 2) : null,
            gross_margin: toNum(d.XSMLL) !== null ? roundN(toNum(d.XSMLL), 2) : null,
            net_margin: netMargin,
          });
        }
      }
    }
    const items = [...bySym.values()];
    const written = items.length ? bulkUpsertCnFundamentals(stateDir, items) : 0;
    return { skipped: false, updated: written };
  });
}

export {
  cleanBoardName, formatShareChange, loadSinaBoardsFallback, fetchBreadthSnapshot, fetchSectorsAndBreadth,
  fetchScreener, fetchConvertibleBondScreener, fetchAnnouncementDetail,
  fetchStockDeepBrief, fetchF9Profile, syncAllCnBulkFundamentals,
  fetchTelegraphFeed, fetchLimitUpReview, fetchLhbReview, fetchMarketRadar,
  fetchMarginReview, fetchCapitalReview, fetchCalendarReview, fetchMacroReview, fetchHotlistReview,
  fetchReviewDispatch, fetchMultiStockPk, probeSourceHealth,
};
