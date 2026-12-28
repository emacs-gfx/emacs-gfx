// Sector boards, multi-factor & cbond screener, F9 fundamentals, PK, 7-view market review & health.
import {
  UA, SINA_HEADERS, EM_HEADERS, getDefaultStateDir,
  industryBoardCodeMap, sinaBoardCodeMap, sinaBoardNameByCode, emSecidCache,
  cacheGet, cacheSet, lastGoodGet, lastGoodSet, toNum, roundN, nowStamp, fetchText, fetchEmJsonWithMirror,
} from './http.mjs';
import {
  getCachedF9, putCachedF9, getCachedDataset, putCachedDataset, isCnPostCloseSettled, getDbStats,
} from './storage.mjs';
import { normalizeSync, resolveSymbol, marketTagOf, resolveEmSecid, extractMentionedEntities } from './symbols.mjs';
import { DEFAULT_WATCHLIST, loadWatchlist, loadRealHoldingsRaw, loadAlerts } from './state-files.mjs';
import { fetchSinaBatch, fetchTencentHkBatch, fetchQuotesMap, fetchF5Snapshot } from './quotes.mjs';
import { fetchKline } from './kline.mjs';
import { readBrokerCredentials } from './broker-adapter.mjs';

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

function buildBreadthBuckets(ud) {
  if (!ud) return [];
  return [
    { id: 'u10', label: '≥+8%',   short: '≥8',    count: Math.max(0, Math.round(toNum(ud.up_10, 0))),    dir: 'up' },
    { id: 'u8',  label: '+6~+8%', short: '6~8',   count: Math.max(0, Math.round(toNum(ud.up_8, 0))),     dir: 'up' },
    { id: 'u6',  label: '+4~+6%', short: '4~6',   count: Math.max(0, Math.round(toNum(ud.up_6, 0))),     dir: 'up' },
    { id: 'u4',  label: '+2~+4%', short: '2~4',   count: Math.max(0, Math.round(toNum(ud.up_4, 0))),     dir: 'up' },
    { id: 'u2',  label: '0~+2%',  short: '0~2',   count: Math.max(0, Math.round(toNum(ud.up_2, 0))),     dir: 'up' },
    { id: 'fl',  label: '平盘',    short: '平',    count: Math.max(0, Math.round(toNum(ud.flat_num, 0))), dir: 'flat' },
    { id: 'd2',  label: '0~-2%',  short: '0~-2',  count: Math.max(0, Math.round(toNum(ud.down_2, 0))),   dir: 'down' },
    { id: 'd4',  label: '-2~-4%', short: '-2~-4', count: Math.max(0, Math.round(toNum(ud.down_4, 0))),   dir: 'down' },
    { id: 'd6',  label: '-4~-6%', short: '-4~-6', count: Math.max(0, Math.round(toNum(ud.down_6, 0))),   dir: 'down' },
    { id: 'd8',  label: '-6~-8%', short: '-6~-8', count: Math.max(0, Math.round(toNum(ud.down_8, 0))),   dir: 'down' },
    { id: 'd10', label: '≤-8%',   short: '≤-8',   count: Math.max(0, Math.round(toNum(ud.down_10, 0))),  dir: 'down' },
  ];
}

