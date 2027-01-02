// Multi-source K-line & intraday fetcher backed by SQLite WAL cache and unified Indicator Kernel.
import {
  SINA_HEADERS, getDefaultStateDir, nowStamp,
  cacheGet, cacheSet, lastGoodGet, toNum, roundN, fetchText, fetchEmJsonWithMirror,
} from './http.mjs';
import {
  queryOhlcvBars, upsertOhlcvBars, getCachedBars, putCachedBars,
  getCachedDataset, putCachedDataset,
  getDbStats, getWarehouseCategoryStats, getMeta, setMeta, listSymbolDailyWatermarks,
  canonicalBarTs, isRegularSubdailyTs,
  resolveSettledTradeDate, listAvailableIntradayDates,
  querySecurityOverview, getIntradayOrderbook, backfillMissingTechnicals,
} from './storage.mjs';
import {
  enrichTechnicalIndicators, aggregateDailyBars, normalizeIndicatorConfig, ensureIntradayAvg,
} from './indicators.mjs';
import { liveStream, syncLiveStreamBaseline } from './live-state.mjs';
import {
  isCnFundSym, isUsSessionSym, formatEpochMsInNewYork, convertShanghaiTsToNewYork,
  rememberCanonicalName, getCanonicalName,
  resolveSymbol, marketTagOf, resolveEmSecid, normalizePeriodCode, toTencentKlineCode,
} from './symbols.mjs';
import {
  isHkIndexSym, normalizeProviderVolume, normalizeProviderAmount, canonicalVwapFromVolAmt,
} from './units.mjs';
import { loadSymbolDrawings, scanSymbolOrgNoteDates } from './state-files.mjs';
import { fetchQuotesMap, fetchTencentUsBatch, fetchF5Snapshot } from './quotes.mjs';

let fgKlineSeq = 0;

function formatYmdFrom8(raw) {
  const s = String(raw || '').trim();
  return /^\d{8}$/.test(s) ? `${s.slice(0, 4)}-${s.slice(4, 6)}-${s.slice(6, 8)}` : '';
}

const CN_INDEX_LEAD_COMPANION = {
  sh000001: 'sh000852', // 上证指数 黄线领先 <-> 中证1000小盘等权动量
  sz399001: 'sz399106', // 深证成指 黄线领先 <-> 深证综指全样本
  sz399006: 'sz399102', // 创业板指 黄线领先 <-> 创业板综全样本
};

async function fetchTencentIntradayFallback(sym, ndays = 1) {
  let tCode = toTencentKlineCode(sym);
  if (!tCode || isHkIndexSym(sym)) return null;
  const isUs = tCode.startsWith('us');
  if (isUs && ndays > 1) return null;
  if (isUs && !tCode.includes('.') && !['usIXIC', 'usINX', 'usDJI'].includes(tCode)) {
    try {
      const qm = await fetchTencentUsBatch([sym]);
      if (qm[sym]?.us_full) tCode = `us${qm[sym].us_full}`;
    } catch { /* keep bare code */ }
  }
  const leadCode = CN_INDEX_LEAD_COMPANION[sym] || '';
  const endpoint =
    ndays > 1
      ? `https://web.ifzq.gtimg.cn/appstock/app/day/query?code=${encodeURIComponent(tCode)}`
      : isUs
        ? `https://web.ifzq.gtimg.cn/appstock/app/UsMinute/query?code=${encodeURIComponent(tCode)}`
        : `https://web.ifzq.gtimg.cn/appstock/app/minute/query?code=${encodeURIComponent(tCode)}`;
  const leadEndpoint =
    leadCode
      ? ndays > 1
        ? `https://web.ifzq.gtimg.cn/appstock/app/day/query?code=${encodeURIComponent(leadCode)}`
        : `https://web.ifzq.gtimg.cn/appstock/app/minute/query?code=${encodeURIComponent(leadCode)}`
      : '';
  const [rawMainTxt, leadJson] = await Promise.all([
    fetchText(endpoint, { timeoutMs: 5500 }),
    leadEndpoint
      ? fetchText(leadEndpoint, { timeoutMs: 3200 }).then((t) => JSON.parse(t)).catch(() => null)
      : Promise.resolve(null),
  ]);
  const json = JSON.parse(rawMainTxt);
  const node = json?.data?.[tCode];
  const qtRow = node?.qt?.[tCode];
  if (Array.isArray(qtRow) && qtRow[1]) rememberCanonicalName(sym, qtRow[1]);
  const qtPrevClose = Array.isArray(qtRow) ? toNum(qtRow[4]) : null;
  let prevClose = ndays > 1 ? null : qtPrevClose;

  // Build companion broad/equal-weight ratio map `key -> compPx / compPrev` for A-share benchmark indices
  const leadRatioByKey = new Map();
  if (leadCode && leadJson?.data?.[leadCode]) {
    const lNode = leadJson.data[leadCode];
    const lQt = lNode?.qt?.[leadCode];
    const lQtPrev = Array.isArray(lQt) ? toNum(lQt[4]) : null;
    if (ndays > 1 && Array.isArray(lNode?.data)) {
      const lDays = lNode.data.slice().reverse();
      const lBasePrev = toNum(lDays[0]?.prec) ?? lQtPrev;
      if (lBasePrev && lBasePrev > 0) {
        for (const ld of lDays) {
          const ds = String(ld?.date || '');
          const mmdd = ds.length === 8 ? `${ds.slice(4, 6)}-${ds.slice(6, 8)}` : ds;
          for (const row of ld?.data || []) {
            const p = String(row).split(' ');
            const hhmm = p[0] ? `${p[0].slice(0, 2)}:${p[0].slice(2, 4)}` : '';
            const lpx = toNum(p[1]);
            if (hhmm && lpx !== null && lpx > 0) {
              leadRatioByKey.set(mmdd ? `${mmdd} ${hhmm}` : hhmm, lpx / lBasePrev);
            }
          }
        }
      }
    } else if (ndays === 1 && lQtPrev && lQtPrev > 0) {
      for (const row of lNode?.data?.data || []) {
        const p = String(row).split(' ');
        const hhmm = p[0] ? `${p[0].slice(0, 2)}:${p[0].slice(2, 4)}` : '';
        const lpx = toNum(p[1]);
        if (hhmm && lpx !== null && lpx > 0) {
          leadRatioByKey.set(hhmm, lpx / lQtPrev);
        }
      }
    }
  }

  const bars = [];
  if (ndays > 1) {
    const daysArr = Array.isArray(node?.data) ? node.data.slice().reverse() : [];
    for (const dItem of daysArr) {
      const dateStr = String(dItem?.date || '');
      const ymd = formatYmdFrom8(dateStr);
      const mmdd = dateStr.length === 8 ? `${dateStr.slice(4, 6)}-${dateStr.slice(6, 8)}` : dateStr;
      if (prevClose === null && dItem?.prec) prevClose = toNum(dItem.prec);
      let prevVol = 0;
      let cumAmt = 0;
      let cumVol = 0;
      let cumPxW = 0;
      let cumW = 0;
      for (const row of dItem?.data || []) {
        const p = String(row).split(' ');
        const hhmm = p[0] ? `${p[0].slice(0, 2)}:${p[0].slice(2, 4)}` : '';
        const px = toNum(p[1]);
        const cVol = normalizeProviderVolume(sym, p[2], 'tencent-intra');
        const cAmt = toNum(p[3], 0);
        if (px === null) continue;
        const dVol = roundN(Math.max(0, cVol - prevVol), 2);
        prevVol = cVol;
        cumVol += dVol;
        cumAmt = cAmt > 0 ? cAmt : cumAmt + px * dVol;
        const w = dVol > 0 ? dVol : 1;
        cumPxW += px * w;
        cumW += w;
        const runAvg = cumW > 0 ? cumPxW / cumW : px;
        const dayKey = mmdd ? `${mmdd} ${hhmm}` : hhmm;
        const lRatio = prevClose && prevClose > 0 ? leadRatioByKey.get(dayKey) : null;
        const leadPx = lRatio ? roundN(prevClose * lRatio, 4) : null;
        const avgPx = leadCode ? null : canonicalVwapFromVolAmt(sym, cumVol, cAmt);
        const rec = {
          day: dayKey,
          full_time: ymd && hhmm ? `${ymd} ${hhmm}` : dayKey,
          open: px,
          close: px,
          high: px,
          low: px,
          volume: dVol,
          amount: cAmt,
          avg:
            leadPx !== null
              ? leadPx
              : avgPx !== null && avgPx > px * 0.5 && avgPx < px * 1.5
                ? avgPx
                : roundN(runAvg, 4),
        };
        if (leadPx !== null) rec._lead = true;
        bars.push(rec);
      }
    }
    if (prevClose === null) prevClose = bars[0]?.open ?? qtPrevClose;
  } else {
    const ymd = formatYmdFrom8(node?.data?.date);
    const list = node?.data?.data || [];
    let prevVol = 0;
    let cumPxW = 0;
    let cumW = 0;
    for (const row of list) {
      const p = String(row).split(' ');
      const hhmm = p[0] ? `${p[0].slice(0, 2)}:${p[0].slice(2, 4)}` : '';
      const px = toNum(p[1]);
      const cVol = normalizeProviderVolume(sym, p[2], 'tencent-intra');
      const cAmt = toNum(p[3], 0);
      if (px === null) continue;
      const dVol = roundN(Math.max(0, cVol - prevVol), 2);
      prevVol = cVol;
      const w = dVol > 0 ? dVol : 1;
      cumPxW += px * w;
      cumW += w;
      const runAvg = cumW > 0 ? cumPxW / cumWeightSafe(cumW) : px;
      const lRatio = prevClose && prevClose > 0 ? leadRatioByKey.get(hhmm) : null;
      const leadPx = lRatio ? roundN(prevClose * lRatio, 4) : null;
      const avgPx = leadCode ? null : canonicalVwapFromVolAmt(sym, cVol, cAmt);
      const rec = {
        day: hhmm,
        full_time: ymd && hhmm ? `${ymd} ${hhmm}` : hhmm,
        open: px,
        close: px,
        high: px,
        low: px,
        volume: dVol,
        amount: cAmt,
        avg:
          leadPx !== null
            ? leadPx
            : avgPx !== null && avgPx > px * 0.5 && avgPx < px * 1.5
              ? avgPx
              : roundN(runAvg, 4),
      };
      if (leadPx !== null) rec._lead = true;
      bars.push(rec);
    }
  }
  return bars.length ? { bars: ensureIntradayAvg(bars), prevClose } : null;
}

function cumWeightSafe(w) {
  return w > 0 ? w : 1;
}

async function fetchTencentMinuteBars(sym, pcode, fetchLim) {
  if (!/^(sh|sz|bj)\d{6}$/.test(sym)) return [];
  const mMap = { '1m': 'm1', '5m': 'm5', '15m': 'm15', '30m': 'm30', '60m': 'm60' };
  const mKey = mMap[pcode];
  if (!mKey) return [];
  const lim = Math.min(640, Math.max(120, Number(fetchLim) || 360));
  const u = `https://ifzq.gtimg.cn/appstock/app/kline/mkline?param=${encodeURIComponent(sym)},${mKey},,${lim}`;
  const json = JSON.parse(await fetchText(u, { timeoutMs: 3600, retries: 0 }));
  const node = json?.data?.[sym];
  const qtRow = node?.qt?.[sym];
  if (Array.isArray(qtRow) && qtRow[1]) rememberCanonicalName(sym, qtRow[1]);
  const arr = node?.[mKey] || [];
  return arr
    .map((r) => {
      const raw = String(r[0] || '');
      const fullTime =
        raw.length >= 12
          ? `${raw.slice(0, 4)}-${raw.slice(4, 6)}-${raw.slice(6, 8)} ${raw.slice(8, 10)}:${raw.slice(10, 12)}`
          : raw;
      const day =
        raw.length >= 12
          ? `${raw.slice(4, 6)}-${raw.slice(6, 8)} ${raw.slice(8, 10)}:${raw.slice(10, 12)}`
          : raw;
      return {
        day,
        full_time: fullTime,
        open: toNum(r[1]),
        close: toNum(r[2]),
        high: toNum(r[3]),
        low: toNum(r[4]),
        volume: normalizeProviderVolume(sym, r[5], 'tencent-kline'),
      };
    })
    .filter((b) => b.close !== null);
}

function markSeriesExhausted(arr, exhausted) {
  if (Array.isArray(arr)) {
    Object.defineProperty(arr, '_exhausted', {
      value: Boolean(exhausted),
      enumerable: false,
      configurable: true,
      writable: true,
    });
  }
  return arr;
}

async function fetchTencentCandleFallback(sym, pcode, adjMode, fetchLim, { endDate = '' } = {}) {
  const hkIdxP = isHkIndexSym(sym);
  let tCode = toTencentKlineCode(sym);
  if (!tCode) return [];
  if (tCode.startsWith('us') && !tCode.includes('.') && !['usIXIC', 'usINX', 'usDJI'].includes(tCode)) {
    try {
      const qm = await fetchTencentUsBatch([sym]);
      if (qm[sym]?.us_full) tCode = `us${qm[sym].us_full}`;
    } catch { /* keep bare code */ }
  }
  const pMap = { '1D': 'day', '1W': 'week', '1M': 'month', '1Q': 'month', '1Y': 'month' };
  const tPer = pMap[pcode];
  if (!tPer) return [];
  const isUnadjIdx =
    hkIdxP ||
    adjMode === 'none' ||
    /^(sh000|sz399|bj899|hkHS)/i.test(tCode);
  const fq = isUnadjIdx ? '' : adjMode === 'hfq' ? 'hfq' : 'qfq';
  const isHkEq = tCode.startsWith('hk') && !hkIdxP;
  const wantRaw =
    pcode === '1Y'
      ? Math.min(16000, Math.max(480, fetchLim * 12))
      : pcode === '1Q'
        ? Math.min(16000, Math.max(360, fetchLim * 3))
        : Math.min(16000, Math.max(60, Number(fetchLim) || 360));
  const buildEndpoints = (useUnadjPath) =>
    useUnadjPath
      ? [
          'https://web.ifzq.gtimg.cn/appstock/app/kline/kline',
          'https://proxy.finance.qq.com/ifzqgtimg/appstock/app/kline/kline',
        ]
      : isHkEq
        ? [
            'https://web.ifzq.gtimg.cn/appstock/app/hkfqkline/get',
            'https://proxy.finance.qq.com/ifzqgtimg/appstock/app/hkfqkline/get',
          ]
        : [
            'https://web.ifzq.gtimg.cn/appstock/app/newfqkline/get',
            'https://proxy.finance.qq.com/ifzqgtimg/appstock/app/newfqkline/get',
          ];

  const fetchOnePage = async (startStr, endStr, pageLim, forceUnadj = false) => {
    const effFq = forceUnadj ? '' : fq;
    const useUnadjPath = forceUnadj || (!effFq && !isHkEq && !tCode.startsWith('us'));
    const eps = buildEndpoints(useUnadjPath);
    const paramTail = effFq ? `,${pageLim},${effFq}` : `,${pageLim}`;
    let lastErr = null;
    for (const ep of eps) {
      const u = `${ep}?param=${encodeURIComponent(tCode)},${tPer},${startStr},${endStr}${paramTail}`;
      try {
        const json = JSON.parse(await fetchText(u, { timeoutMs: 4200, retries: 0 }));
        const node = json?.data?.[tCode];
        const qtRow = node?.qt?.[tCode];
        if (Array.isArray(qtRow) && qtRow[1]) rememberCanonicalName(sym, qtRow[1]);
        const arr = (effFq && node?.[`${effFq}${tPer}`]) || node?.[tPer] || node?.[`qfq${tPer}`] || [];
        return Array.isArray(arr) ? arr : [];
      } catch (e) {
        lastErr = e;
      }
    }
    if (!forceUnadj && fq && !isHkEq && !tCode.startsWith('us')) {
      return fetchOnePage(startStr, endStr, pageLim, true);
    }
    throw lastErr || new Error('Tencent K-line unavailable');
  };

  // Multi-page backward 640-bar date pagination back to IPO / 1990-12-19 with 1-day
  // overlap verification (Tencent max single response is 640 bars).
  const maxPages = Math.min(28, Math.max(1, Math.ceil(wantRaw / 600) + 1));
  let cursorEnd = /^\d{4}-\d{2}-\d{2}$/.test(String(endDate || '')) ? String(endDate) : '';
  const byDay = new Map();
  let trulyExhausted = false;

  for (let page = 0; page < maxPages && byDay.size < wantRaw; page++) {
    const rem = wantRaw - byDay.size + (page > 0 || cursorEnd ? 2 : 0);
    const pageLim = Math.min(640, Math.max(80, rem));
    const startStr = '';
    let arr = [];
    try {
      arr = await fetchOnePage(startStr, cursorEnd, pageLim);
    } catch (e) {
      if (page === 0) throw e;
      break;
    }
    if (!arr.length) {
      if (page > 0 || cursorEnd) trulyExhausted = true;
      break;
    }
    let addedCount = 0;
    for (const r of arr) {
      const d = String(r?.[0] || '').slice(0, 10);
      const c = toNum(r?.[2]);
      if (!/^\d{4}-\d{2}-\d{2}$/.test(d) || c === null) continue;
      if (!byDay.has(d)) {
        byDay.set(d, {
          day: d,
          full_time: d,
          open: toNum(r[1]),
          close: c,
          high: toNum(r[3]),
          low: toNum(r[4]),
          volume: hkIdxP ? 0 : normalizeProviderVolume(sym, r[5], 'tencent-kline'),
          amount: hkIdxP
            ? toNum(r[5], 0)
            : isHkEq
              ? (normalizeProviderAmount(sym, r[8], 'tencent-hk-kline') ?? 0)
              : (toNum(r[8], 0) > 0 ? roundN(toNum(r[8], 0) * 1e4, 0) : 0),
          turnover: !isUnadjIdx && !isHkEq && toNum(r[7], 0) > 0 ? toNum(r[7]) : undefined,
        });
        addedCount += 1;
      }
    }
    const oldestDay = String(arr[0]?.[0] || '').slice(0, 10);
    if (
      arr.length < Math.min(pageLim, 640) - 30 ||
      !/^\d{4}-\d{2}-\d{2}$/.test(oldestDay) ||
      (cursorEnd && (oldestDay >= cursorEnd || addedCount === 0))
    ) {
      trulyExhausted = true;
      break;
    }
    if (byDay.size >= wantRaw) break;
    cursorEnd = oldestDay;
  }

  let rawBars = [...byDay.values()].sort((a, b) => (a.day < b.day ? -1 : a.day > b.day ? 1 : 0));
  // Reject degenerate 1-bar US index stubs (e.g. `usINX`) so Eastmoney/Yahoo serves full history.
  if (fetchLim >= 25 && rawBars.length < 4 && (tCode.startsWith('us') || sym.includes('^'))) {
    return [];
  }
  if ((pcode === '1Q' || pcode === '1Y') && rawBars.length) {
    rawBars = aggregateDailyBars(rawBars, pcode);
  }
  if (rawBars.length > fetchLim) {
    rawBars = rawBars.slice(-fetchLim);
    trulyExhausted = false;
  }
  return markSeriesExhausted(rawBars, trulyExhausted);
}

function sanitizeBars(rawBars, sym = '', pcode = '1D', allowAuction = false) {
  const out = [];
  for (const b of rawBars || []) {
    const c = toNum(b?.close);
    if (c === null || c <= 0) continue;
    if (sym && !isRegularSubdailyTs(sym, pcode, b?.full_time || canonicalBarTs(b, pcode), b?.volume, allowAuction)) {
      continue;
    }
    const rawO = toNum(b?.open);
    const rawH = toNum(b?.high);
    const rawL = toNum(b?.low);
    const o = rawO !== null && rawO > 0 ? rawO : c;
    const h = Math.max(rawH !== null && rawH > 0 ? rawH : c, o, c);
    const l = Math.min(rawL !== null && rawL > 0 ? rawL : c, o, c);
    out.push({ ...b, open: o, high: h, low: l, close: c });
  }
  return out;
}

const bgKlineRefreshInFlight = new Set();

function isMarketSessionOpenNow(sym = '') {
  const s = String(sym || '');
  if (s.startsWith('hf_') || s.includes('USDCNH')) return true;
  if (isUsSessionSym(s)) {
    const fmt = new Intl.DateTimeFormat('en-CA', {
      timeZone: 'America/New_York',
      weekday: 'short',
      hour: '2-digit',
      minute: '2-digit',
      hour12: false,
    });
    const parts = fmt.formatToParts(new Date());
    const wd = parts.find((x) => x.type === 'weekday')?.value || '';
    if (wd === 'Sat' || wd === 'Sun') return false;
    const h = parts.find((x) => x.type === 'hour')?.value || '00';
    const m = parts.find((x) => x.type === 'minute')?.value || '00';
    const hhmm = `${h === '24' ? '00' : h}:${m}`;
    return hhmm >= '04:00' && hhmm <= '20:05';
  }
  const fmt = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Asia/Shanghai',
    weekday: 'short',
    hour: '2-digit',
    minute: '2-digit',
    hour12: false,
  });
  const parts = fmt.formatToParts(new Date());
  const wd = parts.find((x) => x.type === 'weekday')?.value || '';
  if (wd === 'Sat' || wd === 'Sun') return false;
  const h = parts.find((x) => x.type === 'hour')?.value || '00';
  const m = parts.find((x) => x.type === 'minute')?.value || '00';
  const hhmm = `${h === '24' ? '00' : h}:${m}`;
  if (s.startsWith('nf_')) {
    return (hhmm >= '08:55' && hhmm <= '15:20') || hhmm >= '20:55' || hhmm <= '02:35';
  }
  if (/^yh_\^(?:N225|KS11|TWII)$/i.test(s)) {
    return hhmm >= '08:00' && hhmm <= '15:15';
  }
  if (/^yh_\^(?:GDAXI|FTSE|FCHI)$/i.test(s)) {
    return hhmm >= '15:00' || hhmm <= '01:00';
  }
  const endHhmm = s.startsWith('hk') ? '16:15' : '15:10';
  return hhmm >= '09:15' && hhmm <= endHhmm;
}

function extractSeriesTradeDateYmd(bars) {
  if (!Array.isArray(bars) || !bars.length) return '';
  const tail = bars[bars.length - 1];
  const raw = String(tail?.full_time || tail?.day || '');
  const m = raw.match(/^(\d{4}-\d{2}-\d{2})/);
  return m ? m[1] : '';
}

const SESSION_CLOCK_FMT_CACHE = new Map();

function formatClockInTz(tz, epochMs) {
  let fmt = SESSION_CLOCK_FMT_CACHE.get(tz);
  if (!fmt) {
    fmt = new Intl.DateTimeFormat('en-CA', {
      timeZone: tz,
      year: 'numeric',
      month: '2-digit',
      day: '2-digit',
      weekday: 'short',
      hour: '2-digit',
      minute: '2-digit',
      hour12: false,
    });
    SESSION_CLOCK_FMT_CACHE.set(tz, fmt);
  }
  const parts = fmt.formatToParts(new Date(epochMs));
  const get = (t) => parts.find((x) => x.type === t)?.value || '';
  const hRaw = get('hour');
  const h = hRaw === '24' ? '00' : hRaw || '00';
  const m = get('minute') || '00';
  return {
    ymd: `${get('year')}-${get('month')}-${get('day')}`,
    wd: get('weekday'),
    hhmm: `${h}:${m}`,
    mins: Number(h) * 60 + Number(m),
  };
}

function getExchangeSessionClock(sym = '', nowMs = Date.now(), liveQuote = null) {
  const s = String(sym || '');
  const isCn = /^(sh|sz|bj)\d{6}$/i.test(s);
  const isHk = /^hk/i.test(s);
  const isUs = isUsSessionSym(s);
  const isReg = isCn || isHk || isUs;
  const tz = isUs ? 'America/New_York' : 'Asia/Shanghai';
  const ck = formatClockInTz(tz, nowMs);
  let expYmd = latestExpectedTradeDate(s);
  if (isCn && ck.hhmm >= '09:20') {
    const bmQ = cacheGet('q:sh000001', 300000) || lastGoodGet('q:sh000001');
    const bmTd = String(bmQ?.trade_date || liveQuote?.trade_date || '').slice(0, 10);
    if (/^\d{4}-\d{2}-\d{2}$/.test(bmTd) && bmTd < expYmd) {
      expYmd = bmTd;
    }
  } else if ((isHk || isUs) && ck.hhmm >= '09:35') {
    const qTd = String(liveQuote?.trade_date || '').slice(0, 10);
    if (/^\d{4}-\d{2}-\d{2}$/.test(qTd) && qTd < expYmd) {
      expYmd = qTd;
    }
  }
  const isWeekendOrHoliday = ck.wd === 'Sat' || ck.wd === 'Sun' || expYmd < ck.ymd;
  if (isCn) {
    if (isWeekendOrHoliday || ck.hhmm < '09:15' || ck.hhmm >= '15:02') {
      return { isCn, isHk, isUs, isReg, tz, ...ck, expYmd, phase: 'closed', effMins: 900, min1dBars: 235 };
    }
    if (ck.hhmm < '09:30') {
      return { isCn, isHk, isUs, isReg, tz, ...ck, expYmd, phase: 'auction', effMins: ck.mins, min1dBars: 0 };
    }
    if (ck.hhmm <= '11:29') {
      return {
        isCn, isHk, isUs, isReg, tz, ...ck, expYmd,
        phase: 'trading-am',
        effMins: ck.mins,
        min1dBars: Math.max(1, ck.mins - 570 - 1),
      };
    }
    if (ck.hhmm < '13:00') {
      return {
        isCn, isHk, isUs, isReg, tz, ...ck, expYmd,
        phase: 'lunch-break',
        effMins: 690,
        min1dBars: 118,
      };
    }
    const pmMins = Math.min(900, ck.mins);
    return {
      isCn, isHk, isUs, isReg, tz, ...ck, expYmd,
      phase: 'trading-pm',
      effMins: pmMins,
      min1dBars: Math.max(119, 121 + (pmMins - 780) - 2),
    };
  }
  if (isHk) {
    if (isWeekendOrHoliday || ck.hhmm < '09:30' || ck.hhmm >= '16:10') {
      return { isCn, isHk, isUs, isReg, tz, ...ck, expYmd, phase: 'closed', effMins: 960, min1dBars: 320 };
    }
    if (ck.hhmm <= '11:59') {
      return {
        isCn, isHk, isUs, isReg, tz, ...ck, expYmd,
        phase: 'trading-am',
        effMins: ck.mins,
        min1dBars: Math.max(1, ck.mins - 570 - 3),
      };
    }
    if (ck.hhmm < '13:00') {
      return {
        isCn, isHk, isUs, isReg, tz, ...ck, expYmd,
        phase: 'lunch-break',
        effMins: 720,
        min1dBars: 145,
      };
    }
    const pmMins = Math.min(960, ck.mins);
    return {
      isCn, isHk, isUs, isReg, tz, ...ck, expYmd,
      phase: 'trading-pm',
      effMins: pmMins,
      min1dBars: Math.max(146, 150 + (pmMins - 780) - 5),
    };
  }
  if (isUs) {
    if (isWeekendOrHoliday || ck.hhmm < '09:30' || ck.hhmm >= '16:05') {
      return { isCn, isHk, isUs, isReg, tz, ...ck, expYmd, phase: 'closed', effMins: 960, min1dBars: 380 };
    }
    const usMins = Math.min(960, ck.mins);
    return {
      isCn, isHk, isUs, isReg, tz, ...ck, expYmd,
      phase: 'trading',
      effMins: usMins,
      min1dBars: Math.max(1, usMins - 570 - 5),
    };
  }
  return {
    isCn, isHk, isUs, isReg, tz, ...ck, expYmd,
    phase: isMarketSessionOpenNow(s) ? 'trading' : 'closed',
    effMins: ck.mins,
    min1dBars: 1,
  };
}

function tradingMinuteGap(clk, fromMins, toMins) {
  if (!Number.isFinite(fromMins) || !Number.isFinite(toMins)) return 9999;
  if (toMins <= fromMins) return 0;
  if (clk.isCn && fromMins <= 690 && toMins >= 780) {
    return (690 - fromMins) + (toMins - 780);
  }
  if (clk.isHk && fromMins <= 720 && toMins >= 780) {
    return (720 - fromMins) + (toMins - 780);
  }
  return toMins - fromMins;
}

function isSeriesAtExchangeWatermark(
  bars,
  sym,
  pcode,
  {
    mode = null,
    watermarkMode = null,
    updatedAtMs = 0,
    includeAuction = false,
    exhaustedHead = false,
    reqLim = 60,
    liveQuote = null,
  } = {}
) {
  const nowMs = Date.now();
  const q =
    liveQuote ||
    (liveStream.active && liveStream.symbol === sym && liveStream.quote) ||
    cacheGet(`q:${sym}`, 15000) ||
    lastGoodGet(`q:${sym}`);
  const clk = getExchangeSessionClock(sym, nowMs, q);
  if (!Array.isArray(bars) || !bars.length) {
    return pcode === '1d' && clk.isCn && clk.phase === 'auction' && !includeAuction;
  }
  if (bars.length < reqLim && !exhaustedHead && pcode !== '1d' && pcode !== '5d') {
    return false;
  }
  const ageMs = updatedAtMs > 0 ? Math.max(0, nowMs - Number(updatedAtMs)) : 9e8;
  const lastBar = bars[bars.length - 1];
  const lastFull = String(lastBar?.full_time || lastBar?.day || '');
  const maxYmd = extractSeriesTradeDateYmd(bars) || lastFull.slice(0, 10);
  const hmMatch = lastFull.match(/(\d{2}):(\d{2})$/);
  const lastMins = hmMatch ? Number(hmMatch[1]) * 60 + Number(hmMatch[2]) : null;
  const qTd = String(q?.trade_date || '').slice(0, 10);
  const hasTodayLiveQ =
    q && qTd === clk.expYmd && toNum(q.last, 0) > 0 && (toNum(q.open, 0) > 0 || !clk.isCn);

  if (pcode === '1d') {
    if ((mode && mode !== 'intraday') || watermarkMode === 'candle') return false;
    const firstStr = String(bars[0]?.day || bars[0]?.full_time || '');
    const firstHm = firstStr.slice(-5);
    if (clk.isReg) {
      const hasHead = includeAuction && clk.isCn
        ? firstHm >= '09:15' && firstHm < '09:30'
        : firstHm >= '09:15' && firstHm <= '09:31';
      if (!hasHead) return false;
      if (bars.length >= 4) {
        let hasOneMinStep = false;
        const probeN = Math.min(bars.length - 1, 8);
        for (let i = 0; i < probeN; i++) {
          const a = String(bars[i]?.day || '').slice(-5);
          const b = String(bars[i + 1]?.day || '').slice(-5);
          if (/^\d{2}:\d{2}$/.test(a) && /^\d{2}:\d{2}$/.test(b)) {
            const ma = Number(a.slice(0, 2)) * 60 + Number(a.slice(3, 5));
            const mb = Number(b.slice(0, 2)) * 60 + Number(b.slice(3, 5));
            if (mb > ma && mb - ma <= 2) {
              hasOneMinStep = true;
              break;
            }
          }
        }
        if (!hasOneMinStep) return false;
      }
      if (maxYmd !== clk.expYmd || lastMins === null) return false;
      if (clk.isCn && bars.length < clk.min1dBars) return false;
      if (!clk.isCn && clk.phase === 'closed') {
        const hkHalfDay = clk.isHk && lastMins >= 718 && lastMins <= 725 && bars.length >= 145;
        if (!hkHalfDay && bars.length < clk.min1dBars) return false;
        if (hkHalfDay) return true;
      }
      const tol = clk.phase === 'closed' ? 2 : 1;
      return tradingMinuteGap(clk, lastMins, clk.effMins) <= tol;
    }
    return clk.phase === 'closed' ? maxYmd >= clk.expYmd : ageMs < 10000;
  }

  if (pcode === '5d') {
    if ((mode && mode !== 'intraday') || watermarkMode === 'candle') return false;
    if (bars.length < 400) return false;
    if (clk.isReg) {
      if (maxYmd !== clk.expYmd || lastMins === null) return false;
      if (clk.phase === 'closed' && bars.length < 500) return false;
      return tradingMinuteGap(clk, lastMins, clk.effMins) <= 2;
    }
    return clk.phase === 'closed' ? maxYmd >= clk.expYmd : ageMs < 15000;
  }

  if (['1m', '5m', '15m', '30m', '60m'].includes(pcode)) {
    const minNeeded = Math.min(reqLim, 60);
    if (bars.length < minNeeded && !exhaustedHead) return false;
    const step = parseInt(pcode, 10) || 5;
    if (clk.isReg) {
      if (maxYmd !== clk.expYmd || lastMins === null) return false;
      return tradingMinuteGap(clk, lastMins, clk.effMins) <= step;
    }
    return clk.phase === 'closed' ? maxYmd >= clk.expYmd : ageMs < (step === 1 ? 15000 : 30000);
  }

  if (pcode === '1D') {
    if (clk.phase === 'closed') return maxYmd >= clk.expYmd;
    if (maxYmd >= clk.expYmd) {
      if (hasTodayLiveQ) return true;
      if (clk.phase === 'lunch-break' && updatedAtMs > 0) {
        const uck = formatClockInTz(clk.tz, updatedAtMs);
        if (uck.ymd === clk.expYmd && uck.hhmm >= '11:30') return true;
      }
      return ageMs < 45000;
    }
    return countWeekdaysBetween(maxYmd, clk.expYmd) <= 1 && Boolean(hasTodayLiveQ);
  }

  if (['1W', '1M', '1Q', '1Y'].includes(pcode)) {
    const scopeLen = pcode === '1Y' ? 4 : 7;
    if (clk.phase === 'closed') {
      if (maxYmd >= clk.expYmd) return true;
      if (maxYmd.slice(0, scopeLen) >= clk.expYmd.slice(0, scopeLen) && updatedAtMs > 0) {
        const uck = formatClockInTz(clk.tz, updatedAtMs);
        if (uck.ymd >= clk.expYmd) return true;
      }
      return false;
    }
    if (maxYmd >= clk.expYmd && (hasTodayLiveQ || ageMs < 90000)) return true;
    return countWeekdaysBetween(maxYmd, clk.expYmd) <= 1 && Boolean(hasTodayLiveQ);
  }
  return false;
}