// Fast (~50ms) standalone A-share breadth, volume delta vs yesterday same-minute,
// predicted full-day turnover, and 11-bucket rise/fall distribution histogram.
async function fetchBreadthSnapshot() {
  const ckey = 'breadth_snapshot';
  const cached = cacheGet(ckey, 2600);
  if (cached) return cached;

  const breadth = {
    up: 0,
    down: 0,
    flat: 0,
    turnover_yi: 0,
    turnover_delta_yi: null,
    turnover_delta_text: '',
    preview_turnover_text: '',
    preview_delta_text: '',
    limit_up: null,
    limit_down: null,
    broken_count: null,
    seal_rate_text: '',
    market_degree: null,
    avg_rise_pct: null,
    profit_ratio: '',
    buckets: [],
    updated_at: new Date().toTimeString().slice(0, 8),
  };

  let gotEmotion = false;
  try {
    const emoJson = JSON.parse(
      await fetchText('https://x-quote.cls.cn/v2/quote/a/stock/emotion?app=CailianpressWeb&os=web&sv=7.7.5', {
        timeoutMs: 2800,
        retries: 0,
      })
    );
    const ed = emoJson?.data;
    if (ed) {
      gotEmotion = true;
      const ud = ed.up_down_dis;
      if (ud && (toNum(ud.rise_num, 0) + toNum(ud.fall_num, 0) > 0)) {
        breadth.up = Math.round(toNum(ud.rise_num, 0));
        breadth.down = Math.round(toNum(ud.fall_num, 0));
        breadth.flat = Math.round(toNum(ud.flat_num, 0));
        breadth.limit_up = ud.up_num != null ? Math.round(toNum(ud.up_num, 0)) : null;
        breadth.limit_down = ud.down_num != null ? Math.round(toNum(ud.down_num, 0)) : null;
        breadth.buckets = buildBreadthBuckets(ud);
      }
      const turnYi = parseCnMoneyYi(ed.shsz_balance);
      if (turnYi != null && turnYi > 0) breadth.turnover_yi = Math.round(turnYi);
      const dTxt = String(ed.shsz_balance_change_px || '').trim();
      const dYi = parseCnMoneyYi(dTxt);
      if (dYi != null) {
        breadth.turnover_delta_yi = dYi;
        breadth.turnover_delta_text = dTxt || `${dYi >= 0 ? '+' : ''}${Math.round(dYi)}亿`;
      }
      breadth.preview_turnover_text = String(ed.preview_balance || '').trim();
      breadth.preview_delta_text = String(ed.preview_balance_change_px || '').trim();
      breadth.seal_rate_text = String(ed.up_ratio || '').trim();
      breadth.broken_count = ed.up_open_num != null ? Math.round(toNum(ed.up_open_num, 0)) : null;
      breadth.market_degree = toNum(ed.market_degree);
      breadth.profit_ratio = String(ed.profit_ratio || '').trim();
    }
  } catch { /* fallback below */ }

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

  if (!breadth.turnover_yi || breadth.turnover_yi <= 0) {
    try {
      const idx = await fetchSinaBatch(['sh000001', 'sz399106']);
      const sh = idx.sh000001?.amount || 0;
      const sz = idx.sz399106?.amount || 0;
      if (sh + sz > 0) breadth.turnover_yi = roundN((sh + sz) / 1e8, 0);
    } catch { /* ignore */ }
  }

  if (breadth.up + breadth.down > 0) {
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

  if (!sectors.length) {
    const stale = lastGoodGet(ckey) || getCachedDataset(stateDir, dsKey)?.payload;
    if (stale?.sectors?.length) return stale;
  }
  const out = { kind, sectors, breadth };
  if (sectors.length) {
    putCachedDataset(stateDir, dsKey, out, { scope: 'boards' });
  }
  return cacheSet(ckey, out);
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
            amount_yi: toNum(f[37]) ? roundN(toNum(f[37]) / 1e4, 2) : null,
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
  const effStateDir = stateDir || getDefaultStateDir();
  const presetKey = typeof params.preset === 'string' ? params.preset : 'cn_inflow';
  if (presetKey === 'cbond' && !params.board_code && !params.board_name) {
    const ckey = 'scr:cbond_double_low';
    const dsKey = 'scr:cbond::::all:all:all:all';
    const hit = cacheGet(ckey, 15000);
    if (hit) return hit;
    try {
      const cbOut = await fetchConvertibleBondScreener(effStateDir);
      if (cbOut?.rows?.length) {
        putCachedDataset(effStateDir, dsKey, cbOut, { scope: 'screener' });
      }
      return cacheSet(ckey, cbOut);
    } catch {
      const stale = lastGoodGet(ckey) || getCachedDataset(effStateDir, dsKey)?.payload;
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
  const isSinaBoard = Boolean(boardCode && /^(new_|gn_|sw_)/i.test(boardCode));
  const isClsBoard = /^cls\d+$/i.test(boardCode);
  let fromBoardEndpoint = isBkBoard || isSinaBoard || isClsBoard;
  const baseCfg = isBkBoard
    ? { fs: `b:${boardCode}`, fid: 'f3', po: 1, market: 'CN' }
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
  const ckey = `scr:${boardCode || (boardName ? `bn:${boardName}` : presetKey)}:${cfg.fid}:${pz}:${multiPage ? 2 : 1}`;
  let rawRows = cacheGet(ckey, 10000);
  if (!rawRows) {
    if (isClsBoard) {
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
        const fields = 'f12,f13,f14,f2,f3,f4,f5,f6,f7,f8,f9,f10,f20,f21,f23,f24,f25,f37,f62,f100,f115';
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
            rawRows.push({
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

  const rows = filtered.slice(0, 70).map((r) => ({ ...r, in_watchlist: wlSet.has(r.symbol) }));
  const scrOut = {
    preset: presetKey,
    board_code: boardCode || (boardName ? boardName : null),
    board_name: boardName || sinaBoardNameByCode.get(boardCode) || null,
    applied_tags: Array.isArray(params.summary_tags) ? params.summary_tags : null,
    total: filtered.length,
    rows,
  };
  if (rows.length && !hasQuantFilters) {
    const dsKey = `scr:${presetKey}:${params.board_code || ''}:${params.board_name || ''}:${mcapFilter}:${peFilter}:${chgFilter}:${turnFilter}`;
    putCachedDataset(effStateDir, dsKey, scrOut, { scope: 'screener' });
    if (boardCode || boardName) {
      const resolvedKey = `scr:${presetKey}:${boardCode}:${boardName}:${mcapFilter}:${peFilter}:${chgFilter}:${turnFilter}`;
      if (resolvedKey !== dsKey) {
        putCachedDataset(effStateDir, resolvedKey, scrOut, { scope: 'screener' });
      }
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
  const u = `https://np-cnotice-stock.eastmoney.com/api/content/ann?art_code=${encodeURIComponent(code)}&client_source=web&page_index=1`;
  const j = JSON.parse(await fetchText(u, { headers: EM_HEADERS, timeoutMs: 5000 }));
  const d = j?.data || {};
  const pdf =
    d.attach_url ||
    d.attach_list_ch?.[0]?.attach_url ||
    d.attach_list?.[0]?.attach_url ||
    '';
  const out = {
    art_code: code,
    title: String(d.notice_title || ''),
    date: String(d.notice_date || '').slice(0, 10),
    short_name: String(d.short_name || ''),
    content: stripHtml(d.notice_content || ''),
    pdf_url: String(pdf || ''),
  };
  if (out.content || out.pdf_url || out.title) {
    putCachedDataset(stateDir, dsKey, out, {
      scope: 'announcement',
      tradeDate: out.date,
      immutable: true,
    });
  }
  return cacheSet(ckey, out);
}

async function fetchF9Profile(rawSymbol, stateDir = getDefaultStateDir()) {
  const sym = await resolveSymbol(rawSymbol);
  const ckey = `f9:${sym}`;
  const cached = cacheGet(ckey, 45000);
  if (cached) return cached;
  const sqlF9 =
    getCachedF9(stateDir, sym, isCnPostCloseSettled() ? 18 * 3600 * 1000 : 12 * 60 * 1000) ||
    getCachedDataset(stateDir, ckey, {
      maxAgeMs: isCnPostCloseSettled() ? 18 * 3600 * 1000 : 12 * 60 * 1000,
    })?.payload ||
    null;
  if (
    sqlF9?.overview &&
    (sqlF9.financials?.length || sqlF9.segments?.length || sqlF9.shareholders?.length)
  ) {
    const qmap = await fetchQuotesMap([sym]).catch(() => ({}));
    const liveQ = qmap[sym] || sqlF9.quote;
    const merged = {
      ...sqlF9,
      quote: liveQ,
      overview: {
        ...sqlF9.overview,
        total_cap_yi: liveQ?.mcap_yi ?? sqlF9.overview.total_cap_yi,
        pe_ttm: sqlF9.overview.pe_ttm ?? liveQ?.pe ?? null,
      },
    };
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
    const stale = lastGoodGet(ckey) || getCachedF9(stateDir, sym, 0) || getCachedDataset(stateDir, ckey)?.payload;
    if (stale && (stale.financials?.length || stale.segments?.length)) {
      return { ...stale, quote, f5: f5 || stale.f5 };
    }
  }
  putCachedF9(stateDir, sym, out);
  putCachedDataset(stateDir, ckey, out, { scope: 'f9' });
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

async function fetchReviewDispatch(kind = 'telegraph', stateDir = getDefaultStateDir()) {
  const dsKey = `review:${kind}`;
  const dailySettledKind = ['limitup', 'lhb', 'margin', 'capital', 'calendar'].includes(kind);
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
    else if (kind === 'radar') res = await fetchMarketRadar();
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
  if (rows.length) {
    putCachedDataset(effStateDir, dsKey, outPk, { scope: 'multi_pk' });
  }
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


export {
  cleanBoardName, formatShareChange, loadSinaBoardsFallback, fetchBreadthSnapshot, fetchSectorsAndBreadth,
  fetchScreener, fetchConvertibleBondScreener, fetchAnnouncementDetail, fetchF9Profile,
  fetchTelegraphFeed, fetchLimitUpReview, fetchLhbReview, fetchMarketRadar,
  fetchMarginReview, fetchCapitalReview, fetchCalendarReview, fetchMacroReview,
  fetchReviewDispatch, fetchMultiStockPk, probeSourceHealth,
};