function isLocalSeriesUpToDate(localHit, sym, pcode, reqLim, includeAuction = false) {
  if (!localHit?.bars?.length) return false;
  return isSeriesAtExchangeWatermark(localHit.bars, sym, pcode, {
    mode: localHit.mode,
    watermarkMode: localHit.watermark?.meta?.mode,
    updatedAtMs: Number(localHit.updated_at) || 0,
    includeAuction,
    exhaustedHead: Boolean(localHit.exhausted_head),
    reqLim,
  });
}

function patchBarsWithLiveQuote(bars, quote, mode, pcode, indCfg = null) {
  if (!Array.isArray(bars) || !bars.length || !quote?.last) return bars;
  const px = toNum(quote.last);
  if (px === null || px <= 0) return bars;
  const last = bars[bars.length - 1];
  if (mode === 'intraday') {
    const copy = bars.slice();
    copy[copy.length - 1] = {
      ...last,
      close: px,
      high: Math.max(toNum(last.high, px), px),
      low: Math.min(toNum(last.low, px) || px, px),
    };
    return copy;
  }
  if (mode !== 'candle') return bars;
  const sym = String(quote.symbol || '');
  const clk = getExchangeSessionClock(sym, Date.now(), quote);
  const qYmd = /^\d{4}-\d{2}-\d{2}$/.test(String(quote.trade_date || '').slice(0, 10))
    ? String(quote.trade_date).slice(0, 10)
    : clk.expYmd;
  const lastYmd = String(last.day || last.full_time || '').slice(0, 10);
  const qOpen = toNum(quote.open);
  if (
    pcode === '1D' &&
    /^\d{4}-\d{2}-\d{2}$/.test(lastYmd) &&
    lastYmd < qYmd &&
    countWeekdaysBetween(lastYmd, qYmd) <= 1 &&
    qOpen !== null &&
    qOpen > 0
  ) {
    const copy = bars.slice();
    copy.push({
      day: qYmd,
      full_time: qYmd,
      open: qOpen,
      high: Math.max(qOpen, toNum(quote.high, px), px),
      low: Math.min(qOpen, toNum(quote.low, px) || px, px),
      close: px,
      volume: toNum(quote.volume, 0),
      amount: toNum(quote.amount, 0),
    });
    if (indCfg) enrichTechnicalIndicators(copy, indCfg);
    return copy;
  }
  const isCurrentBucket =
    (pcode === '1D' && lastYmd === qYmd) ||
    (['1W', '1M', '1Q'].includes(pcode) && lastYmd.slice(0, 7) === qYmd.slice(0, 7)) ||
    (pcode === '1Y' && lastYmd.slice(0, 4) === qYmd.slice(0, 4));
  if (!isCurrentBucket) return bars;
  const copy = bars.slice();
  const nextTail = {
    ...last,
    close: px,
    high: Math.max(toNum(last.high, px), toNum(quote.high, px), px),
    low: Math.min(toNum(last.low, px) || px, toNum(quote.low, px) || px, px),
  };
  if (pcode === '1D') {
    if (qOpen !== null && qOpen > 0) nextTail.open = qOpen;
    const qVol = toNum(quote.volume, 0);
    const qAmt = toNum(quote.amount, 0);
    if (qVol > toNum(last.volume, 0)) nextTail.volume = qVol;
    if (qAmt > toNum(last.amount, 0)) nextTail.amount = qAmt;
  }
  copy[copy.length - 1] = nextTail;
  if (indCfg) enrichTechnicalIndicators(copy, indCfg);
  return copy;
}

async function fetchKline(
  rawSymbol,
  {
    period, scale = 240, days = 360, adj = 'qfq', include_f5 = true,
    include_auction = false,
    include_prepost = false,
    indicator_cfg = null, state_dir, force_network = false, background = false,
  } = {}
) {
  if (!background) {
    fgKlineSeq += 1;
    lastFgKlineAt = Date.now();
  }
  const sym = await resolveSymbol(rawSymbol);
  const effStateDir = state_dir || getDefaultStateDir();
  const pcode = normalizePeriodCode(period ?? scale);
  const wantAuction = Boolean(include_auction) && pcode === '1d' && /^(sh|sz|bj)\d{6}$/i.test(sym);
  const wantPrePost =
    Boolean(include_prepost) &&
    pcode === '1d' &&
    sym.startsWith('yh_') &&
    !sym.startsWith('yh_^') &&
    !sym.includes('=');
  const adjMode = ['qfq', 'hfq', 'none'].includes(String(adj)) ? String(adj) : 'qfq';
  const indCfg = normalizeIndicatorConfig(indicator_cfg);
  const cfgSig = `${indCfg.ma.join(',')}|${indCfg.boll_n}|${indCfg.boll_k}`;
  const lim = Math.min(16000, Math.max(60, Number(days) || 360));
  const storeLim =
    pcode === '5d'
      ? Math.max(2000, lim)
      : pcode === '1d'
        ? Math.max(wantPrePost ? 980 : 420, lim)
        : Math.max(360, lim);
  const ckey = `k2:${sym}:${pcode}:${adjMode}:${cfgSig}${wantAuction ? ':auc1' : ''}${wantPrePost ? ':pp1' : ''}`;
  const isIntra = pcode === '1d' || pcode === '5d';
  const isDailyPlus = ['1D', '1W', '1M', '1Q', '1Y'].includes(pcode);
  const memTtl = isIntra ? 4500 : isDailyPlus ? 90000 : 22000;

  // US Pre-Market / Regular / After-Hours (`04:00..20:00 ET`) 1-minute stream via Yahoo `includePrePost=true`.
  // Kept isolated from regular `ohlcv_bars` so standard `1d` (`09:30..16:00 ET`) stays unpolluted.
  if (wantPrePost && !liveStream.simulating) {
    const ppHit = force_network ? null : cacheGet(ckey, memTtl);
    if (ppHit?.bars?.length) return ppHit;
    const yhTicker = sym.slice(3);
    const ppDsKey = `k1d_pp:${sym}`;
    const fetchYhPrePost = async (host) => {
      const txt = await fetchText(
        `https://${host}/v8/finance/chart/${encodeURIComponent(yhTicker)}?range=1d&interval=1m&includePrePost=true`,
        {
          headers: { 'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36' },
          timeoutMs: 4200,
          retries: 0,
        }
      );
      return JSON.parse(txt);
    };
    const fetchNasdaqPrePost = async () => {
      for (const cls of ['stocks', 'etf']) {
        try {
          const txt = await fetchText(
            `https://api.nasdaq.com/api/quote/${encodeURIComponent(yhTicker)}/chart?assetclass=${cls}`,
            { headers: { Accept: 'application/json' }, timeoutMs: 4200, retries: 0 }
          );
          const j = JSON.parse(txt);
          if (Array.isArray(j?.data?.chart) && j.data.chart.length) return j.data;
        } catch { /* try next assetclass */ }
      }
      return null;
    };
    const [metaPair, yhPayload] = await Promise.all([
      Promise.all([
        fetchQuotesMap([sym]).catch(() => ({})),
        include_f5 ? fetchF5Snapshot(sym).catch(() => null) : Promise.resolve(null),
      ]),
      fetchYhPrePost('query2.finance.yahoo.com')
        .catch(() => fetchYhPrePost('query1.finance.yahoo.com'))
        .catch(() => null),
    ]);
    const [qmapPp, f5Pp] = metaPair;
    const quotePp = qmapPp[sym] || { symbol: sym, name: getCanonicalName(sym) || sym, market: 'US' };
    const res0 = yhPayload?.chart?.result?.[0];
    let ppBars = [];
    let ppPrevClose = toNum(res0?.meta?.chartPreviousClose ?? res0?.meta?.previousClose) ?? toNum(quotePp.prev_close);
    if (res0 && Array.isArray(res0.timestamp)) {
      const ts = res0.timestamp;
      const q = res0.indicators?.quote?.[0] || {};
      const parsed = [];
      for (let i = 0; i < ts.length; i++) {
        const c = toNum(q.close?.[i]);
        if (c === null || c <= 0) continue;
        const ny = formatEpochMsInNewYork(ts[i] * 1000);
        const ft = ny.fullTime;
        const hm = ft.slice(11, 16);
        const session = hm < '09:30' ? 'pre' : hm >= '16:00' ? 'post' : 'regular';
        parsed.push({
          day: hm,
          full_time: ft,
          session,
          open: toNum(q.open?.[i], c),
          high: toNum(q.high?.[i], c),
          low: toNum(q.low?.[i], c),
          close: c,
          volume: toNum(q.volume?.[i], 0),
        });
      }
      if (parsed.length) {
        const latestYmd = parsed[parsed.length - 1].full_time.slice(0, 10);
        ppBars = parsed.filter((b) => b.full_time.startsWith(latestYmd));
        ensureIntradayAvg(ppBars);
      }
    }
    if (!ppBars.length) {
      const nqData = await fetchNasdaqPrePost();
      if (nqData && Array.isArray(nqData.chart)) {
        if (ppPrevClose === null) ppPrevClose = toNum(String(nqData.previousClose || '').replace(/[^0-9.-]/g, ''));
        const parsed = [];
        for (const pt of nqData.chart) {
          const c = toNum(pt?.y);
          const ms = Number(pt?.x);
          if (c === null || c <= 0 || !Number.isFinite(ms)) continue;
          const ny = formatEpochMsInNewYork(ms);
          const ft = ny.fullTime;
          const hm = ft.slice(11, 16);
          if (hm < '04:00' || hm > '20:00') continue;
          const session = hm < '09:30' ? 'pre' : hm >= '16:00' ? 'post' : 'regular';
          parsed.push({
            day: hm,
            full_time: ft,
            session,
            open: c,
            high: c,
            low: c,
            close: c,
            volume: 0,
          });
        }
        if (parsed.length) {
          const latestYmd = parsed[parsed.length - 1].full_time.slice(0, 10);
          ppBars = parsed.filter((b) => b.full_time.startsWith(latestYmd));
          ensureIntradayAvg(ppBars);
        }
      }
    }
    if (!ppBars.length) {
      const cachedPp = getCachedDataset(effStateDir, ppDsKey)?.payload;
      if (cachedPp?.bars?.length) {
        return {
          ...cachedPp,
          quote: quotePp?.last ? quotePp : cachedPp.quote,
          f5: f5Pp || cachedPp.f5,
          stale: true,
        };
      }
    }
    const ppOut = {
      symbol: sym,
      name: getCanonicalName(sym) || quotePp.name || sym,
      period: '1d',
      adj: adjMode,
      mode: 'intraday',
      include_prepost: true,
      prev_close: ppPrevClose,
      exhausted: true,
      bars: ppBars,
      quote: quotePp,
      f5: f5Pp,
      drawings: loadSymbolDrawings(effStateDir, sym),
      note_dates: scanSymbolOrgNoteDates(effStateDir, sym),
    };
    if (ppBars.length) {
      putCachedDataset(effStateDir, ppDsKey, ppOut, { scope: 'kline_pp', symbol: sym });
      return cacheSet(ckey, ppOut);
    }
    return ppOut;
  }

  if (
    liveStream.simulating &&
    liveStream.symbol === sym &&
    liveStream.period === pcode &&
    Array.isArray(liveStream.bars) &&
    liveStream.bars.length
  ) {
    return {
      symbol: sym,
      name: getCanonicalName(sym) || liveStream.quote?.name || sym,
      period: pcode,
      adj: adjMode,
      mode: liveStream.mode,
      prev_close: liveStream.prevClose,
      exhausted: false,
      bars: liveStream.bars,
      quote: liveStream.quote,
      f5: liveStream.f5,
      drawings: loadSymbolDrawings(effStateDir, sym),
      note_dates: scanSymbolOrgNoteDates(effStateDir, sym),
    };
  }
  const cached = force_network ? null : cacheGet(ckey, memTtl);
  if (
    cached &&
    Array.isArray(cached.bars) &&
    (cached.bars.length >= lim || cached.exhausted || isIntra) &&
    isSeriesAtExchangeWatermark(cached.bars, sym, pcode, {
      mode: cached.mode,
      updatedAtMs: Date.now() - 1000,
      includeAuction: wantAuction,
      exhaustedHead: Boolean(cached.exhausted),
      reqLim: Math.min(lim, 60),
    })
  ) {
    const liveQ =
      liveStream.active && liveStream.symbol === sym && liveStream.quote
        ? liveStream.quote
        : cacheGet(`q:${sym}`, 2500);
    let nextQuote = cached.quote;
    let nextF5 = cached.f5;
    if (liveQ) {
      nextQuote = liveQ;
    } else if (include_f5) {
      const [freshQ, freshF5] = await Promise.all([
        fetchQuotesMap([sym]).catch(() => ({})),
        fetchF5Snapshot(sym, cached.quote).catch(() => null),
      ]);
      if (freshQ[sym]) nextQuote = freshQ[sym];
      if (freshF5) nextF5 = freshF5;
    }
    let nextBars = cached.bars;
    if (
      liveStream.active &&
      liveStream.symbol === sym &&
      liveStream.period === pcode &&
      Array.isArray(liveStream.bars) &&
      liveStream.bars.length >= cached.bars.length
    ) {
      nextBars = liveStream.bars.map((b) => ({ ...b }));
    } else if (nextQuote) {
      nextBars = patchBarsWithLiveQuote(cached.bars, nextQuote, cached.mode, pcode, indCfg);
    }
    return {
      ...cached,
      quote: nextQuote,
      f5: nextF5,
      bars: nextBars,
      name: getCanonicalName(sym) || nextQuote?.name || cached.name || sym,
      drawings: loadSymbolDrawings(effStateDir, sym),
      note_dates: scanSymbolOrgNoteDates(effStateDir, sym),
    };
  }

  // Layer 1: Permanent SQLite row-level `ohlcv_bars` warehouse + `_egaf_watermarks`.
  // Settled historical data (`isLocalSeriesUpToDate`) returns immediately with ZERO bar network I/O;
  // when new trading days exist beyond `max_cursor`, serves local bars instantly and triggers only a
  // small delta tail fetch (`delta_only: true`).
  let localHit = queryOhlcvBars(effStateDir, sym, pcode, adjMode, {
    limit: Math.max(storeLim + 90, lim + 90),
    includeAuction: wantAuction,
  });
  // Derive `1W / 1M / 1Q / 1Y' offline directly from complete `1D' rows in SQLite when `1D' is deeper/fresher
  if (['1W', '1M', '1Q', '1Y'].includes(pcode)) {
    const d1Hit = queryOhlcvBars(effStateDir, sym, '1D', adjMode, { limit: 20000 });
    if (d1Hit.bars.length > 30 && isLocalSeriesUpToDate(d1Hit, sym, '1D', 60, false)) {
      const aggBars = aggregateDailyBars(sanitizeBars(d1Hit.bars, sym, '1D'), pcode);
      if (
        aggBars.length > localHit.bars.length ||
        (aggBars.length >= localHit.bars.length && d1Hit.exhausted_head && !localHit.exhausted_head)
      ) {
        upsertOhlcvBars(effStateDir, sym, pcode, adjMode, aggBars, {
          mode: 'candle',
          prev_close: d1Hit.prev_close,
          exhausted_head: Boolean(d1Hit.exhausted_head),
        });
        localHit = queryOhlcvBars(effStateDir, sym, pcode, adjMode, {
          limit: Math.max(storeLim + 90, lim + 90),
          includeAuction: false,
        });
      }
    }
  }
  const localHasAuction =
    !wantAuction ||
    (localHit.bars.length > 0 &&
      String(localHit.bars[0]?.day || '') >= '09:15' &&
      String(localHit.bars[0]?.day || '') < '09:30');
  let localUpToDate =
    !force_network &&
    localHasAuction &&
    localHit.bars.length > 0 &&
    isLocalSeriesUpToDate(localHit, sym, pcode, Math.min(lim, 120), wantAuction);
  // Layer 1.5: Surgical multi-page head backfill when tail is already up-to-date in SQLite
  // (`max_cursor == today') but user panned left or ran full-history sync (`bars.length < lim').
  if (
    localUpToDate &&
    !isIntra &&
    isDailyPlus &&
    !localHit.exhausted_head &&
    localHit.bars.length < lim &&
    (/^(sh|sz|bj)\d{6}$/i.test(sym) || sym.startsWith('hk') || sym.startsWith('yh_'))
  ) {
    const minYmd = String(localHit.watermark?.min_cursor || localHit.bars[0]?.day || '').slice(0, 10);
    if (/^\d{4}-\d{2}-\d{2}$/.test(minYmd)) {
      try {
        const needOlder = Math.max(120, lim - localHit.bars.length + 12);
        const olderBars = sanitizeBars(
          await fetchTencentCandleFallback(sym, pcode, adjMode, needOlder, { endDate: minYmd }),
          sym,
          pcode
        );
        if (olderBars.length) {
          const olderExh = Boolean(olderBars._exhausted) || olderBars.length < needOlder - 40;
          const upHead = upsertOhlcvBars(effStateDir, sym, pcode, adjMode, olderBars, {
            mode: 'candle',
            prev_close: localHit.prev_close,
            exhausted_head: olderExh,
            allow_partial_drift_abort: true,
          });
          if (upHead.drift_need_full_refresh) {
            localUpToDate = false;
          } else {
            localHit = queryOhlcvBars(effStateDir, sym, pcode, adjMode, {
              limit: Math.max(storeLim + 90, lim + 90),
              includeAuction: wantAuction,
            });
          }
        } else {
          upsertOhlcvBars(effStateDir, sym, pcode, adjMode, localHit.bars.slice(-2), {
            mode: 'candle',
            prev_close: localHit.prev_close,
            exhausted_head: true,
          });
          localHit = queryOhlcvBars(effStateDir, sym, pcode, adjMode, {
            limit: Math.max(storeLim + 90, lim + 90),
            includeAuction: wantAuction,
          });
        }
      } catch { /* fall back to standard full pull below */ }
    }
  }
  if (
    localUpToDate &&
    (localHit.bars.length >= lim || localHit.exhausted_head || isIntra)
  ) {
    const cleanDbBars = sanitizeBars(localHit.bars, sym, pcode, wantAuction);
    if (cleanDbBars.length) {
      let fastQ =
        (liveStream.active && liveStream.symbol === sym && liveStream.quote) ||
        cacheGet(`q:${sym}`, 5000) ||
        lastGoodGet(`q:${sym}`);
      let fastF5 =
        include_f5
          ? (liveStream.active && liveStream.symbol === sym && liveStream.f5?._full_f5 === true && liveStream.f5) ||
            (() => {
              const cf5 = cacheGet(`f5:${sym}`, 5000);
              return cf5?._full_f5 === true ? cf5 : null;
            })()
          : null;
      const settledExpYmd = resolveSettledTradeDate(effStateDir, sym);
      if (!fastQ) {
        const localOv = querySecurityOverview(effStateDir, [sym])[0];
        if (localOv && localOv.last > 0) {
          fastQ = {
            symbol: sym,
            name: getCanonicalName(sym) || localOv.name || sym,
            market: localOv.market || marketTagOf(sym),
            decimals: localOv.decimals,
            last: localOv.last,
            prev_close: localOv.prev_close ?? localHit.prev_close,
            open: localOv.open,
            high: localOv.high,
            low: localOv.low,
            change: localOv.change_amt ?? localOv.change ?? null,
            change_pct: localOv.change_pct,
            volume: localOv.volume,
            amount: localOv.amount,
            avg_price: localOv.avg_price,
            turnover_pct: localOv.turnover_pct,
            amplitude_pct: localOv.amplitude_pct,
            vol_ratio: localOv.vol_ratio,
            pe_ttm: localOv.pe_ttm,
            pe_dyn: localOv.pe_dyn ?? localOv.pe_ttm,
            pb: localOv.pb,
            roe: localOv.roe,
            total_cap: localOv.total_cap,
            float_cap: localOv.float_cap,
            mcap_yi: localOv.mcap_yi,
            industry: localOv.industry_name || '',
            trade_date: localOv.trade_date || settledExpYmd,
            time: localOv.quote_time || '',
          };
        }
      }
      if (include_f5 && !fastF5 && !isMarketSessionOpenNow(sym)) {
        const localOb = getIntradayOrderbook(effStateDir, sym, settledExpYmd);
        if (
          localOb &&
          localOb.trade_date === settledExpYmd &&
          (localOb.asks?.length > 0 || localOb.bids?.length > 0)
        ) {
          fastF5 = { ...localOb, _full_f5: true, from_local_db: true };
        }
      }
      const upToDate = true;
      if (include_f5 && (!fastF5 || (!fastQ && isMarketSessionOpenNow(sym)))) {
        const [qm, f5Snap] = await Promise.all([
          !fastQ && isMarketSessionOpenNow(sym) ? fetchQuotesMap([sym]).catch(() => ({})) : Promise.resolve({}),
          !fastF5 ? fetchF5Snapshot(sym, fastQ, effStateDir).catch(() => null) : Promise.resolve(null),
        ]);
        if (qm[sym]) fastQ = qm[sym];
        if (f5Snap) fastF5 = f5Snap;
      }
      if (!fastQ) {
        const tailClose = cleanDbBars[cleanDbBars.length - 1]?.close ?? null;
        fastQ = {
          symbol: sym,
          name: getCanonicalName(sym) || sym,
          market: marketTagOf(sym),
          last: tailClose,
          prev_close: localHit.prev_close,
        };
      }
      if (localHit.mode === 'candle') {
        enrichTechnicalIndicators(cleanDbBars, indCfg);
      } else {
        ensureIntradayAvg(cleanDbBars);
      }
      const viewBars = cleanDbBars.slice(-storeLim);
      const patchedBars = patchBarsWithLiveQuote(viewBars, fastQ, localHit.mode, pcode, indCfg);
      const totalStored = Number(localHit.watermark?.item_count) || cleanDbBars.length;
      const viewExhausted = Boolean(localHit.exhausted_head) && patchedBars.length >= totalStored;
      const fastPrevClose =
        pcode === '5d'
          ? localHit.prev_close ?? viewBars[0]?.open ?? null
          : toNum(fastQ.prev_close) ?? localHit.prev_close;
      const fastRes = cacheSet(ckey, {
        symbol: sym,
        name: getCanonicalName(sym) || fastQ.name || sym,
        period: pcode,
        adj: adjMode,
        mode: localHit.mode,
        prev_close: fastPrevClose,
        exhausted: viewExhausted,
        from_local_db: true,
        up_to_date: upToDate,
        bars: patchedBars,
        quote: fastQ,
        f5: fastF5,
        drawings: loadSymbolDrawings(effStateDir, sym),
        note_dates: scanSymbolOrgNoteDates(effStateDir, sym),
      });
      syncLiveStreamBaseline(fastRes);
      // Only fetch missing tail delta when watermark shows unsettled / newer sessions exist!
      if (!upToDate && !bgKlineRefreshInFlight.has(ckey)) {
        bgKlineRefreshInFlight.add(ckey);
        fetchKline(sym, {
          period: pcode, days: lim, adj: adjMode, include_f5: false,
          indicator_cfg, state_dir: effStateDir, force_network: true, background: true,
        })
          .catch(() => {})
          .finally(() => bgKlineRefreshInFlight.delete(ckey));
      }
      return fastRes;
    }
  }

  // Compute optimal network fetch size: when `ohlcv_bars` already holds deep immutable history
  // (`[min_cursor .. max_cursor]`) and we only need missing tail bars (`> max_cursor`), fetch
  // ONLY the small delta window (`gap + overlap`) instead of re-downloading 425+ historical bars!
  const localMaxYmd = String(localHit.watermark?.max_cursor || '').slice(0, 10);
  const expTradeYmd = latestExpectedTradeDate(sym);
  const canDeltaTail =
    !isIntra &&
    localHit.bars.length >= Math.max(lim, 120) &&
    /^\d{4}-\d{2}-\d{2}$/.test(localMaxYmd);
  const gapWeekdays = canDeltaTail ? countWeekdaysBetween(localMaxYmd, expTradeYmd) : 999;
  const candleFetchLim = canDeltaTail
    ? pcode === '1D'
      ? Math.min(storeLim + 65, Math.max(10, gapWeekdays + 5))
      : ['1W', '1M', '1Q', '1Y'].includes(pcode)
        ? Math.min(storeLim + 65, Math.max(10, Math.ceil(gapWeekdays / 4) + 5))
        : Math.min(640, Math.max(48, Math.max(1, gapWeekdays) * (pcode === '1m' ? 240 : 48) + 24))
    : storeLim + 65;

  // Layer 2: Parallel quote/F5 + Fast-Primary Tencent/Sina bar fetch (zero push2his WAF stall)
  const wantQuote =
    !(liveStream.active && liveStream.symbol === sym && liveStream.quote && !include_f5);
  const metaPromise = Promise.all([
    wantQuote ? fetchQuotesMap([sym]).catch(() => ({})) : Promise.resolve({ [sym]: liveStream.quote }),
    include_f5 ? fetchF5Snapshot(sym).catch(() => null) : Promise.resolve(null),
  ]);

  const secidPromise = resolveEmSecid(sym);
  const isCnOrHk = /^(sh|sz|bj)\d{6}$/.test(sym) || sym.startsWith('hk');
  // Structural invariant: `1d` (`分时') and `5d` (`5日') are ALWAYS `'intraday'`
  // line charts — never mutate `mode` to `'candle'` or pollute `ohlcv_bars`
  // under `1d`/`5d` with multi-day 5m/15m candlesticks.
  const mode = isIntra ? 'intraday' : 'candle';
  let bars = [];
  let prevClose = null;
  let holidayFallback1dBars = [];
  let holidayFallback1dPrev = null;

  if (mode === 'intraday') {
    const ndays = pcode === '5d' ? 5 : 1;
    const exp1dYmd = pcode === '1d' ? latestExpectedTradeDate(sym) : '';
    const open1dNow = pcode === '1d' && isMarketSessionOpenNow(sym);
    const rejectStale1d = (candBars, candPrev = null) => {
      if (pcode !== '1d' || !open1dNow || !isCnOrHk || !candBars?.length) return candBars;
      const bYmd = extractSeriesTradeDateYmd(candBars);
      if (bYmd && exp1dYmd && bYmd < exp1dYmd) {
        if (!holidayFallback1dBars.length) {
          holidayFallback1dBars = candBars;
          holidayFallback1dPrev = candPrev;
        }
        return [];
      }
      return candBars;
    };
    // Tencent minute/5d is ~86-130ms with zero WAF drops (and now attaches the real
    // companion broad/equal-weight yellow lead curve for `sh000001` / `sz399001` / `sz399006`!);
    // use primary for CN/HK except when `wantAuction' (`9:15-9:25' call auction) is requested.
    const isCnLeadIdx = /^(sh000|sz399|bj899)\d{3}$/.test(sym);
    if (isCnOrHk && !wantAuction) {
      try {
        const tcIntra = await fetchTencentIntradayFallback(sym, ndays);
        const cleanTc = rejectStale1d(tcIntra?.bars, tcIntra?.prevClose);
        if (cleanTc?.length) {
          bars = cleanTc;
          if (prevClose === null) prevClose = tcIntra.prevClose;
        }
      } catch { /* fall back to Eastmoney below */ }
    }
    const secid = !bars.length ? await secidPromise : null;
    if (!bars.length && secid) {
      try {
        const trendsHost = ndays > 1 ? 'push2his.eastmoney.com' : 'push2.eastmoney.com';
        const iscr = wantAuction ? 1 : 0;
        const u = `https://${trendsHost}/api/qt/stock/trends2/get?secid=${secid}&fields1=f1,f2,f3,f4,f5,f6,f7,f8,f9,f10,f11,f12,f13&fields2=f51,f52,f53,f54,f55,f56,f57,f58&ndays=${ndays}&iscr=${iscr}`;
        const d = (await fetchEmJsonWithMirror(u, { timeoutMs: background ? 2800 : 4200 }))?.data;
        if (d?.name && !getCanonicalName(sym)) rememberCanonicalName(sym, String(d.name));
        prevClose = toNum(d?.preClose);
        if (Array.isArray(d?.trends) && d.trends.length) {
          const usTzP = isUsSessionSym(sym);
          const emBars = rejectStale1d(
            d.trends.map((line) => {
              const p = String(line).split(',');
              const close = toNum(p[2]);
              const rawOpen = toNum(p[1]);
              const rawHigh = toNum(p[3]);
              const rawLow = toNum(p[4]);
              const rawAvg = toNum(p[7]);
              const fullTime = usTzP ? convertShanghaiTsToNewYork(p[0]) : String(p[0] || '');
              const hasLead =
                rawAvg !== null && close !== null && rawAvg > close * 0.5 && rawAvg < close * 1.5;
              const rec = {
                day: ndays === 1 ? fullTime.slice(11, 16) : fullTime.slice(5, 16),
                full_time: fullTime,
                open: rawOpen !== null && rawOpen > 0 ? rawOpen : close,
                close,
                high: rawHigh !== null && rawHigh > 0 ? rawHigh : close,
                low: rawLow !== null && rawLow > 0 ? rawLow : close,
                volume: toNum(p[5], 0),
                amount: toNum(p[6], 0),
                avg: hasLead ? rawAvg : null,
              };
              if (hasLead && isCnLeadIdx) rec._lead = true;
              return rec;
            })
          );
          if (emBars.length) {
            bars = emBars;
            ensureIntradayAvg(bars);
          }
        }
      } catch { /* fallback below */ }
    }
    if (!bars.length && (!isCnOrHk || wantAuction || isCnLeadIdx)) {
      try {
        const tcIntra = await fetchTencentIntradayFallback(sym, ndays);
        const cleanTc = rejectStale1d(tcIntra?.bars);
        if (cleanTc?.length) {
          bars = cleanTc;
          if (prevClose === null) prevClose = tcIntra.prevClose;
        }
      } catch { /* fall back to Eastmoney minute kline failover below */ }
    }
    // Direct domestic Eastmoney `kline/get` (`klt=1` for `1d`, `klt=5` for `5d`) failover:
    // covers global indices (`251.SOX`, `100.N225`, `100.KS11`), global/index futures (`104.CN00Y`,
    // `103.NQ00Y`, `220.IFM`), and sector boards (`90.BKxxxx`) where `trends2/get` resets TCP!
    const emIntraSecid = !bars.length ? (secid || (await secidPromise)) : null;
    if (!bars.length && emIntraSecid) {
      try {
        const klt = pcode === '1d' ? 1 : 5;
        const lmt = pcode === '1d' ? 420 : 680;
        const u = `https://push2his.eastmoney.com/api/qt/stock/kline/get?secid=${encodeURIComponent(emIntraSecid)}&fields1=f1,f2,f3,f4,f5,f6&fields2=f51,f52,f53,f54,f55,f56,f57,f58,f59,f60,f61&klt=${klt}&fqt=1&end=20500101&lmt=${lmt}`;
        const d = (await fetchEmJsonWithMirror(u, { timeoutMs: background ? 2800 : 3800 }))?.data;
        if (d?.name && !getCanonicalName(sym)) rememberCanonicalName(sym, String(d.name));
        if (Array.isArray(d?.klines) && d.klines.length) {
          const usTzP = isUsSessionSym(sym);
          const parsed = d.klines
            .map((line) => {
              const p = String(line).split(',');
              const ft = usTzP ? convertShanghaiTsToNewYork(p[0]) : String(p[0] || '');
              const close = toNum(p[2]);
              return {
                full_time: ft,
                open: toNum(p[1], close),
                close,
                high: toNum(p[3], close),
                low: toNum(p[4], close),
                volume: toNum(p[5], 0),
                amount: toNum(p[6], 0),
                change: toNum(p[9]),
                avg: null,
              };
            })
            .filter((b) => b.close !== null && b.close > 0 && b.full_time.length >= 16);
          if (parsed.length) {
            let sliced = parsed;
            if (pcode === '1d') {
              const latestDate = parsed[parsed.length - 1].full_time.slice(0, 10);
              sliced = parsed
                .filter((b) => b.full_time.startsWith(latestDate))
                .map(({ change: _c, ...b }) => ({ ...b, day: b.full_time.slice(11, 16) }));
              const firstMatched = parsed.find((b) => b.full_time.startsWith(latestDate));
              const preIdx = parsed.findIndex((b) => b.full_time.startsWith(latestDate)) - 1;
              if (prevClose === null) {
                prevClose =
                  (preIdx >= 0 ? parsed[preIdx].close : null) ??
                  toNum(d?.preKPrice) ??
                  toNum(d?.prePrice) ??
                  (firstMatched && firstMatched.change !== null
                    ? roundN(firstMatched.close - firstMatched.change, 4)
                    : firstMatched?.open ?? null);
              }
            } else {
              const dates = [...new Set(parsed.map((b) => b.full_time.slice(0, 10)))];
              const keepDates = new Set(dates.slice(-5));
              const firstKeepIdx = parsed.findIndex((b) => keepDates.has(b.full_time.slice(0, 10)));
              if (prevClose === null) {
                prevClose =
                  (firstKeepIdx > 0 ? parsed[firstKeepIdx - 1].close : null) ??
                  parsed[Math.max(0, firstKeepIdx)]?.open ??
                  toNum(d?.preKPrice);
              }
              sliced = parsed
                .filter((b) => keepDates.has(b.full_time.slice(0, 10)))
                .map(({ change: _c, ...b }) => ({ ...b, day: b.full_time.slice(5, 16) }));
            }
            const cleanEmK = rejectStale1d(sliced, prevClose);
            if (cleanEmK?.length) {
              bars = cleanEmK;
              ensureIntradayAvg(bars);
            }
          }
        }
      } catch { /* fall back below */ }
    }
    // Tertiary true 1-minute (`m1`) intraday failover for CN A-shares on `1d`:
    // isolate strictly to the latest trading date and compute intraday VWAP.
    if (!bars.length && pcode === '1d' && /^(sh|sz|bj)\d{6}$/.test(sym)) {
      try {
        const tc1m = await fetchTencentMinuteBars(sym, '1m', 260);
        if (tc1m.length) {
          const latestYmd = String(tc1m[tc1m.length - 1]?.full_time || '').slice(0, 10);
          if (!open1dNow || !exp1dYmd || latestYmd >= exp1dYmd) {
            const daySlice = /^\d{4}-\d{2}-\d{2}$/.test(latestYmd)
              ? tc1m.filter((b) => String(b.full_time || '').startsWith(latestYmd))
              : tc1m.slice(-241);
            bars = daySlice.map((b) => ({
              ...b,
              day: String(b.full_time || b.day || '').slice(-5),
            }));
            ensureIntradayAvg(bars);
          }
        }
      } catch { /* fall back to cached local series below */ }
    }
  }

  const fetchSinaUsMinuteBars = async (targetLim) => {
    const stepMap = { '1m': 1, '5m': 5, '15m': 15, '30m': 30, '60m': 60 };
    const sc = stepMap[pcode];
    if (!sc || !isUsSessionSym(sym)) return [];
    const raw = sym.slice(3).toUpperCase();
    const sinaSym =
      raw === '^IXIC'
        ? '.ixic'
        : raw === '^GSPC'
          ? '.inx'
          : raw === '^DJI'
            ? '.dji'
            : raw === '^SOX'
              ? '.sox'
              : raw.toLowerCase().replace(/-/g, '.');
    const u = `https://stock.finance.sina.com.cn/usstock/api/jsonp_v2.php/var%20_usmk=/US_MinKService.getMinK?symbol=${encodeURIComponent(sinaSym)}&type=${sc}&___qn=3`;
    const txt = await fetchText(u, { headers: SINA_HEADERS, timeoutMs: 3800 });
    const l = txt.indexOf('[');
    const r = txt.lastIndexOf(']');
    if (l < 0 || r <= l) return [];
    const arr = JSON.parse(txt.slice(l, r + 1));
    if (!Array.isArray(arr) || !arr.length) return [];
    return arr
      .slice(-Math.max(360, targetLim))
      .map((x) => {
        const dt = String(x?.d || '').trim();
        const c = toNum(x?.c);
        const o = toNum(x?.o, c);
        const h = toNum(x?.h, c);
        const lo = toNum(x?.l, c);
        return {
          day: dt.length >= 16 ? dt.slice(5, 16) : dt,
          full_time: dt.length >= 16 ? dt.slice(0, 16) : dt,
          open: o !== null && o > 0 ? o : c,
          high: h !== null && h > 0 ? h : c,
          low: lo !== null && lo > 0 ? lo : c,
          close: c,
          volume: toNum(x?.v, 0),
          amount: toNum(x?.a, 0),
        };
      })
      .filter((b) => b.close !== null && b.close > 0);
  };

  const fetchTrendsAggregatedMinuteBars = async (secidVal) => {
    const stepMap = { '1m': 1, '5m': 5, '15m': 15, '30m': 30, '60m': 60 };
    const step = stepMap[pcode];
    if (!step || !secidVal) return [];
    const u = `https://push2his.eastmoney.com/api/qt/stock/trends2/get?secid=${encodeURIComponent(secidVal)}&fields1=f1,f2,f3,f4,f5,f6,f7,f8,f9,f10,f11,f12,f13&fields2=f51,f52,f53,f54,f55,f56,f57,f58&ndays=5&iscr=0`;
    const d = (await fetchEmJsonWithMirror(u, { timeoutMs: 2800 }))?.data;
    if (!Array.isArray(d?.trends) || !d.trends.length) return [];
    if (d?.name && !getCanonicalName(sym)) rememberCanonicalName(sym, String(d.name));
    const usTzP = isUsSessionSym(sym);
    const isHk = sym.startsWith('hk');
    const isCn = /^(sh|sz|bj)\d{6}$/.test(sym);
    const pad2 = (n) => String(n).padStart(2, '0');
    const buckets = new Map();
    for (const line of d.trends) {
      const p = String(line).split(',');
      const c = toNum(p[2]);
      if (c === null || c <= 0) continue;
      const ft = usTzP ? convertShanghaiTsToNewYork(p[0]) : String(p[0] || '');
      const vol = toNum(p[5], 0);
      if (!isRegularSubdailyTs(sym, '1d', ft, vol)) continue;
      const m = ft.match(/^(\d{4}-\d{2}-\d{2})\s+(\d{2}):(\d{2})/);
      if (!m) continue;
      const ymd = m[1];
      const tot = Number(m[2]) * 60 + Number(m[3]);
      let bMin = tot;
      if (step > 1) {
        if (usTzP) {
          const rel = Math.max(1, tot - 570);
          bMin = Math.min(960, 570 + Math.ceil(rel / step) * step);
        } else if (isHk) {
          const s0 = tot <= 720 ? 570 : 780;
          const s1 = tot <= 720 ? 720 : 960;
          const rel = Math.max(1, tot - s0);
          bMin = Math.min(s1, s0 + Math.ceil(rel / step) * step);
        } else if (isCn) {
          const s0 = tot <= 690 ? 570 : 780;
          const s1 = tot <= 690 ? 690 : 900;
          const rel = Math.max(1, tot - s0);
          bMin = Math.min(s1, s0 + Math.ceil(rel / step) * step);
        } else {
          bMin = Math.floor(tot / step) * step;
        }
      }
      const hhmm = `${pad2(Math.floor(bMin / 60))}:${pad2(bMin % 60)}`;
      const bTs = `${ymd} ${hhmm}`;
      const rawO = toNum(p[1]);
      const rawH = toNum(p[3]);
      const rawL = toNum(p[4]);
      const o = rawO !== null && rawO > 0 ? rawO : c;
      const h = Math.max(rawH !== null && rawH > 0 ? rawH : c, o, c);
      const lo = Math.min(rawL !== null && rawL > 0 ? rawL : c, o, c);
      const amt = toNum(p[6], 0);
      const prev = buckets.get(bTs);
      if (!prev) {
        buckets.set(bTs, {
          day: `${ymd.slice(5, 10)} ${hhmm}`,
          full_time: bTs,
          open: o,
          high: h,
          low: lo,
          close: c,
          volume: vol,
          amount: amt,
        });
      } else {
        prev.high = Math.max(prev.high, h);
        prev.low = Math.min(prev.low, lo);
        prev.close = c;
        prev.volume = roundN(prev.volume + vol, 2);
        prev.amount = roundN(prev.amount + amt, 2);
      }
    }
    return [...buckets.values()];
  };

  const fetchSinaUsDailyBars = async (targetLim) => {
    if (!isDailyPlus || !isUsSessionSym(sym)) return [];
    const raw = sym.slice(3).toUpperCase();
    const sinaSym =
      raw === '^IXIC'
        ? '.ixic'
        : raw === '^GSPC'
          ? '.inx'
          : raw === '^DJI'
            ? '.dji'
            : raw === '^SOX'
              ? '.sox'
              : raw.toLowerCase().replace(/-/g, '.');
    const u = `https://stock.finance.sina.com.cn/usstock/api/jsonp_v2.php/var%20_usdk=/US_MinKService.getDailyK?symbol=${encodeURIComponent(sinaSym)}&___qn=3`;
    const txt = await fetchText(u, { headers: SINA_HEADERS, timeoutMs: 4200 });
    const l = txt.indexOf('[');
    const r = txt.lastIndexOf(']');
    if (l < 0 || r <= l) return [];
    const arr = JSON.parse(txt.slice(l, r + 1));
    if (!Array.isArray(arr) || !arr.length) return [];
    const needAgg = pcode === '1W' || pcode === '1M' || pcode === '1Q' || pcode === '1Y';
    const rawLim = pcode === '1Y' ? 6000 : needAgg ? Math.max(1200, targetLim * 6) : Math.max(360, targetLim);
    let mapped = arr
      .slice(-rawLim)
      .map((x) => {
        const d = String(x?.d || '').slice(0, 10);
        const c = toNum(x?.c);
        const o = toNum(x?.o, c);
        const h = toNum(x?.h, c);
        const lo = toNum(x?.l, c);
        return {
          day: d,
          full_time: d,
          open: o !== null && o > 0 ? o : c,
          high: h !== null && h > 0 ? h : c,
          low: lo !== null && lo > 0 ? lo : c,
          close: c,
          volume: toNum(x?.v, 0),
          amount: toNum(x?.a, 0),
        };
      })
      .filter((b) => b.close !== null && b.close > 0 && /^\d{4}-\d{2}-\d{2}$/.test(b.day));
    if (needAgg && mapped.length) {
      mapped = aggregateDailyBars(mapped, pcode);
    }
    return mapped.slice(-Math.max(360, targetLim));
  };

  const SINA_GLOBAL_DAYLINE_CODES = {
    'yh_^KS11': 'KOSPI',
    'yh_^N225': 'NKY',
    'yh_^GDAXI': 'DAX',
    'yh_^FTSE': 'UKX',
    'yh_^FCHI': 'CAC',
  };

  const fetchSinaGlobalIndexDailyBars = async (targetLim) => {
    const gcode = isDailyPlus ? SINA_GLOBAL_DAYLINE_CODES[sym] : null;
    if (!gcode) return [];
    const u = `https://stock.finance.sina.com.cn/usstock/api/jsonp_v2.php/var%20_gidx=/Global_IndexService.getDayLine?symbol=${encodeURIComponent(gcode)}&num=1000`;
    const txt = await fetchText(u, { headers: SINA_HEADERS, timeoutMs: 4200 });
    const l = txt.indexOf('[');
    const r = txt.lastIndexOf(']');
    if (l < 0 || r <= l) return [];
    const arr = JSON.parse(txt.slice(l, r + 1));
    if (!Array.isArray(arr) || !arr.length) return [];
    const needAgg = pcode === '1W' || pcode === '1M' || pcode === '1Q' || pcode === '1Y';
    let mapped = arr
      .map((x) => {
        const d = String(x?.d || '').slice(0, 10);
        const c = toNum(x?.c);
        const o = toNum(x?.o, c);
        const h = toNum(x?.h, c);
        const lo = toNum(x?.l, c);
        return {
          day: d,
          full_time: d,
          open: o !== null && o > 0 ? o : c,
          high: h !== null && h > 0 ? h : c,
          low: lo !== null && lo > 0 ? lo : c,
          close: c,
          volume: toNum(x?.v, 0),
          amount: toNum(x?.a, 0),
        };
      })
      .filter((b) => b.close !== null && b.close > 0 && /^\d{4}-\d{2}-\d{2}$/.test(b.day));
    if (needAgg && mapped.length) {
      mapped = aggregateDailyBars(mapped, pcode);
    }
    return mapped.slice(-Math.max(360, targetLim));
  };

  // Fast Tencent / Sina Primary for candles (90-220ms, zero Eastmoney push2his WAF stall)
  const runCandleFetch = async (targetFetchLim) => {
    let fetched = [];
    if (isDailyPlus && SINA_GLOBAL_DAYLINE_CODES[sym]) {
      try {
        const gDaily = await fetchSinaGlobalIndexDailyBars(targetFetchLim);
        if (gDaily.length) fetched = gDaily;
      } catch { /* fail over below */ }
    }
    if (!fetched.length && isDailyPlus && (isCnOrHk || sym.startsWith('yh_'))) {
      try {
        const tcBars = await fetchTencentCandleFallback(sym, pcode, adjMode, targetFetchLim);
        if (tcBars.length) fetched = tcBars;
      } catch { /* fail over below */ }
    }
    if (!fetched.length && isDailyPlus && isUsSessionSym(sym)) {
      try {
        const usDaily = await fetchSinaUsDailyBars(targetFetchLim);
        if (usDaily.length) fetched = usDaily;
      } catch { /* fail over below */ }
    }
    const isMinP = ['1m', '5m', '15m', '30m', '60m'].includes(pcode);
    if (!fetched.length && isMinP && /^(sh|sz|bj)\d{6}$/.test(sym)) {
      try {
        const tcMin = await fetchTencentMinuteBars(sym, pcode, targetFetchLim);
        if (tcMin.length) fetched = tcMin;
      } catch { /* fail over to Sina / Eastmoney below */ }
    }
    if (!fetched.length && isMinP && isUsSessionSym(sym)) {
      try {
        const usMin = await fetchSinaUsMinuteBars(targetFetchLim);
        if (usMin.length) {
          fetched = usMin;
          // Sina `.inx` / `.dji` index feeds can lag by ~15-30m intraday; stitch real-time
          // Eastmoney `trends2` tail candles onto Sina's 1023-bar deep history!
          if ((sym === 'yh_^GSPC' || sym === 'yh_^DJI') && isMarketSessionOpenNow(sym)) {
            const secidIdx = await secidPromise;
            const liveTail = await fetchTrendsAggregatedMinuteBars(secidIdx).catch(() => []);
            if (liveTail.length) {
              const lastSinaTs = String(fetched[fetched.length - 1]?.full_time || '');
              const newer = liveTail.filter((b) => String(b.full_time || '') >= lastSinaTs);
              if (newer.length) {
                fetched = [
                  ...fetched.filter((b) => String(b.full_time || '') < String(newer[0].full_time || '')),
                  ...newer,
                ];
              }
            }
          }
        }
      } catch { /* fail over to trends2 aggregation below */ }
    }
    const kltMap = {
      '1m': 1, '5m': 5, '15m': 15, '30m': 30, '60m': 60,
      '1D': 101, '1W': 102, '1M': 103, '1Q': 104, '1Y': 106,
    };
    const fqtMap = { none: 0, qfq: 1, hfq: 2 };
    const secid = !fetched.length ? await secidPromise : null;
    if (!fetched.length && secid && kltMap[pcode]) {
      try {
        const u = `https://push2his.eastmoney.com/api/qt/stock/kline/get?secid=${secid}&fields1=f1,f2,f3,f4,f5,f6&fields2=f51,f52,f53,f54,f55,f56,f57,f58,f59,f60,f61&klt=${kltMap[pcode]}&fqt=${fqtMap[adjMode] ?? 1}&end=20500101&lmt=${targetFetchLim}`;
        const d = (await fetchEmJsonWithMirror(u, { timeoutMs: 2600 }))?.data;
        if (d?.name && !getCanonicalName(sym)) rememberCanonicalName(sym, String(d.name));
        if (Array.isArray(d?.klines) && d.klines.length) {
          const usTzP = isUsSessionSym(sym);
          const needAgg = pcode === '1Q' || pcode === '1Y';
          fetched = d.klines
            .map((line) => {
              const p = String(line).split(',');
              const rawDt = usTzP && pcode.endsWith('m')
                ? convertShanghaiTsToNewYork(p[0])
                : String(p[0] || '');
              return {
                day: pcode.endsWith('m') ? rawDt.slice(5, 16) : rawDt.slice(0, 10),
                full_time: rawDt,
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
            .filter((b) => b.close !== null && (!needAgg || /^\d{4}-\d{2}-\d{2}$/.test(b.day)));
        }
      } catch { /* fail over below */ }
    }
    if (!fetched.length && isMinP && secid) {
      try {
        const aggMin = await fetchTrendsAggregatedMinuteBars(secid);
        if (aggMin.length) fetched = aggMin.slice(-Math.max(360, targetFetchLim));
      } catch { /* fail over below */ }
    }
    return fetched;
  };

  let fetchedFromFullPull = !canDeltaTail;
  if (mode === 'candle') {
    bars = await runCandleFetch(candleFetchLim);
  }

  if (!bars.length) {
    const isAgg = pcode === '1W' || pcode === '1M' || pcode === '1Q' || pcode === '1Y';
    const scMap = { '1d': 1, '5d': 15, '1m': 1, '5m': 5, '15m': 15, '30m': 30, '60m': 60 };
    const sc = scMap[pcode] || 240;
    const fetchLim = pcode === '1Y' ? 2000 : isAgg ? 800 : storeLim + 65;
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
          const effSc = [5, 15, 30, 60].includes(sc) ? sc : 5;
          const url = `https://stock2.finance.sina.com.cn/futures/api/jsonp.php/var%20_${fut}_${effSc}/InnerFuturesNewService.getFewMinLine?symbol=${fut}&type=${effSc}`;
          const txt = await fetchText(url, { headers: SINA_HEADERS, encoding: 'gb18030' });
          const l = txt.indexOf('[');
          const r = txt.lastIndexOf(']');
          if (l >= 0 && r > l) {
            rawBars = JSON.parse(txt.slice(l, r + 1))
              .slice(-fetchLim)
              .map((x) => ({
                day: String(x.d || '').slice(5, 16),
                full_time: String(x.d || '').slice(0, 16),
                open: toNum(x.o),
                high: toNum(x.h),
                low: toNum(x.l),
                close: toNum(x.c),
                volume: toNum(x.v, 0),
              }));
          }
        }
      } else if (sym.startsWith('hf_') && sc === 240) {
        const gfCode = sym.slice(3).toUpperCase();
        const url = `https://stock2.finance.sina.com.cn/futures/api/jsonp.php/var%20_gf_${gfCode}=/GlobalFuturesService.getGlobalFuturesDailyKLine?symbol=${encodeURIComponent(gfCode)}`;
        const txt = await fetchText(url, { headers: SINA_HEADERS, timeoutMs: 3800 });
        const l = txt.indexOf('[');
        const r = txt.lastIndexOf(']');
        if (l >= 0 && r > l) {
          rawBars = JSON.parse(txt.slice(l, r + 1))
            .slice(-fetchLim)
            .map((x) => ({
              day: String(x.date || '').slice(0, 10),
              full_time: String(x.date || '').slice(0, 10),
              open: toNum(x.open),
              high: toNum(x.high),
              low: toNum(x.low),
              close: toNum(x.close),
              volume: toNum(x.volume, 0),
            }))
            .filter((b) => b.close !== null && b.close > 0);
        }
      } else if (sym.startsWith('yh_') || sym.startsWith('hf_')) {
        const yhMap = { hf_GC: 'GC=F', hf_SI: 'SI=F', hf_CL: 'CL=F', hf_OIL: 'BZ=F', hf_HG: 'HG=F' };
        const yh = sym.startsWith('yh_') ? sym.slice(3) : yhMap[sym] || sym.slice(3);
        const effYhSc = sc === 1 ? 1 : sc;
        const interval = pcode === '1Y' ? '1mo' : effYhSc === 240 ? '1d' : `${effYhSc}m`;
        const range =
          pcode === '1Y'
            ? 'max'
            : effYhSc === 240
              ? fetchLim > 2200
                ? 'max'
                : isAgg || fetchLim > 520
                  ? '10y'
                  : '2y'
              : effYhSc === 60
                ? '3mo'
                : effYhSc >= 15
                  ? '1mo'
                  : pcode === '1d'
                    ? '1d'
                    : '5d';
        const url = `https://query1.finance.yahoo.com/v8/finance/chart/${encodeURIComponent(yh)}?range=${range}&interval=${interval}`;
        const payload = JSON.parse(await fetchText(url));
        const res = payload?.chart?.result?.[0];
        if (res) {
          const ts = res.timestamp || [];
          const q = res.indicators?.quote?.[0] || {};
          const usTzP = isUsSessionSym(sym);
          for (let i = 0; i < ts.length; i++) {
            const o = toNum(q.open?.[i]);
            const h = toNum(q.high?.[i]);
            const l = toNum(q.low?.[i]);
            const c = toNum(q.close?.[i]);
            if (o === null || h === null || l === null || c === null) continue;
            const ms = ts[i] * 1000;
            const ny = usTzP ? formatEpochMsInNewYork(ms) : null;
            const iso = new Date(ms).toISOString();
            const fullTime =
              effYhSc === 240
                ? (ny ? ny.dateYmd : iso.slice(0, 10))
                : (ny ? ny.fullTime : `${iso.slice(0, 10)} ${iso.slice(11, 16)}`);
            const dayStr =
              effYhSc === 240
                ? fullTime.slice(0, 10)
                : pcode === '1d'
                  ? fullTime.slice(11, 16)
                  : fullTime.slice(5, 16);
            rawBars.push({
              day: dayStr,
              full_time: fullTime,
              open: o,
              high: h,
              low: l,
              close: c,
              volume: toNum(q.volume?.[i], 0),
            });
          }
        }
      } else if (!isIntra && /^(sh|sz|bj)\d{6}$/.test(sym)) {
        const effSc = [5, 15, 30, 60, 240].includes(sc) ? sc : 240;
        const sinaLim = Math.min(1023, Math.max(80, fetchLim));
        const url = `https://quotes.sina.cn/cn/api/json_v2.php/CN_MarketDataService.getKLineData?symbol=${sym}&scale=${effSc}&ma=no&datalen=${sinaLim}`;
        const arr = JSON.parse(await fetchText(url, { headers: SINA_HEADERS })) || [];
        rawBars = arr
          .map((r) => ({
            day: effSc === 240 ? String(r.day).slice(0, 10) : String(r.day).slice(5, 16),
            full_time: effSc === 240 ? String(r.day).slice(0, 10) : String(r.day).slice(0, 16),
            open: toNum(r.open),
            high: toNum(r.high),
            low: toNum(r.low),
            close: toNum(r.close),
            volume: normalizeProviderVolume(sym, r.volume, 'sina-kline'),
          }))
          .filter((b) => b.close !== null);
        markSeriesExhausted(rawBars, rawBars.length > 0 && rawBars.length < Math.min(sinaLim - 25, 980));
      }
      if (isAgg) rawBars = aggregateDailyBars(rawBars, pcode);
      if (mode === 'intraday') {
        // Never allow daily `YYYY-MM-DD' bars to masquerade as intraday minute points
        rawBars = rawBars.filter((b) => String(b.full_time || b.day || '').includes(':'));
        if (pcode === '1d' && rawBars.length) {
          const latestYmd = String(rawBars[rawBars.length - 1]?.full_time || '').slice(0, 10);
          if (/^\d{4}-\d{2}-\d{2}$/.test(latestYmd)) {
            rawBars = rawBars.filter((b) => String(b.full_time || '').startsWith(latestYmd));
          }
          rawBars = rawBars.map((b) => ({
            ...b,
            day: String(b.full_time || b.day || '').slice(-5),
          }));
        }
        ensureIntradayAvg(rawBars);
      } else {
        enrichTechnicalIndicators(rawBars, indCfg);
      }
      bars = rawBars.slice(-storeLim);
    } catch { /* fall through to lastGoodCache below */ }
  }

  const [qmap, f5] = await metaPromise;
  const rawQuote = qmap[sym] || { symbol: sym, name: sym, market: marketTagOf(sym) };
  const canonName = getCanonicalName(sym);
  const quote = canonName
    ? { ...rawQuote, name: canonName, decimals: isCnFundSym(sym) ? 3 : rawQuote.decimals ?? null }
    : rawQuote;
  // Weekday exchange holiday detection (e.g. New Year's Day / Spring Festival):
  // if the live exchange quote itself reports `trade_date === holidayBarsYmd < expTradeYmd`,
  // the exchange is closed for a holiday today so the latest settled session IS valid!
  const quoteTd = String(quote?.trade_date || '').slice(0, 10);
  if (
    !bars.length &&
    pcode === '1d' &&
    holidayFallback1dBars.length &&
    quoteTd &&
    quoteTd < expTradeYmd &&
    extractSeriesTradeDateYmd(holidayFallback1dBars) === quoteTd
  ) {
    bars = holidayFallback1dBars;
    if (prevClose === null && holidayFallback1dPrev !== null) {
      prevClose = holidayFallback1dPrev;
    }
  }
  if (prevClose === null) prevClose = toNum(quote.prev_close);

  let isSyntheticStub = false;
  if (!bars.length) {
    const expYmdForFallback = pcode === '1d' ? latestExpectedTradeDate(sym) : '';
    const blockYesterday1d = pcode === '1d' && isCnOrHk && isMarketSessionOpenNow(sym);
    const stale = lastGoodGet(ckey);
    if (
      stale?.bars?.length &&
      (!blockYesterday1d || extractSeriesTradeDateYmd(stale.bars) >= expYmdForFallback)
    ) {
      return {
        ...stale,
        quote: quote?.last ? quote : stale.quote,
        f5: f5 || stale.f5,
        stale: true,
      };
    }
    const dbHit = getCachedBars(effStateDir, sym, pcode, adjMode, 0);
    if (
      dbHit?.bars?.length &&
      (!blockYesterday1d || extractSeriesTradeDateYmd(dbHit.bars) >= expYmdForFallback)
    ) {
      const cleanDbBars = sanitizeBars(dbHit.bars, sym, pcode, wantAuction);
      if (cleanDbBars.length) {
        if (indicator_cfg && dbHit.mode === 'candle') {
          enrichTechnicalIndicators(cleanDbBars, indCfg);
        }
        return {
          symbol: sym, name: quote.name || sym, period: pcode, adj: adjMode,
          mode: dbHit.mode, prev_close: prevClose ?? dbHit.prev_close,
          exhausted: dbHit.exhausted, bars: cleanDbBars, quote, f5,
          drawings: loadSymbolDrawings(effStateDir, sym),
          note_dates: scanSymbolOrgNoteDates(effStateDir, sym),
          stale: true,
        };
      }
    }
    // Tier-1 single-day `1d` intraday during an active session MUST show a clean
    // loading/empty canvas until today's first tick/minute arrives — never fake a daily bar!
    if (quote?.last && mode !== 'intraday') {
      const px = quote.last;
      isSyntheticStub = true;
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

  // Never persist emergency 1-bar quote stubs into permanent `ohlcv_bars` or 90s memCache!
  if (isSyntheticStub) {
    return {
      symbol: sym,
      name: getCanonicalName(sym) || quote.name || sym,
      period: pcode,
      adj: adjMode,
      mode,
      prev_close: prevClose,
      exhausted: false,
      stale: true,
      bars,
      quote,
      f5,
      drawings: loadSymbolDrawings(effStateDir, sym),
      note_dates: scanSymbolOrgNoteDates(effStateDir, sym),
    };
  }

  let finalExhausted = Boolean(localHit.exhausted_head);
  if (bars.length) {
    const providerExh = bars._exhausted;
    bars = sanitizeBars(bars, sym, pcode, wantAuction);
    if (mode === 'intraday') {
      ensureIntradayAvg(bars);
      const refOpen = toNum(bars[0]?.open) ?? toNum(bars[0]?.close);
      if (
        refOpen &&
        refOpen > 0 &&
        (!Number.isFinite(prevClose) || prevClose <= 0 || prevClose < refOpen * 0.35 || prevClose > refOpen * 2.8)
      ) {
        prevClose = refOpen;
      }
    }
    const exhCap = storeLim >= 8000 ? storeLim - 25 : Math.min(storeLim - 25, 960);
    const exh =
      mode === 'candle' &&
      fetchedFromFullPull &&
      bars.length > 0 &&
      (providerExh !== undefined ? Boolean(providerExh) : bars.length < exhCap);
    let upRes = upsertOhlcvBars(effStateDir, sym, pcode, adjMode, bars, {
      mode,
      prev_close: prevClose,
      exhausted_head: fetchedFromFullPull ? exh : undefined,
      allow_partial_drift_abort: canDeltaTail,
      replace_all: mode === 'intraday' && pcode === '1d' && bars.length >= 1,
    });
    // If delta overlap detected a `qfq`/`hfq` dividend/split shift, re-pull full adjusted series once!
    if (upRes.drift_need_full_refresh && mode === 'candle') {
      const rawFull = await runCandleFetch(storeLim + 65);
      const fullProvExh = rawFull?._exhausted;
      const fullFetched = sanitizeBars(rawFull, sym, pcode);
      if (fullFetched.length) {
        fetchedFromFullPull = true;
        const fullExhCap = storeLim >= 8000 ? storeLim - 25 : Math.min(storeLim - 25, 960);
        const fullExh =
          fullProvExh !== undefined
            ? Boolean(fullProvExh)
            : fullFetched.length < fullExhCap;
        upRes = upsertOhlcvBars(effStateDir, sym, pcode, adjMode, fullFetched, {
          mode,
          prev_close: prevClose,
          exhausted_head: fullExh,
          replace_all: true,
        });
      }
    }
    const mergedRowHit = queryOhlcvBars(effStateDir, sym, pcode, adjMode, {
      limit: storeLim + 90,
      includeAuction: wantAuction,
    });
    if (mergedRowHit.bars.length) {
      const mergedBars = sanitizeBars(mergedRowHit.bars, sym, pcode, wantAuction);
      if (mode === 'candle') {
        enrichTechnicalIndicators(mergedBars, indCfg);
      } else {
        ensureIntradayAvg(mergedBars);
      }
      bars = mergedBars.slice(-storeLim);
      const totStored = Number(mergedRowHit.watermark?.item_count) || mergedBars.length;
      finalExhausted = Boolean(mergedRowHit.exhausted_head) && bars.length >= totStored;
    } else if (mode === 'candle') {
      enrichTechnicalIndicators(bars, indCfg);
      bars = bars.slice(-storeLim);
      finalExhausted = exh;
    }
  }
  const result = cacheSet(ckey, {
    symbol: sym,
    name: getCanonicalName(sym) || quote.name || sym,
    period: pcode,
    adj: adjMode,
    mode,
    prev_close: prevClose,
    exhausted: finalExhausted,
    bars,
    quote,
    f5,
    drawings: loadSymbolDrawings(effStateDir, sym),
    note_dates: scanSymbolOrgNoteDates(effStateDir, sym),
  });
  syncLiveStreamBaseline(result);
  return result;
}

// Bounded-concurrency sibling-period warmer for instant (0ms) period switching.
// Yields immediately whenever a new foreground `fetchKline` click arrives.
async function prefetchKlinePeriods(
  rawSymbol,
  { periods = [], adj = 'qfq', days = 360, indicator_cfg = null, state_dir } = {}
) {
  const startFg = fgKlineSeq;
  const sym = await resolveSymbol(rawSymbol);
  const effStateDir = state_dir || getDefaultStateDir();
  const list = Array.isArray(periods) ? periods.filter(Boolean).slice(0, 12) : [];
  const items = [];
  const conc = 2;
  let cursor = 0;
  await Promise.all(
    Array.from({ length: Math.min(conc, list.length) }, async () => {
      while (cursor < list.length) {
        if (fgKlineSeq !== startFg) break;
        const pcode = list[cursor++];
        try {
          const kl = await fetchKline(sym, {
            period: pcode,
            days,
            adj,
            include_f5: false,
            indicator_cfg,
            state_dir: effStateDir,
            background: true,
          });
          if (kl?.bars?.length) items.push(kl);
        } catch { /* best-effort prefetch */ }
      }
    })
  );
  return { symbol: sym, items };
}


// Latest settled/expected trading date (`YYYY-MM-DD') in SYMBOL's native exchange timezone,
// honoring statutory holidays (`2027-01-01' -> `2026-12-31') and `exchange_sessions` ground truth.
function latestExpectedTradeDate(sym = '', stateDir = null) {
  return resolveSettledTradeDate(stateDir || getDefaultStateDir(), sym || 'sh000001');
}

function countWeekdaysBetween(fromYmd, toYmd) {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(fromYmd) || !/^\d{4}-\d{2}-\d{2}$/.test(toYmd)) return 0;
  if (fromYmd >= toYmd) return 0;
  const t0 = Date.parse(`${fromYmd}T00:00:00Z`);
  const t1 = Date.parse(`${toYmd}T00:00:00Z`);
  if (!Number.isFinite(t0) || !Number.isFinite(t1) || t1 <= t0) return 0;
  let days = 0;
  for (let t = t0 + 86400000; t <= t1; t += 86400000) {
    const wd = new Date(t).getUTCDay();
    if (wd !== 0 && wd !== 6) days += 1;
  }
  return days;
}

function getMarketDataSyncStatus(stateDir, watchSymbols = [], benchmarkSymbols = []) {
  const effStateDir = stateDir || getDefaultStateDir();
  const targets = [...new Set([...(benchmarkSymbols || []), ...(watchSymbols || [])].filter(Boolean))];
  const effectiveExpectedFor = (sym) => resolveSettledTradeDate(effStateDir, sym);
  const expectedDate = effectiveExpectedFor('sh000001');
  const rawLastSyncDate = getMeta(effStateDir, 'last_sync_trade_date') || '';
  const lastSyncDate = rawLastSyncDate > expectedDate ? expectedDate : rawLastSyncDate;
  const lastSyncAt = getMeta(effStateDir, 'last_sync_at') || '';
  const lastSyncScope = getMeta(effStateDir, 'last_sync_scope') || 'watchlist';
  const lastSyncSummary = getMeta(effStateDir, 'last_sync_summary') || '';
  const watermarks = listSymbolDailyWatermarks(effStateDir, [...new Set(['sh000001', ...targets])]);
  const syncedToday = Boolean(lastSyncDate && lastSyncDate >= expectedDate);
  const unsynced = [];
  for (const sym of targets) {
    const wm = watermarks.get(sym);
    const symExpected = effectiveExpectedFor(sym);
    if (!wm || !wm.last_day || wm.last_day < symExpected || (wm.count < 20 && !wm.exhausted_head)) {
      unsynced.push(sym);
    }
  }
  const missingDays = lastSyncDate
    ? countWeekdaysBetween(lastSyncDate, expectedDate)
    : unsynced.length > 0
      ? 1
      : 0;
  const effUnsynced = syncedToday && unsynced.length <= Math.ceil(targets.length * 0.25) ? [] : unsynced;
  const stats = getDbStats(effStateDir);
  const categories = getWarehouseCategoryStats(effStateDir, targets, effectiveExpectedFor);
  const clk = getExchangeSessionClock('sh000001');
  return {
    expected_trade_date: expectedDate,
    session_phase: clk?.phase || '',
    post_close_settled: clk?.phase === 'closed',
    last_sync_date: lastSyncDate || categories?.daily?.coverage_to || '',
    last_sync_at: lastSyncAt,
    last_sync_scope: lastSyncScope,
    last_sync_summary: lastSyncSummary,
    target_count: targets.length,
    synced_count: Math.max(0, targets.length - effUnsynced.length),
    unsynced_count: effUnsynced.length,
    unsynced_symbols: effUnsynced.slice(0, 32),
    missing_trade_days: effUnsynced.length > 0 ? Math.max(1, missingDays) : 0,
    needs_sync: effUnsynced.length > 0,
    categories,
    db_stats: stats,
  };
}

let activeWarehouseSyncPromise = null;
let cancelWarehouseSyncRequested = false;

function cancelMarketDataWarehouseSync() {
  if (activeWarehouseSyncPromise) {
    cancelWarehouseSyncRequested = true;
    return { cancelling: true, active: true };
  }
  return { cancelling: false, active: false };
}

async function fetchActiveCnUniverseSymbols(limit = 300) {
  const cap = Math.max(20, Math.min(5600, Number(limit) || 300));
  const ckey = `cn_universe_syms:${cap <= 320 ? 320 : 'all'}`;
  const hit = cacheGet(ckey, 10 * 60 * 1000);
  if (Array.isArray(hit) && hit.length >= Math.min(cap, 40)) {
    return hit.slice(0, cap);
  }
  const syms = [];
  const seen = new Set();
  const pushSym = (s) => {
    if (s && !seen.has(s)) {
      seen.add(s);
      syms.push(s);
    }
  };
  const pageSize = 200;
  const maxPages = Math.ceil(cap / pageSize);
  try {
    const fs = 'm:0+t:6,m:0+t:80,m:1+t:2,m:1+t:23';
    for (let pn = 1; pn <= maxPages && syms.length < cap; pn++) {
      if (cancelWarehouseSyncRequested) break;
      const u = `https://push2.eastmoney.com/api/qt/clist/get?pn=${pn}&pz=${pageSize}&po=1&np=1&fltt=2&invt=2&fid=f6&fs=${fs}&fields=f12,f13,f14,f2`;
      const d = await fetchEmJsonWithMirror(u, { timeoutMs: 3800 });
      const arr = d?.data?.diff || [];
      if (!Array.isArray(arr) || !arr.length) break;
      for (const it of arr) {
        const code = String(it?.f12 || '').trim();
        const m = Number(it?.f13);
        const px = toNum(it?.f2);
        if (!/^\d{6}$/.test(code) || px === null || px <= 0) continue;
        const sym = m === 1 ? `sh${code}` : /^(920|8|4)/.test(code) ? `bj${code}` : `sz${code}`;
        if (it?.f14) rememberCanonicalName(sym, String(it.f14));
        pushSym(sym);
      }
      if (arr.length < pageSize * 0.7) break;
    }
  } catch { /* fallback to Sina paginated universe below */ }

  if (syms.length < Math.min(cap, 60)) {
    const sPages = Math.min(60, Math.ceil(cap / 100));
    const batchSize = 10;
    let reachedEnd = false;
    for (let base = 1; base <= sPages && syms.length < cap && !reachedEnd; base += batchSize) {
      if (cancelWarehouseSyncRequested) break;
      const pageNums = [];
      for (let k = 0; k < batchSize && base + k <= sPages; k++) pageNums.push(base + k);
      const batchRes = await Promise.all(
        pageNums.map((pn) => {
          const su = `https://vip.stock.finance.sina.com.cn/quotes_service/api/json_v2.php/Market_Center.getHQNodeDataSimple?page=${pn}&num=100&sort=amount&asc=0&node=hs_a`;
          return fetchText(su, { headers: SINA_HEADERS, timeoutMs: 4200, retries: 1 })
            .then((t) => JSON.parse(t))
            .catch(() => null);
        })
      );
      for (const arr of batchRes) {
        if (!Array.isArray(arr) || !arr.length) {
          reachedEnd = true;
          continue;
        }
        for (const it of arr) {
          const sym = String(it?.symbol || '').trim().toLowerCase();
          if (/^(sh|sz|bj)\d{6}$/.test(sym) && toNum(it?.trade, 0) > 0) {
            if (it?.name) rememberCanonicalName(sym, String(it.name));
            pushSym(sym);
          }
        }
        if (arr.length < 70) reachedEnd = true;
      }
    }
  }
  if (syms.length >= 20) cacheSet(ckey, syms);
  return syms.slice(0, cap);
}

async function syncMarketDataWarehouse(
  stateDir,
  {
    scope = 'watchlist',
    datasets = null,
    span = 'incremental',
    symbols = [],
    periods = null,
    days = null,
    force = false,
    extraHooks = null,
    onProgress = null,
  } = {}
) {
  if (activeWarehouseSyncPromise) return activeWarehouseSyncPromise;
  const effStateDir = stateDir || getDefaultStateDir();
  const effScope = ['watchlist', 'core_indices', 'all_cn'].includes(scope) ? scope : 'watchlist';
  const effSpan = ['incremental', '1y', '3y', 'all'].includes(span) ? span : 'incremental';
  const validDs = new Set(['daily', 'min5_60', 'min1_intra', 'f9_finance', 'market_review']);
  const effDatasets =
    Array.isArray(datasets) && datasets.length
      ? datasets.filter((d) => validDs.has(d))
      : effScope === 'watchlist'
        ? ['daily', 'min5_60', 'f9_finance']
        : ['daily'];
  if (!effDatasets.length) effDatasets.push('daily');
  cancelWarehouseSyncRequested = false;

  activeWarehouseSyncPromise = (async () => {
    const t0 = Date.now();
    const coreCnIndices = [
      'sh000001', 'sz399001', 'sz399006', 'sh000688',
      'sh000300', 'sh000016', 'sh000905', 'sh000852',
    ];
    const watchSyms = [];
    const uniqSyms = [];
    const seen = new Set();
    for (const idxSym of coreCnIndices) {
      seen.add(idxSym);
      uniqSyms.push(idxSym);
    }
    for (const s of symbols || []) {
      try {
        const n = await resolveSymbol(s);
        if (n) {
          if (!watchSyms.includes(n)) watchSyms.push(n);
          if (!seen.has(n)) {
            seen.add(n);
            uniqSyms.push(n);
          }
        }
      } catch { /* skip */ }
    }
    if (effScope === 'core_indices' || effScope === 'all_cn') {
      const cap = effScope === 'all_cn' ? 5400 : 300;
      const uni = await fetchActiveCnUniverseSymbols(cap);
      for (const s of uni) {
        if (s && !seen.has(s)) {
          seen.add(s);
          uniqSyms.push(s);
        }
      }
    }

    const dailyDays =
      Number(days) > 0
        ? Number(days)
        : effSpan === 'all'
          ? 12000
          : effSpan === '3y'
            ? 820
            : effSpan === '1y'
              ? 280
              : effScope === 'watchlist'
                ? 1200
                : 640;
    const minBarFloor =
      effSpan === 'all' ? 10000 : effSpan === '3y' ? 680 : effSpan === '1y' ? 220 : 220;
    const isCoreBenchmarkIdx = (s) => /^(sh000|sz399|bj899)\d{3}$/i.test(String(s || ''));
    const dailyTargetForSym = (s) =>
      isCoreBenchmarkIdx(s) ? Math.max(12000, dailyDays) : dailyDays;
    const dailyFloorForSym = (s) =>
      isCoreBenchmarkIdx(s) ? Math.max(8500, minBarFloor) : minBarFloor;
    const conc = effScope === 'all_cn' ? 6 : effScope === 'core_indices' ? 5 : 4;

    // Build concrete step units across all checked Tongdaxin data categories
    const tasks = [];
    if (Array.isArray(periods) && periods.length) {
      for (const sym of uniqSyms) {
        tasks.push({ kind: 'daily', label: 'K线序列', sym, periods });
      }
    } else {
      if (effDatasets.includes('daily')) {
        // `1W / 1M / 1Q / 1Y` aggregate deterministically in <0.2ms from `1D` rows in SQLite!
        for (const sym of uniqSyms) {
          tasks.push({ kind: 'daily', label: '日/周/月线', sym, periods: ['1D'] });
        }
      }
      if (effDatasets.includes('min5_60')) {
        const mSyms = (
          effScope === 'all_cn' ? uniqSyms.slice(0, Math.max(watchSyms.length, 300)) : uniqSyms
        ).filter((s) => !/^bj899\d{3}$/i.test(s));
        const mPers = effScope === 'watchlist' ? ['60m', '15m', '5m'] : ['60m', '15m'];
        for (const sym of mSyms) {
          tasks.push({ kind: 'min5_60', label: '5/15/60分钟线', sym, periods: mPers });
        }
      }
      if (effDatasets.includes('min1_intra')) {
        const iSyms = (
          effScope === 'all_cn' ? uniqSyms.slice(0, Math.max(watchSyms.length, 300)) : uniqSyms
        ).filter((s) => !/^bj899\d{3}$/i.test(s));
        for (const sym of iSyms) {
          tasks.push({ kind: 'min1_intra', label: '1分钟与5日分时', sym, periods: ['1m'] });
        }
      }
      if (effDatasets.includes('f9_finance')) {
        if (typeof extraHooks?.syncBulkF9 === 'function') {
          tasks.push({ kind: 'f9_bulk', label: '全市场财报快照', sym: '沪深京全市场财报' });
        }
        if (typeof extraHooks?.syncF9Symbol === 'function') {
          const fSyms = (effScope === 'all_cn' ? uniqSyms.slice(0, Math.max(watchSyms.length, 300)) : uniqSyms)
            .filter((s) => !/^(sh000|sz399|bj899|nf_|hf_)/i.test(s) && !/=X|=F|\^/.test(s));
          for (const sym of fSyms) {
            tasks.push({ kind: 'f9_finance', label: 'F9财务与除权股本', sym });
          }
        }
      }
      if (effDatasets.includes('market_review') && typeof extraHooks?.syncMarketReview === 'function') {
        tasks.push({ kind: 'market_review', label: '板块指数与龙虎榜复盘', sym: '全市场板块/复盘' });
      }
    }

    const expForSync = (s) => resolveSettledTradeDate(effStateDir, s);
    const dailyWms = effDatasets.includes('daily')
      ? listSymbolDailyWatermarks(effStateDir, uniqSyms)
      : new Map();
    const prevCats = getWarehouseCategoryStats(effStateDir, watchSyms, expForSync);

    let done = 0;
    let seriesUpdated = 0;
    let skippedFresh = 0;
    let lastEmitMs = 0;
    const total = Math.max(1, tasks.length);
    const completedKinds = new Set();

    const emitProg = (sym, phaseLabel = '', forceEmit = false) => {
      if (typeof onProgress !== 'function') return;
      const now = Date.now();
      if (!forceEmit && now - lastEmitMs < 110) return;
      lastEmitMs = now;
      try {
        onProgress({
          scope: effScope,
          datasets: effDatasets,
          span: effSpan,
          phase_label: phaseLabel,
          done,
          total,
          pct: total > 0 ? Math.min(100, Math.round((done / total) * 100)) : 100,
          symbol: sym || '',
          series_updated: seriesUpdated,
          skipped_fresh: skippedFresh,
          cancelled: cancelWarehouseSyncRequested,
        });
      } catch { /* ignore */ }
    };

    let idx = 0;
    await Promise.all(
      Array.from({ length: Math.min(conc, Math.max(1, tasks.length)) }, async () => {
        while (idx < tasks.length && !cancelWarehouseSyncRequested) {
          const t = tasks[idx++];
          const sym = t.sym;
          if (t.kind === 'daily' && !force) {
            const wm = dailyWms.get(sym);
            const expYmd = expForSync(sym);
            const symFloor = dailyFloorForSym(sym);
            const enoughHead =
              effSpan === 'all' || isCoreBenchmarkIdx(sym)
                ? Boolean(
                    wm?.exhausted_head ||
                      (wm?.count || 0) >= symFloor ||
                      (wm?.min_day && wm.min_day > '1995-01-01' && (wm?.count || 0) >= 60)
                  )
                : (wm?.count || 0) >= symFloor || Boolean(wm?.exhausted_head);
            if (wm && enoughHead && wm.last_day && wm.last_day >= expYmd && t.periods.length === 1) {
              skippedFresh += 1;
              done += 1;
              completedKinds.add('daily');
              emitProg(sym, t.label, done === total);
              continue;
            }
          }
          if (t.kind === 'daily' || t.kind === 'min5_60' || t.kind === 'min1_intra') {
            let anyUpd = false;
            for (const pcode of t.periods || []) {
              if (cancelWarehouseSyncRequested) break;
              try {
                const symFloor = dailyFloorForSym(sym);
                const symDays = dailyTargetForSym(sym);
                const wantCnt =
                  pcode === '1D' ? symFloor : pcode === '1W' ? 12 : pcode === '1M' ? 6 : 16;
                const limCheck = Math.max(500, wantCnt + 24);
                const beforeBars = !force
                  ? getCachedBars(effStateDir, sym, pcode, 'qfq', 0, limCheck) ||
                    getCachedBars(effStateDir, sym, pcode, 'none', 0, limCheck)
                  : null;
                const expYmd = expForSync(sym);
                const lastBefore = beforeBars?.bars?.length
                  ? String(
                      beforeBars.bars[beforeBars.bars.length - 1]?.full_time ||
                        beforeBars.bars[beforeBars.bars.length - 1]?.day ||
                        ''
                    ).slice(0, 10)
                  : '';
                const enoughBars =
                  Boolean(beforeBars?.exhausted) || (beforeBars?.bars?.length || 0) >= wantCnt;
                if (!force && lastBefore >= expYmd && enoughBars) {
                  continue;
                }
                const kl = await fetchKline(sym, {
                  period: pcode,
                  days: pcode === '1D' ? symDays : pcode === '1m' ? 120 : 360,
                  adj: pcode === '1m' ? 'none' : 'qfq',
                  include_f5: false,
                  state_dir: effStateDir,
                  force_network: Boolean(force),
                  background: true,
                });
                if (kl?.bars?.length && !kl.from_local_db) {
                  seriesUpdated += 1;
                  anyUpd = true;
                }
              } catch { /* best-effort per symbol */ }
            }
            if (!anyUpd) skippedFresh += 1;
            completedKinds.add(t.kind);
          } else if (t.kind === 'f9_bulk') {
            try {
              const upd = await extraHooks.syncBulkF9({ force: Boolean(force) });
              if (upd?.skipped) skippedFresh += 1;
              else if (upd?.updated) seriesUpdated += 1;
              completedKinds.add('f9_finance');
            } catch { /* best-effort */ }
          } else if (t.kind === 'f9_finance') {
            try {
              const upd = await extraHooks.syncF9Symbol(sym, { force: Boolean(force) });
              if (upd?.skipped) skippedFresh += 1;
              else if (upd?.updated) seriesUpdated += 1;
              completedKinds.add('f9_finance');
            } catch { /* best-effort */ }
          } else if (t.kind === 'market_review') {
            try {
              if (!force && prevCats?.market_review?.up_to_date) {
                skippedFresh += 1;
              } else {
                const upd = await extraHooks.syncMarketReview({ force: Boolean(force) });
                if (upd?.skipped) skippedFresh += 1;
                else seriesUpdated += Number(upd?.updated) || 1;
              }
              completedKinds.add('market_review');
            } catch { /* best-effort */ }
          }
          done += 1;
          emitProg(sym, t.label, done === total || cancelWarehouseSyncRequested);
        }
      })
    );

    if (!cancelWarehouseSyncRequested && effDatasets.includes('daily')) {
      try {
        backfillMissingTechnicals(effStateDir, 3000);
      } catch { /* non-fatal */ }
    }
    const cancelled = cancelWarehouseSyncRequested;
    const tradeDate = expForSync('sh000001');
    const stamp = nowStamp();
    const elapsedSec = ((Date.now() - t0) / 1000).toFixed(1);
    emitProg(tasks[Math.min(done, Math.max(0, total - 1))]?.sym || '', '校验水位线', true);

    for (const k of completedKinds) {
      if (!cancelled || seriesUpdated > 0) {
        setMeta(effStateDir, `sync_date:${k}`, tradeDate);
        setMeta(effStateDir, `sync_at:${k}`, stamp);
      }
    }
    if (!cancelled) {
      const summary = `${stamp} · 校验 ${done} 项 · 更新 ${seriesUpdated} 项 · 跳过已最新 ${skippedFresh} 项 (${elapsedSec}s)`;
      if (effDatasets.includes('daily') || prevCats?.daily?.up_to_date) {
        setMeta(effStateDir, 'last_sync_trade_date', tradeDate);
      }
      setMeta(effStateDir, 'last_sync_at', stamp);
      setMeta(effStateDir, 'last_sync_scope', effScope);
      setMeta(effStateDir, 'last_sync_summary', summary);
    }
    return {
      scope: effScope,
      datasets: effDatasets,
      span: effSpan,
      cancelled,
      synced_symbols: done,
      total_symbols: total,
      series_updated: seriesUpdated,
      skipped_fresh: skippedFresh,
      trade_date: tradeDate,
      synced_at: stamp,
      elapsed_ms: Date.now() - t0,
      sync_status: getMarketDataSyncStatus(effStateDir, watchSyms, []),
      db_stats: getDbStats(effStateDir),
    };
  })().finally(() => {
    activeWarehouseSyncPromise = null;
    cancelWarehouseSyncRequested = false;
  });
  return activeWarehouseSyncPromise;
}


function writeThroughLiveDailyBars(stateDir, quotesMap = {}) {
  const effStateDir = stateDir || getDefaultStateDir();
  const syms = Object.keys(quotesMap || {});
  if (!syms.length) return 0;
  let wms;
  try {
    wms = listSymbolDailyWatermarks(effStateDir, syms);
  } catch {
    return 0;
  }
  let wrote = 0;
  for (const sym of syms) {
    const q = quotesMap[sym];
    const px = toNum(q?.last);
    const op = toNum(q?.open);
    const qTd = String(q?.trade_date || '').slice(0, 10);
    if (!q || px === null || px <= 0 || op === null || op <= 0 || !/^\d{4}-\d{2}-\d{2}$/.test(qTd)) {
      continue;
    }
    const wm = wms.get(sym);
    if (!wm || wm.count < 60 || !wm.last_day) continue;
    if (wm.last_day > qTd || countWeekdaysBetween(wm.last_day, qTd) > 1) continue;
    try {
      upsertOhlcvBars(
        effStateDir,
        sym,
        '1D',
        'qfq',
        [
          {
            day: qTd,
            full_time: qTd,
            open: op,
            high: Math.max(op, toNum(q.high, px), px),
            low: Math.min(op, toNum(q.low, px) || px, px),
            close: px,
            volume: toNum(q.volume, 0),
            amount: toNum(q.amount, 0),
          },
        ],
        { mode: 'candle', prev_close: toNum(q.prev_close) }
      );
      wrote += 1;
    } catch { /* best-effort background write-through */ }
  }
  return wrote;
}

function recentlyHadForegroundKline(withinMs = 1500) {
  return Date.now() - lastFgKlineAt < withinMs;
}

let lastFgKlineAt = 0;

async function fetchHistoricalIntraday(rawSymbol, targetDateYmd, stateDir = getDefaultStateDir()) {
  const sym = await resolveSymbol(rawSymbol);
  const effStateDir = stateDir || getDefaultStateDir();
  const ymd = String(targetDateYmd || '').trim().slice(0, 10);
  if (!/^\d{4}-\d{2}-\d{2}$/.test(ymd)) {
    throw new Error(`无效交易日期: ${targetDateYmd}`);
  }
  const ymdCompact = ymd.replace(/-/g, '');
  const expToday = resolveSettledTradeDate(effStateDir, sym);
  const isHistoricalSettled = !expToday || ymd < expToday || !isMarketSessionOpenNow(sym);

  // Resolve exact prior-day close & day OHLC summary from local `1D` warehouse or Eastmoney `klt=101`
  let prevClose = null;
  let dayBar = null;
  let recentDailyDates = [];
  if (effStateDir) {
    try {
      const hitD = queryOhlcvBars(effStateDir, sym, '1D', 'qfq', { limit: 2500 });
      const dBars = hitD?.bars || [];
      recentDailyDates = dBars
        .slice(-120)
        .map((b) => String(b.day || b.full_time || '').slice(0, 10))
        .filter((d) => /^\d{4}-\d{2}-\d{2}$/.test(d))
        .reverse();
      const idx = dBars.findIndex((b) => String(b.day || b.full_time || '').slice(0, 10) === ymd);
      if (idx >= 0) {
        dayBar = dBars[idx];
        if (idx > 0) prevClose = toNum(dBars[idx - 1]?.close);
      }
    } catch { /* fallback to network daily lookup below */ }
  }

  // 1. Direct `< 0.5 ms` SQLite `ohlcv_bars` projection (`1m` / `1d` / `5d` / `5m`)
  if (effStateDir) {
    const directHit = queryOhlcvBars(effStateDir, sym, '1d', 'qfq', { tradeDate: ymd });
    if (directHit?.bars?.length >= 16) {
      const bars = directHit.bars;
      ensureIntradayAvg(bars);
      const effPrev = prevClose ?? directHit.prev_close ?? toNum(dayBar?.open) ?? toNum(bars[0]?.open);
      const lastBar = bars[bars.length - 1];
      const effClose = toNum(dayBar?.close) ?? toNum(lastBar?.close);
      const effOpen = toNum(dayBar?.open) ?? toNum(bars[0]?.open);
      const effHigh = toNum(dayBar?.high) ?? Math.max(...bars.map((b) => toNum(b.high, b.close)));
      const effLow = toNum(dayBar?.low) ?? Math.min(...bars.map((b) => toNum(b.low, b.close)));
      const effAmt = toNum(dayBar?.amount) ?? bars.reduce((s, b) => s + toNum(b.amount, 0), 0);
      const effVol = toNum(dayBar?.volume) ?? bars.reduce((s, b) => s + toNum(b.volume, 0), 0);
      const chg = effClose !== null && effPrev ? roundN(effClose - effPrev, 4) : null;
      const chgPct = effClose !== null && effPrev ? roundN(((effClose - effPrev) / effPrev) * 100, 2) : null;
      const name = getCanonicalName(sym) || querySecurityOverview(effStateDir, [sym])[0]?.name || sym;
      const availIntra = listAvailableIntradayDates(effStateDir, sym, 120);
      return {
        symbol: sym,
        name,
        date: ymd,
        period: '1d',
        mode: 'intraday',
        precision: '1m',
        prev_close: effPrev,
        from_local_db: true,
        available_dates: [...new Set([...availIntra, ...recentDailyDates])].slice(0, 120),
        bars,
        quote: {
          symbol: sym,
          name,
          market: marketTagOf(sym),
          decimals: isCnFundSym(sym) ? 3 : null,
          trade_date: ymd,
          last: effClose,
          prev_close: effPrev,
          open: effOpen,
          high: effHigh,
          low: effLow,
          change: chg,
          change_pct: chgPct,
          volume: effVol,
          amount: effAmt,
        },
      };
    }
  }

  const secid = await resolveEmSecid(sym);
  if ((prevClose === null || !dayBar) && secid) {
    try {
      const du = `https://push2his.eastmoney.com/api/qt/stock/kline/get?secid=${encodeURIComponent(secid)}&fields1=f1,f2,f3,f4,f5,f6&fields2=f51,f52,f53,f54,f55,f56,f57,f58,f59,f60,f61&klt=101&fqt=1&end=${ymdCompact}&lmt=5`;
      const dd = (await fetchEmJsonWithMirror(du, { timeoutMs: 2600 }))?.data;
      if (dd?.name && !getCanonicalName(sym)) rememberCanonicalName(sym, String(dd.name));
      const rows = (dd?.klines || []).map((line) => {
        const p = String(line).split(',');
        return {
          day: String(p[0] || '').slice(0, 10),
          open: toNum(p[1]),
          close: toNum(p[2]),
          high: toNum(p[3]),
          low: toNum(p[4]),
          volume: toNum(p[5], 0),
          amount: toNum(p[6], 0),
          change_pct: toNum(p[8]),
          change: toNum(p[9]),
        };
      });
      const idx = rows.findIndex((r) => r.day === ymd);
      if (idx >= 0) {
        dayBar = dayBar || rows[idx];
        if (prevClose === null) {
          prevClose =
            (idx > 0 ? rows[idx - 1].close : null) ??
            (rows[idx].change !== null && rows[idx].close !== null
              ? roundN(rows[idx].close - rows[idx].change, 4)
              : rows[idx].open);
        }
      }
    } catch { /* optional */ }
  }

  let bars = [];
  let precision = '1m';
  const usTzP = isUsSessionSym(sym);

  // 1. Check local sub-daily warehouse (`1d`, `1m`, `5d`, `5m`) first
  if (effStateDir) {
    for (const [per, prec] of [['1d', '1m'], ['1m', '1m'], ['5d', '5m'], ['5m', '5m']]) {
      try {
        const hit = queryOhlcvBars(effStateDir, sym, per, 'qfq', { limit: 2000 });
        const matched = (hit?.bars || []).filter((b) =>
          String(b.full_time || '').startsWith(ymd)
        );
        if (matched.length >= (prec === '1m' ? 30 : 12)) {
          bars = matched.map((b) => ({
            ...b,
            day: String(b.full_time || b.day || '').slice(11, 16),
          }));
          precision = prec;
          if (prevClose === null && per === '1d' && hit.prev_close) prevClose = toNum(hit.prev_close);
          break;
        }
      } catch { /* continue */ }
    }
  }

  // 2. Recent 5-day 1-minute `trends2/get?ndays=5` (persist ALL 5 days into canonical `1m`!)
  if (!bars.length && secid && countWeekdaysBetween(ymd, expToday || ymd) <= 7) {
    try {
      const tu = `https://push2his.eastmoney.com/api/qt/stock/trends2/get?secid=${encodeURIComponent(secid)}&fields1=f1,f2,f3,f4,f5,f6,f7,f8,f9,f10,f11,f12,f13&fields2=f51,f52,f53,f54,f55,f56,f57,f58&ndays=5&iscr=0`;
      const td = (await fetchEmJsonWithMirror(tu, { timeoutMs: 3200 }))?.data;
      if (td?.name && !getCanonicalName(sym)) rememberCanonicalName(sym, String(td.name));
      if (Array.isArray(td?.trends) && td.trends.length) {
        const allFiveDays = td.trends
          .map((line) => {
            const p = String(line).split(',');
            const ft = usTzP ? convertShanghaiTsToNewYork(p[0]) : String(p[0] || '');
            const close = toNum(p[2]);
            const rawAvg = toNum(p[7]);
            return {
              day: ft.slice(5, 16),
              full_time: ft,
              open: toNum(p[1], close),
              close,
              high: toNum(p[3], close),
              low: toNum(p[4], close),
              volume: toNum(p[5], 0),
              amount: toNum(p[6], 0),
              avg:
                rawAvg !== null && close !== null && rawAvg > close * 0.5 && rawAvg < close * 1.5
                  ? rawAvg
                  : null,
            };
          })
          .filter((b) => b.close !== null && /^\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}/.test(b.full_time));
        if (effStateDir && allFiveDays.length) {
          upsertOhlcvBars(effStateDir, sym, '1m', 'none', allFiveDays, { mode: 'candle' });
        }
        const matched = allFiveDays
          .filter((b) => b.full_time.startsWith(ymd))
          .map((b) => ({ ...b, day: b.full_time.slice(11, 16) }));
        if (matched.length) {
          bars = matched;
          precision = '1m';
        }
      }
    } catch { /* fallback to klt=1 / klt=5 below */ }
  }

  // 3. Historical `kline/get` (`klt=1` -> fallback `klt=5` with `end=YYYYMMDD` for multi-month history)
  if (!bars.length && secid) {
    for (const [klt, prec, lmt] of [[1, '1m', 420], [5, '5m', 180], [15, '15m', 96]]) {
      try {
        const ku = `https://push2his.eastmoney.com/api/qt/stock/kline/get?secid=${encodeURIComponent(secid)}&fields1=f1,f2,f3,f4,f5,f6&fields2=f51,f52,f53,f54,f55,f56,f57,f58,f59,f60,f61&klt=${klt}&fqt=1&end=${ymdCompact}&lmt=${lmt}`;
        const kd = (await fetchEmJsonWithMirror(ku, { timeoutMs: 3200 }))?.data;
        if (kd?.name && !getCanonicalName(sym)) rememberCanonicalName(sym, String(kd.name));
        if (Array.isArray(kd?.klines) && kd.klines.length) {
          const allParsed = kd.klines.map((line) => {
            const p = String(line).split(',');
            const ft = usTzP ? convertShanghaiTsToNewYork(p[0]) : String(p[0] || '');
            const close = toNum(p[2]);
            return {
              day: ft.slice(11, 16),
              full_time: ft,
              open: toNum(p[1], close),
              close,
              high: toNum(p[3], close),
              low: toNum(p[4], close),
              volume: toNum(p[5], 0),
              amount: toNum(p[6], 0),
              avg: null,
            };
          });
          const firstIdx = allParsed.findIndex((b) => b.full_time.startsWith(ymd));
          const matched = allParsed.filter((b) => b.close !== null && b.full_time.startsWith(ymd));
          if (matched.length) {
            if (prevClose === null && firstIdx > 0) {
              prevClose = allParsed[firstIdx - 1].close;
            }
            bars = matched;
            precision = prec;
            break;
          }
        }
      } catch { /* try next granularity */ }
    }
  }

  if (bars.length) {
    ensureIntradayAvg(bars);
    if (prevClose === null) prevClose = toNum(dayBar?.open) ?? bars[0]?.open ?? bars[0]?.close ?? null;
  }

  const lastBar = bars.length ? bars[bars.length - 1] : null;
  const effClose = toNum(dayBar?.close) ?? toNum(lastBar?.close);
  const effOpen = toNum(dayBar?.open) ?? toNum(bars[0]?.open);
  const effHigh =
    toNum(dayBar?.high) ??
    (bars.length ? Math.max(...bars.map((b) => toNum(b.high, b.close))) : null);
  const effLow =
    toNum(dayBar?.low) ??
    (bars.length ? Math.min(...bars.map((b) => toNum(b.low, b.close))) : null);
  const effAmt =
    toNum(dayBar?.amount) ??
    (bars.length ? bars.reduce((s, b) => s + toNum(b.amount, 0), 0) : null);
  const effVol =
    toNum(dayBar?.volume) ??
    (bars.length ? bars.reduce((s, b) => s + toNum(b.volume, 0), 0) : null);
  const chg = effClose !== null && prevClose ? roundN(effClose - prevClose, 4) : null;
  const chgPct =
    effClose !== null && prevClose ? roundN(((effClose - prevClose) / prevClose) * 100, 2) : null;
  const name = getCanonicalName(sym) || sym;

  const payload = {
    symbol: sym,
    name,
    date: ymd,
    period: '1d',
    mode: 'intraday',
    precision,
    prev_close: prevClose,
    bars,
    quote: {
      symbol: sym,
      name,
      market: marketTagOf(sym),
      decimals: isCnFundSym(sym) ? 3 : null,
      trade_date: ymd,
      last: effClose,
      prev_close: prevClose,
      open: effOpen,
      high: effHigh,
      low: effLow,
      change: chg,
      change_pct: chgPct,
      volume: effVol,
      amount: effAmt,
    },
  };

  if (effStateDir && isHistoricalSettled && bars.length > 0) {
    const storePer = precision === '1m' ? '1m' : precision === '5m' ? '5m' : '15m';
    upsertOhlcvBars(
      effStateDir,
      sym,
      storePer,
      'none',
      bars.map((b) => ({
        ...b,
        full_time: b.full_time?.startsWith(ymd) ? b.full_time : `${ymd} ${String(b.day || '').slice(-5)}`,
        day: `${ymd.slice(5)} ${String(b.day || '').slice(-5)}`,
      })),
      { mode: 'candle', prev_close: prevClose }
    );
  }
  const availIntra = effStateDir ? listAvailableIntradayDates(effStateDir, sym, 120) : [];
  payload.available_dates = [...new Set([ymd, ...availIntra, ...recentDailyDates])].slice(0, 120);
  return payload;
}

export {
  fetchTencentIntradayFallback, fetchTencentMinuteBars, fetchTencentCandleFallback,
  fetchKline, fetchHistoricalIntraday, prefetchKlinePeriods, isMarketSessionOpenNow,
  getExchangeSessionClock, isSeriesAtExchangeWatermark,
  writeThroughLiveDailyBars, recentlyHadForegroundKline,
  latestExpectedTradeDate, getMarketDataSyncStatus,
  syncMarketDataWarehouse, cancelMarketDataWarehouseSync, fetchActiveCnUniverseSymbols,
};
