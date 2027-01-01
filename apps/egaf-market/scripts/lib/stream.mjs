// Real-time Eastmoney SSE push engine, live intraday/K-line synthesis & high-frequency simulator.
import {
  EM_HEADERS, getDefaultStateDir, memCache, industryBoardCodeMap, cacheGet, cacheSet, toNum, roundN, sleepMs,
} from './http.mjs';
import { enrichTechnicalIndicators, ensureIntradayAvg } from './indicators.mjs';
import {
  upsertOhlcvBars, canonicalBarTs, isRegularSubdailyTs,
  queryOhlcvBars, getCachedDataset, latestCnTradeDateYmd,
} from './storage.mjs';
import { liveStream, emitEvent, registerSyncLiveStreamBaseline, getBreadthFetcher } from './live-state.mjs';
import {
  isCnFundSym, isUsSessionSym, isIndexOrBoardSym, convertShanghaiTsToNewYork, convertShanghaiHmsToNewYork,
  rememberCanonicalName, getCanonicalName,
  resolveSymbol, marketTagOf, resolveEmSecid, normalizePeriodCode,
} from './symbols.mjs';
import {
  cnLotMultiplier, normalizeProviderVolume, canonicalVwapFromVolAmt,
} from './units.mjs';
import { fetchSinaBatch, fetchQuotesMap, fetchF5Snapshot, fetchFastQuoteAndBook } from './quotes.mjs';
import {
  fetchKline, isMarketSessionOpenNow, isSeriesAtExchangeWatermark,
  writeThroughLiveDailyBars, recentlyHadForegroundKline,
} from './kline.mjs';
import { evaluateAlertsAgainstQuotes } from './portfolio.mjs';

const MARKET_TZ_FORMATTERS = new Map();

function posNum(v) {
  const n = toNum(v);
  return n !== null && n > 0 ? n : null;
}

function posOr(v, fallback) {
  const n = posNum(v);
  return n !== null ? n : fallback;
}

function formatMarketDateTime(unixSec, sym = '') {
  const ts = toNum(unixSec);
  if (!ts || ts <= 0) return null;
  const tz = sym.startsWith('yh_') && !sym.includes('USDCNH') ? 'America/New_York' : 'Asia/Shanghai';
  let fmt = MARKET_TZ_FORMATTERS.get(tz);
  if (!fmt) {
    fmt = new Intl.DateTimeFormat('en-CA', {
      timeZone: tz,
      year: 'numeric',
      month: '2-digit',
      day: '2-digit',
      hour: '2-digit',
      minute: '2-digit',
      second: '2-digit',
      hour12: false,
    });
    MARKET_TZ_FORMATTERS.set(tz, fmt);
  }
  const parts = fmt.formatToParts(new Date(ts * 1000));
  const get = (t) => parts.find((p) => p.type === t)?.value || '00';
  const hh = get('hour') === '24' ? '00' : get('hour');
  return {
    dateYmd: `${get('year')}-${get('month')}-${get('day')}`,
    timeHms: `${hh}:${get('minute')}:${get('second')}`,
  };
}

function extractBarDateYmd(bar) {
  if (!bar) return '';
  const ft = String(bar.full_time || '');
  if (/^\d{4}-\d{2}-\d{2}/.test(ft)) return ft.slice(0, 10);
  const dy = String(bar.day || '');
  if (/^\d{4}-\d{2}-\d{2}/.test(dy)) return dy.slice(0, 10);
  return '';
}

function computeHfqFactor(bars, quote, adj, sym = '') {
  if (adj !== 'hfq' || !Array.isArray(bars) || !bars.length || !quote) return null;
  const lastBar = bars[bars.length - 1];
  const hfqClose = toNum(lastBar?.close);
  if (!hfqClose || hfqClose <= 0) return null;
  const barDate = extractBarDateYmd(lastBar);
  const rawLast = toNum(quote.last);
  const rawPrev = toNum(quote.prev_close);
  const todayYmd = formatMarketDateTime(Math.floor(Date.now() / 1000), sym)?.dateYmd || '';
  const refRaw = barDate && todayYmd && barDate < todayYmd ? rawPrev ?? rawLast : rawLast ?? rawPrev;
  if (!refRaw || refRaw <= 0) return null;
  const ratio = hfqClose / refRaw;
  return ratio > 0.05 && ratio < 500 ? ratio : null;
}

function clearLiveTimersAndSockets() {
  if (liveStream.abortCtrl) {
    try { liveStream.abortCtrl.abort(); } catch { /* ignore */ }
    liveStream.abortCtrl = null;
  }
  if (liveStream.fastPollTimer) {
    clearInterval(liveStream.fastPollTimer);
    liveStream.fastPollTimer = null;
  }
  if (liveStream.hybridPollTimer) {
    clearInterval(liveStream.hybridPollTimer);
    liveStream.hybridPollTimer = null;
  }
  if (liveStream.simTimer) {
    clearInterval(liveStream.simTimer);
    liveStream.simTimer = null;
  }
  if (liveStream.flushTimer) {
    clearTimeout(liveStream.flushTimer);
    liveStream.flushTimer = null;
  }
  if (liveStream.dbPersistTimer) {
    clearTimeout(liveStream.dbPersistTimer);
    liveStream.dbPersistTimer = null;
  }
}

function persistLiveStreamSettlement({ immediate = false, full = false } = {}) {
  if (
    !liveStream.stateDir ||
    !liveStream.symbol ||
    !liveStream.period ||
    liveStream.simulating ||
    !Array.isArray(liveStream.bars) ||
    !liveStream.bars.length
  ) {
    return;
  }
  const snapStateDir = liveStream.stateDir;
  const snapSym = liveStream.symbol;
  const snapPer = liveStream.period;
  const snapAdj = liveStream.adj || 'qfq';
  const snapMode = liveStream.mode;
  const snapPrev = liveStream.prevClose;
  const doWrite = () => {
    try {
      if (
        liveStream.simulating ||
        liveStream.symbol !== snapSym ||
        liveStream.period !== snapPer ||
        !Array.isArray(liveStream.bars) ||
        !liveStream.bars.length
      ) {
        return;
      }
      const slice = full ? liveStream.bars : liveStream.bars.slice(-3);
      upsertOhlcvBars(snapStateDir, snapSym, snapPer, snapAdj, slice, {
        mode: snapMode,
        prev_close: snapPrev,
      });
    } catch { /* non-fatal WAL write */ }
  };
  if (immediate) {
    if (liveStream.dbPersistTimer) {
      clearTimeout(liveStream.dbPersistTimer);
      liveStream.dbPersistTimer = null;
    }
    doWrite();
    return;
  }
  if (!liveStream.dbPersistTimer) {
    liveStream.dbPersistTimer = setTimeout(() => {
      liveStream.dbPersistTimer = null;
      doWrite();
    }, 3200);
  }
}

function stopQuotesPulse() {
  if (liveStream.watchPulseTimer) {
    clearInterval(liveStream.watchPulseTimer);
    liveStream.watchPulseTimer = null;
  }
}

function updateQuotesPulseTargets(watchSymbols = null, benchmarkSymbols = null) {
  if (Array.isArray(watchSymbols) && watchSymbols.length) {
    liveStream.watchSymbols = [...new Set(watchSymbols.filter(Boolean))];
  }
  if (Array.isArray(benchmarkSymbols) && benchmarkSymbols.length) {
    liveStream.benchmarkSymbols = [...new Set(benchmarkSymbols.filter(Boolean))];
  }
  if (!liveStream.paused && !liveStream.simulating) {
    ensureQuotesPulse();
  }
}

function ensureQuotesPulse() {
  if (liveStream.watchPulseTimer || liveStream.simulating || liveStream.paused) return;
  let inFlight = false;
  let cycle = 0;
  let warmCursor = 0;
  let warmInFlight = false;
  let healInFlight = false;
  let lastBreadth = null;
  liveStream.watchPulseTimer = setInterval(async () => {
    if (inFlight || liveStream.paused || liveStream.simulating) return;
    const effDir = liveStream.stateDir || getDefaultStateDir();
    // Auto-heal active chart across 09:15->09:30 open, 11:30..13:00 lunch settlement,
    // 13:00 reopen, 15:00 close, or laptop sleep/wake whenever `liveStream.bars`
    // lags behind the current exchange session clock watermark!
    const activeBarsBehind =
      liveStream.active &&
      !liveStream.sseBase &&
      liveStream.symbol &&
      !isSeriesAtExchangeWatermark(
        liveStream.bars,
        liveStream.symbol,
        liveStream.period || '1D',
        {
          mode: liveStream.mode,
          updatedAtMs: liveStream.lastEventAt || 0,
          includeAuction: Boolean(liveStream.includeAuction),
          liveQuote: liveStream.quote,
        }
      );
    if (
      activeBarsBehind &&
      !healInFlight &&
      Date.now() - Number(liveStream.lastAutoHealAt || 0) > 4500
    ) {
      healInFlight = true;
      liveStream.lastAutoHealAt = Date.now();
      const hSym = liveStream.symbol;
      const hPer = liveStream.period || '1D';
      const hAdj = liveStream.adj || 'qfq';
      const hAuc = Boolean(liveStream.includeAuction);
      const hGen = liveStream.gen;
      fetchKline(hSym, {
        period: hPer,
        adj: hAdj,
        days: 360,
        include_f5: false,
        include_auction: hAuc,
        state_dir: effDir,
        force_network: true,
        background: true,
      })
        .then((healed) => {
          if (
            hGen === liveStream.gen &&
            liveStream.active &&
            liveStream.symbol === hSym &&
            liveStream.period === hPer &&
            Array.isArray(healed?.bars) &&
            healed.bars.length
          ) {
            liveStream.bars = healed.bars.map((b) => ({ ...b }));
            liveStream.barsDate = extractBarDateYmd(liveStream.bars[liveStream.bars.length - 1]);
            if (healed.prev_close != null) liveStream.prevClose = healed.prev_close;
            if (healed.quote) liveStream.quote = { ...liveStream.quote, ...healed.quote };
            liveStream.pendingReplaceBars = healed.bars.map((b) => ({ ...b }));
            liveStream.pendingTailBar = null;
            liveStream.pendingAppendBar = false;
            liveStream.lastEventAt = Date.now();
            scheduleLiveStreamFlush();
          }
          if (
            hGen === liveStream.gen &&
            isMarketSessionOpenNow(hSym) &&
            Date.now() - Number(liveStream.stockSseLastFrameAt || 0) > 15000
          ) {
            return subscribeLiveStream(effDir, {
              symbol: hSym,
              period: hPer,
              adj: hAdj,
              include_auction: hAuc,
              seed_kline: healed || undefined,
            });
          }
          return null;
        })
        .catch(() => { /* retry next cycle */ })
        .finally(() => {
          healInFlight = false;
        });
    }
    const wlSyms = liveStream.watchSymbols || [];
    const bmSyms = liveStream.benchmarkSymbols || [];
    const allSyms = [...new Set([...bmSyms, ...wlSyms])];
    if (!allSyms.length) return;
    inFlight = true;
    cycle += 1;
    try {
      const bf = getBreadthFetcher();
      const settledClosed = Boolean(
        lastBreadth?.is_closed &&
        (!isMarketSessionOpenNow('sh000001') || cycle % 120 !== 0)
      );
      const wantBreadth = Boolean(bf) && !settledClosed && (cycle === 1 || cycle % 2 === 0);
      const [qm, br] = await Promise.all([
        fetchQuotesMap(allSyms),
        wantBreadth ? bf().catch(() => null) : Promise.resolve(null),
      ]);
      if (br && (br.up + br.down > 0 || br.turnover_yi > 0)) {
        lastBreadth = br;
      }
      if (cycle === 2 || cycle % 10 === 0) {
        writeThroughLiveDailyBars(effDir, qm);
      }
      // Gentle rolling background `1d` intraday pre-warmer: keeps watchlist & benchmark
      // stocks continuously up-to-date in `market.sqlite` during active sessions and
      // settles them once at 11:30 lunch / 15:00 close, going 100% idle afterwards!
      if (!warmInFlight && cycle % 2 === 0 && !recentlyHadForegroundKline(1800) && allSyms.length) {
        warmInFlight = true;
        const batch = [];
        for (let k = 0; k < Math.min(2, allSyms.length); k++) {
          const cand = allSyms[warmCursor % allSyms.length];
          warmCursor = (warmCursor + 1) % allSyms.length;
          if (cand && cand !== liveStream.symbol && !batch.includes(cand)) {
            batch.push(cand);
          }
        }
        Promise.all(
          batch.map(async (ws) => {
            await fetchKline(ws, {
              period: '1d',
              adj: 'qfq',
              include_f5: false,
              state_dir: effDir,
              background: true,
            }).catch(() => null);
            const has1D = queryOhlcvBars(effDir, ws, '1D', 'qfq', { limit: 30 })?.bars?.length >= 15;
            if (!has1D) {
              await fetchKline(ws, {
                period: '1D',
                days: 360,
                adj: 'qfq',
                include_f5: false,
                state_dir: effDir,
                background: true,
              }).catch(() => null);
            }
            const f5Ds = getCachedDataset(effDir, `f5:${ws}`, { maxAgeMs: 90000 });
            if (!f5Ds?.payload?._full_f5) {
              await fetchF5Snapshot(ws, qm[ws] || null, effDir).catch(() => null);
            }
          })
        ).finally(() => {
          warmInFlight = false;
        });
      }
      const benchmarks = bmSyms.map((s) => qm[s]).filter(Boolean);
      const watchlist = wlSyms.map(
        (s) => qm[s] || { symbol: s, name: s, market: marketTagOf(s), last: null, change_pct: null }
      );
      const qDigest = allSyms
        .map((s) => {
          const q = qm[s];
          return q ? `${s}:${q.last}:${q.change_pct}:${q.trade_date || ''}:${q.time || ''}` : s;
        })
        .join('|');
      const bkDigest = Array.isArray(lastBreadth?.buckets)
        ? lastBreadth.buckets.map((b) => b.count).join(',')
        : '';
      const bDigest = lastBreadth
        ? `${lastBreadth.up}/${lastBreadth.down}/${lastBreadth.flat}/${lastBreadth.turnover_yi}/${lastBreadth.turnover_delta_text || ''}/${bkDigest}`
        : '';
      const digest = `${qDigest}##${bDigest}`;
      if (digest !== liveStream.lastPulseDigest) {
        liveStream.lastPulseDigest = digest;
        emitEvent('quotes_tick', {
          benchmarks,
          watchlist,
          breadth: lastBreadth,
          updated_at: new Date().toTimeString().slice(0, 8),
        });
      }
    } catch { /* ignore transient blip */ }
    finally {
      inFlight = false;
    }
  }, 1500);
}

function stopLiveStream() {
  persistLiveStreamSettlement({ immediate: true });
  liveStream.gen += 1;
  clearLiveTimersAndSockets();
  stopQuotesPulse();
  liveStream.active = false;
  liveStream.paused = true;
  liveStream.simulating = false;
  liveStream.modeLabel = 'paused';
  return { active: false, symbol: liveStream.symbol };
}

function syncLiveStreamBaseline(klineObj) {
  if (!klineObj || !liveStream.active || liveStream.simulating) return;
  if (
    klineObj.symbol === liveStream.symbol &&
    klineObj.period === liveStream.period &&
    (klineObj.adj || 'qfq') === (liveStream.adj || 'qfq') &&
    Array.isArray(klineObj.bars) &&
    klineObj.bars.length
  ) {
    const oldBd = liveStream.bars.length
      ? extractBarDateYmd(liveStream.bars[liveStream.bars.length - 1])
      : '';
    const newBd = extractBarDateYmd(klineObj.bars[klineObj.bars.length - 1]);
    const oldTailTs = liveStream.bars.length
      ? String(liveStream.bars[liveStream.bars.length - 1]?.full_time || '')
      : '';
    const newTailTs = String(klineObj.bars[klineObj.bars.length - 1]?.full_time || '');
    if (
      !liveStream.bars.length ||
      (newBd && oldBd && newBd > oldBd) ||
      (newTailTs && oldTailTs && newTailTs >= oldTailTs) ||
      klineObj.bars.length >= liveStream.bars.length
    ) {
      liveStream.bars = klineObj.bars.map((b) => ({ ...b }));
      if (newBd) liveStream.barsDate = newBd;
      liveStream.lastEventAt = Date.now();
    }
    liveStream.mode = ['1d', '5d'].includes(liveStream.period) ? 'intraday' : 'candle';
    if (klineObj.prev_close != null) liveStream.prevClose = klineObj.prev_close;
    if (!liveStream.quote && klineObj.quote) liveStream.quote = { ...klineObj.quote };
    if (!liveStream.f5 && klineObj.f5) {
      liveStream.f5 = { ...klineObj.f5 };
      if (!liveStream.ticks.length && Array.isArray(klineObj.f5.ticks)) {
        liveStream.ticks = klineObj.f5.ticks.slice(0, 24);
      }
    }
    if (liveStream.adj === 'hfq' && !liveStream.hfqFactor) {
      liveStream.hfqFactor = computeHfqFactor(
        liveStream.bars,
        liveStream.quote || klineObj.quote,
        'hfq',
        liveStream.symbol
      );
    }
  }
}

function computeMinuteBucket(period, mode, dateYmd, timeHms, sym = '', allowExtended = false, allowAuction = false) {
  const cleanTime = String(timeHms || '').trim();
  const m = cleanTime.match(/^(\d{1,2}):(\d{2})(?::(\d{2}))?/);
  if (!m) return null;
  const hh = Number(m[1]);
  const mm = Number(m[2]);
  const ss = Number(m[3] || 0);
  const tot = hh * 60 + mm;
  const pad = (n) => String(n).padStart(2, '0');
  const ymd = /^\d{4}-\d{2}-\d{2}$/.test(String(dateYmd || '')) ? String(dateYmd) : '';
  const mmdd = ymd ? ymd.slice(5, 10) : '';
  const s = String(sym || '');
  const isCn = /^(sh|sz|bj)\d{6}$/i.test(s);
  const isHk = /^hk/i.test(s);
  const isUsEq = isUsSessionSym(s);

  if (!allowExtended && (mode === 'intraday' || ['1m', '5m', '15m', '30m', '60m'].includes(period))) {
    if (isCn) {
      const minCnTot = allowAuction && mode === 'intraday' && period === '1d' ? 555 : 570;
      if (tot < minCnTot || (tot > 690 && tot < 780) || tot > 900) return null;
    } else if (isHk) {
      if (tot < 570 || (tot > 720 && tot < 780) || tot > 960) return null;
    } else if (isUsEq) {
      if (tot < 570 || tot > 960) return null;
    }
  }

  if (mode === 'intraday') {
    let effTot = tot;
    // Canonical 241-point CN intraday grid: morning 09:30..11:30 (121 pts) + afternoon 13:01..15:00 (120 pts)
    if (!allowExtended && isCn && effTot === 780) effTot = 781;
    const hhmm = `${pad(Math.floor(effTot / 60))}:${pad(effTot % 60)}`;
    const day = period === '5d' && mmdd ? `${mmdd} ${hhmm}` : hhmm;
    return { day, full_time: ymd ? `${ymd} ${hhmm}` : day };
  }
  const stepMap = { '1m': 1, '5m': 5, '15m': 15, '30m': 30, '60m': 60 };
  const step = stepMap[period];
  if (step) {
    let bucket;
    if (!allowExtended && isCn) {
      const sessStart = tot <= 690 ? 570 : 780;
      const sessEnd = tot <= 690 ? 690 : 900;
      if (period === '1m' && tot === 570 && ss === 0) {
        bucket = 570;
      } else {
        const relSec = Math.max(1, (tot - sessStart) * 60 + ss);
        const maxSlots = Math.max(1, Math.floor((sessEnd - sessStart) / step));
        const idx = Math.min(maxSlots, Math.max(1, Math.ceil(relSec / (step * 60))));
        bucket = sessStart + idx * step;
      }
    } else if (!allowExtended && (isUsEq || isHk)) {
      const sessStart = isHk && tot > 720 ? 780 : 570;
      const sessEnd = isHk && tot <= 720 ? 720 : 960;
      if (period === '1m') {
        bucket = tot;
      } else {
        const relSec = Math.max(1, (tot - sessStart) * 60 + ss);
        const idx = Math.max(1, Math.ceil(relSec / (step * 60)));
        bucket = Math.min(sessEnd, sessStart + idx * step);
      }
    } else {
      bucket = Math.ceil(tot / step) * step;
      const atSessionClose = hh === 15 && mm === 0;
      if (tot % step === 0 && ss > 0 && !atSessionClose) bucket = tot + step;
    }
    const bh = Math.min(23, Math.floor(bucket / 60));
    const bm = bucket % 60;
    const hhmm = `${pad(bh)}:${pad(bm)}`;
    const day = mmdd ? `${mmdd} ${hhmm}` : hhmm;
    return { day, full_time: ymd ? `${ymd} ${hhmm}` : day };
  }
  if (period === '1D' && ymd) return { day: ymd, full_time: ymd };
  return null;
}

function synthesizeLiveBarFromTick(price, deltaHands, deltaAmt, avgPrice, totalHands, totalAmt, tradeDate, tradeTime) {
  if (!Number.isFinite(price) || price <= 0 || !Array.isArray(liveStream.bars) || !liveStream.bars.length) {
    return null;
  }
  const period = liveStream.period;
  const mode = liveStream.mode;

  // For backward-adjusted (`hfq') K-lines, scale raw spot price by exact adjustment ratio
  // so live ticks move the tail candle accurately instead of crashing the Y-axis with raw prices.
  let adjScale = 1.0;
  if (mode === 'candle' && liveStream.adj === 'hfq') {
    if (!liveStream.hfqFactor) {
      liveStream.hfqFactor = computeHfqFactor(liveStream.bars, liveStream.quote, 'hfq', liveStream.symbol);
    }
    if (!liveStream.hfqFactor) return null;
    adjScale = liveStream.hfqFactor;
  }
  const px = adjScale === 1.0 ? price : roundN(price * adjScale, 4);
  const scalePx = (v) => (v != null && Number.isFinite(v) ? (adjScale === 1.0 ? v : roundN(v * adjScale, 4)) : px);

  let bars = liveStream.bars;
  const lastIdx = bars.length - 1;
  const lastBar = bars[lastIdx];
  if (!lastBar) return null;

  const dVol = Math.max(0, toNum(deltaHands, 0));
  const dAmt = Math.max(0, toNum(deltaAmt, 0));
  const effTradeDate =
    /^\d{4}-\d{2}-\d{2}$/.test(String(tradeDate || ''))
      ? String(tradeDate)
      : liveStream.barsDate || extractBarDateYmd(lastBar);
  let appended = false;
  let replaced = false;

  if (mode === 'intraday') {
    const bucketObj = tradeTime
      ? computeMinuteBucket(
          period,
          'intraday',
          effTradeDate,
          tradeTime,
          liveStream.symbol,
          liveStream.simulating,
          Boolean(liveStream.includeAuction)
        )
      : null;
    if (!bucketObj && !liveStream.simulating) return null;
    const bucket = bucketObj?.day || '';
    const bucketFull = bucketObj?.full_time || bucket;
    const lastDay = String(lastBar.day || '');
    const lastDate = liveStream.barsDate || extractBarDateYmd(lastBar);

    const idxLikeP = isIndexOrBoardSym(liveStream.symbol);
    const effAvgPrice = !idxLikeP && Number.isFinite(avgPrice) && avgPrice > 0 ? avgPrice : null;

    // New trading day detected on `1d' intraday (e.g. 09:25 held yesterday's 241 bars ending 15:00,
    // and now today's 09:30 first tick arrives): reset intraday curve cleanly to today!
    if (
      period === '1d' &&
      effTradeDate &&
      lastDate &&
      effTradeDate > lastDate &&
      bucket
    ) {
      const nb = {
        day: bucket,
        full_time: bucketFull,
        open: px,
        close: px,
        high: px,
        low: px,
        volume: dVol,
        amount: dAmt,
        avg: effAvgPrice !== null ? roundN(effAvgPrice, 4) : (idxLikeP ? null : px),
      };
      liveStream.bars = [nb];
      liveStream.barsDate = effTradeDate;
      bars = liveStream.bars;
      replaced = true;
    } else {
      const lastFull = String(lastBar.full_time || lastDay);
      const cmpNew = effTradeDate && lastFull.length >= 16 ? bucketFull : bucket;
      const cmpOld = effTradeDate && lastFull.length >= 16 ? lastFull.slice(0, 16) : lastDay;
      const canAdvance =
        cmpNew &&
        cmpOld &&
        cmpNew.length === cmpOld.length &&
        cmpNew > cmpOld &&
        !(period === '1d' && lastDay >= '15:00' && bucket > '15:00' && /^(sh|sz|bj)\d{6}$/.test(liveStream.symbol));
      if (canAdvance) {
        const prevAvg = !idxLikeP ? toNum(lastBar.avg) : null;
        const nb = {
          day: bucket,
          full_time: bucketFull,
          open: px,
          close: px,
          high: px,
          low: px,
          volume: dVol,
          amount: dAmt,
          avg:
            effAvgPrice !== null
              ? roundN(effAvgPrice, 4)
              : (prevAvg !== null && prevAvg > 0 ? prevAvg : null),
        };
        bars.push(nb);
        if (period === '1d' && bars.length > 395) bars.shift();
        if (effTradeDate) liveStream.barsDate = effTradeDate;
        appended = true;
      } else {
        const prevAvg = toNum(lastBar.avg);
        lastBar.close = px;
        lastBar.high = Math.max(toNum(lastBar.high, px), px);
        lastBar.low = Math.min(toNum(lastBar.low, px), px);
        if (dVol > 0) lastBar.volume = roundN(toNum(lastBar.volume, 0) + dVol, 2);
        if (dAmt > 0) lastBar.amount = roundN(toNum(lastBar.amount, 0) + dAmt, 2);
        if (effAvgPrice !== null) {
          lastBar.avg = roundN(effAvgPrice, 4);
        } else if (idxLikeP) {
          if (!lastBar._lead) lastBar.avg = null;
        } else if (prevAvg !== null && prevAvg > 0) {
          lastBar.avg = prevAvg;
        }
      }
    }
    ensureIntradayAvg(bars);
    const tail = { ...bars[bars.length - 1] };
    syncLiveBarsToCache();
    persistLiveStreamSettlement({ immediate: appended || replaced, full: replaced });
    return { tailBar: tail, appended, replacedBars: replaced ? bars.map((b) => ({ ...b })) : null };
  }

  // Candlestick periods (`1m`..`60m`, `1D`, `1W`, `1M`, `1Q`, `1Y`)
  const stepMap = { '1m': 1, '5m': 5, '15m': 15, '30m': 30, '60m': 60 };
  if (stepMap[period]) {
    const mktNowYmd = formatMarketDateTime(Math.floor(Date.now() / 1000), liveStream.symbol)?.dateYmd || '';
    const effDate = effTradeDate || mktNowYmd;
    const bucketObj = tradeTime
      ? computeMinuteBucket(period, 'candle', effDate, tradeTime, liveStream.symbol, liveStream.simulating)
      : null;
    if (!bucketObj && !liveStream.simulating) return null;
    const bucket = bucketObj?.day || '';
    const bucketFull = bucketObj?.full_time || bucket;
    const lastDay = String(lastBar.day || '');
    const lastFull = String(lastBar.full_time || '');
    const hasFullCmp = /^\d{4}-\d{2}-\d{2} \d{2}:\d{2}/.test(bucketFull) && /^\d{4}-\d{2}-\d{2} \d{2}:\d{2}/.test(lastFull);
    const shouldAppend = hasFullCmp
      ? bucketFull.slice(0, 16) > lastFull.slice(0, 16)
      : bucket && lastDay && bucket.length === lastDay.length && bucket > lastDay;
    if (shouldAppend && bucket) {
      bars.push({
        day: bucket,
        full_time: bucketFull,
        open: px,
        high: px,
        low: px,
        close: px,
        volume: dVol,
        amount: dAmt,
      });
      if (bars.length > 1950) bars.shift();
      if (effDate) liveStream.barsDate = effDate;
      appended = true;
    } else {
      lastBar.close = px;
      lastBar.high = Math.max(toNum(lastBar.high, px), px);
      lastBar.low = Math.min(toNum(lastBar.low, px), px);
      if (dVol > 0) lastBar.volume = roundN(toNum(lastBar.volume, 0) + dVol, 2);
      if (dAmt > 0) lastBar.amount = roundN(toNum(lastBar.amount, 0) + dAmt, 2);
    }
  } else if (period === '1D') {
    const lastDay = String(lastBar.day || '').slice(0, 10);
    const q = liveStream.quote || {};
    const qOpen = scalePx(posOr(q.open, price));
    const qHigh = scalePx(posOr(q.high, price));
    const qLow = scalePx(posOr(q.low, price));
    if (effTradeDate && /^\d{4}-\d{2}-\d{2}$/.test(effTradeDate) && lastDay && effTradeDate > lastDay) {
      bars.push({
        day: effTradeDate,
        full_time: effTradeDate,
        open: qOpen,
        high: Math.max(px, qOpen, qHigh),
        low: Math.min(px, qOpen, qLow),
        close: px,
        volume: toNum(totalHands, dVol),
        amount: toNum(totalAmt, dAmt),
        turnover: liveStream.f5?.turnover_pct ?? null,
        amplitude: liveStream.f5?.amplitude_pct ?? null,
        change_pct: q.change_pct ?? null,
        change: q.change ?? null,
      });
      liveStream.barsDate = effTradeDate;
      appended = true;
    } else {
      lastBar.close = px;
      lastBar.open = posOr(lastBar.open, qOpen);
      lastBar.high = Math.max(posOr(lastBar.high, px), qHigh, px);
      lastBar.low = Math.min(posOr(lastBar.low, px), qLow, px);
      if (Number.isFinite(totalHands) && totalHands >= toNum(lastBar.volume, 0)) {
        lastBar.volume = totalHands;
      } else if (dVol > 0) {
        lastBar.volume = roundN(toNum(lastBar.volume, 0) + dVol, 2);
      }
      if (Number.isFinite(totalAmt) && totalAmt >= toNum(lastBar.amount, 0)) {
        lastBar.amount = totalAmt;
      } else if (dAmt > 0) {
        lastBar.amount = roundN(toNum(lastBar.amount, 0) + dAmt, 2);
      }
      if (liveStream.f5?.turnover_pct != null) lastBar.turnover = liveStream.f5.turnover_pct;
      if (liveStream.f5?.amplitude_pct != null) lastBar.amplitude = liveStream.f5.amplitude_pct;
    }
  } else {
    lastBar.close = px;
    lastBar.high = Math.max(toNum(lastBar.high, px), px);
    lastBar.low = Math.min(toNum(lastBar.low, px), px);
    if (dVol > 0) lastBar.volume = roundN(toNum(lastBar.volume, 0) + dVol, 2);
    if (dAmt > 0) lastBar.amount = roundN(toNum(lastBar.amount, 0) + dAmt, 2);
  }

  enrichTechnicalIndicators(bars);
  const tail = { ...bars[bars.length - 1] };
  syncLiveBarsToCache();
  persistLiveStreamSettlement({ immediate: appended, full: false });
  return { tailBar: tail, appended, replacedBars: null };
}

function syncLiveBarsToCache() {
  const prefix = `k2:${liveStream.symbol}:${liveStream.period}:${liveStream.adj || 'qfq'}`;
  for (const [ckey, hit] of memCache.entries()) {
    if ((ckey === prefix || ckey.startsWith(`${prefix}:`)) && hit?.val) {
      hit.val.bars = liveStream.bars;
      if (liveStream.quote) hit.val.quote = liveStream.quote;
      if (liveStream.f5) hit.val.f5 = liveStream.f5;
      hit.ts = Date.now();
    }
  }
  if (liveStream.quote) cacheSet(`q:${liveStream.symbol}`, liveStream.quote);
  if (liveStream.f5) {
    const prevMem = memCache.get(`f5:${liveStream.symbol}`)?.val;
    if (prevMem && prevMem.symbol === liveStream.symbol) {
      const mergedF5 = { ...prevMem };
      for (const [k, val] of Object.entries(liveStream.f5)) {
        if (val !== null && val !== undefined && val !== '') {
          mergedF5[k] = val;
        }
      }
      if (prevMem._full_f5 || liveStream.f5._full_f5) mergedF5._full_f5 = true;
      liveStream.f5 = mergedF5;
      cacheSet(`f5:${liveStream.symbol}`, mergedF5);
    } else if (liveStream.f5._full_f5 === true) {
      cacheSet(`f5:${liveStream.symbol}`, liveStream.f5);
    }
  }
}

function scheduleLiveStreamFlush() {
  if (liveStream.flushTimer) return;
  liveStream.flushTimer = setTimeout(() => {
    liveStream.flushTimer = null;
    if (!liveStream.active || !liveStream.symbol) return;
    const payload = {
      symbol: liveStream.symbol,
      period: liveStream.period,
      mode: liveStream.mode,
      prev_close: liveStream.prevClose,
      stream_mode: liveStream.modeLabel,
      simulating: liveStream.simulating,
      quote: liveStream.quote,
      f5: liveStream.f5,
      flash_seq: liveStream.flashSeq,
      flash_dir: liveStream.flashDir,
      tick_dir: liveStream.latestTickDir,
      tail_bar: liveStream.pendingTailBar,
      append_bar: liveStream.pendingAppendBar,
      replace_bars: liveStream.pendingReplaceBars,
      reconnect_count: liveStream.reconnectCount,
      newly_triggered_alerts: liveStream.pendingAlerts,
      updated_at: liveStream.lastTradeTime || new Date().toTimeString().slice(0, 8),
    };
    liveStream.pendingTailBar = null;
    liveStream.pendingAppendBar = false;
    liveStream.pendingReplaceBars = null;
    liveStream.pendingAlerts = [];
    emitEvent('stream_tick', payload);
  }, 12);
}

function ingestEastmoneyStockFrame(frame, gen) {
  if (gen !== liveStream.gen || !liveStream.active || !frame?.data) return;
  if (frame.full === 1) {
    liveStream.rawStock = { ...frame.data };
  } else {
    Object.assign(liveStream.rawStock, frame.data);
  }
  const d = liveStream.rawStock;
  const sym = liveStream.symbol;
  const prevQ = liveStream.quote || {};
  const prevF5 = liveStream.f5 || {};
  const v = (k) => {
    const x = d[k];
    return x === '-' || x === undefined || x === null || x === '' ? null : toNum(x);
  };

  // Extract authoritative exchange trade date & time from `f86' (Unix seconds)
  const f86Ts = v('f86');
  if (f86Ts && f86Ts > 1500000000) {
    const dt = formatMarketDateTime(f86Ts, sym);
    if (dt) {
      liveStream.lastTradeDate = dt.dateYmd;
      if (!liveStream.lastTradeTime || frame.full === 0) {
        liveStream.lastTradeTime = dt.timeHms;
      }
    }
  }

  const vp = (k) => {
    const n = v(k);
    return n !== null && n > 0 ? n : null;
  };
  const prevClose = vp('f60') ?? posNum(prevQ.prev_close) ?? posNum(liveStream.prevClose);
  const rawLast = vp('f43');
  const rawOpen = vp('f46');
  const rawHigh = vp('f44');
  const rawLow = vp('f45');
  const last = rawLast ?? posNum(prevQ.last) ?? prevClose;
  const decimals = v('f59') ?? prevQ.decimals ?? null;
  const validChg = Number.isFinite(last) && Number.isFinite(prevClose) && prevClose > 0;
  const change = v('f169') ?? (validChg ? roundN(last - prevClose, 4) : 0);
  const changePct = v('f170') ?? (validChg ? roundN(((last - prevClose) / prevClose) * 100, 2) : 0);
  const rawHands = v('f47');
  const amount = v('f48') ?? prevQ.amount ?? null;
  const canonHands =
    rawHands != null ? normalizeProviderVolume(sym, rawHands, 'eastmoney') : null;
  const volCanon = canonHands ?? prevQ.volume ?? 0;

  // Pre-market / un-opened session guard: before 09:25/09:30 open, Eastmoney sends
  // today's `f86' heartbeat while `f46/f44/f45/f47' are '-' or 0. Never treat 0 as
  // a valid OHLC price or append a synthetic zero-volume candle before the session opens.
  const inCallAuction = Boolean(
    liveStream.includeAuction &&
      liveStream.mode === 'intraday' &&
      liveStream.period === '1d' &&
      rawLast !== null &&
      liveStream.lastTradeTime >= '09:15:00' &&
      liveStream.lastTradeTime < '09:30:00'
  );
  const hasSessionActivity =
    liveStream.simulating ||
    inCallAuction ||
    rawOpen !== null ||
    rawHigh !== null ||
    rawLow !== null ||
    (canonHands !== null && canonHands > 0) ||
    (amount !== null && amount > 0);

  const open = rawOpen ?? (hasSessionActivity ? posNum(prevQ.open) ?? last : null);
  const prevHi = posNum(prevQ.high);
  const prevLo = posNum(prevQ.low);
  const high = rawHigh ?? (hasSessionActivity ? (last != null && prevHi != null ? Math.max(last, prevHi) : last) : null);
  const low = rawLow ?? (hasSessionActivity ? (last != null && prevLo != null ? Math.min(last, prevLo) : last) : null);

  if (Number.isFinite(last) && Number.isFinite(prevQ.last) && Math.abs(last - prevQ.last) > 1e-6) {
    liveStream.flashSeq += 1;
    liveStream.flashDir = last > prevQ.last ? 'up' : 'down';
  }

  const asks = [];
  const bids = [];
  let askSum = 0;
  let bidSum = 0;
  for (const [lv, pk, vk] of [
    [5, 'f31', 'f32'],
    [4, 'f33', 'f34'],
    [3, 'f35', 'f36'],
    [2, 'f37', 'f38'],
    [1, 'f39', 'f40'],
  ]) {
    const ap = v(pk);
    const av = v(vk) ?? 0;
    if (ap && ap > 0) {
      asks.push({ level: lv, price: ap, vol: av });
      askSum += av;
    }
  }
  for (const [lv, pk, vk] of [
    [1, 'f19', 'f20'],
    [2, 'f17', 'f18'],
    [3, 'f15', 'f16'],
    [4, 'f13', 'f14'],
    [5, 'f11', 'f12'],
  ]) {
    const bp = v(pk);
    const bv = v(vk) ?? 0;
    if (bp && bp > 0) {
      bids.push({ level: lv, price: bp, vol: bv });
      bidSum += bv;
    }
  }

  const finalAsks = asks.length ? asks : prevF5.asks || [];
  const finalBids = bids.length ? bids : prevF5.bids || [];
  const weicha = bidSum + askSum > 0 ? roundN(bidSum - askSum, 0) : v('f192') ?? prevF5.weicha ?? null;
  const weibi =
    bidSum + askSum > 0
      ? roundN(((bidSum - askSum) / (bidSum + askSum)) * 100, 2)
      : v('f191') ?? prevF5.weibi ?? null;
  const avgPrice = v('f71') ?? prevF5.avg_price ?? null;

  if (d.f58 && d.f58 !== '-') rememberCanonicalName(sym, String(d.f58));
  const nextQuote = {
    ...prevQ,
    symbol: sym,
    name: getCanonicalName(sym) || (d.f58 && d.f58 !== '-' ? String(d.f58) : null) || prevQ.name || sym,
    market: prevQ.market || marketTagOf(sym),
    decimals: isCnFundSym(sym) ? 3 : decimals,
    last,
    prev_close: prevClose,
    open,
    high,
    low,
    change,
    change_pct: changePct,
    volume: volCanon,
    amount,
    bid: finalBids[0]?.price ?? prevQ.bid ?? null,
    ask: finalAsks[finalAsks.length - 1]?.price ?? prevQ.ask ?? null,
    time: liveStream.lastTradeTime || prevQ.time || new Date().toTimeString().slice(0, 8),
  };

  const nextF5 = {
    ...prevF5,
    symbol: sym,
    asks: finalAsks,
    bids: finalBids,
    weibi,
    weicha,
    avg_price: avgPrice,
    vol_ratio: vp('f50') ?? prevF5.vol_ratio ?? null,
    limit_up: vp('f51') ?? (prevF5.limit_up > 0 ? prevF5.limit_up : null),
    limit_down: vp('f52') ?? (prevF5.limit_down > 0 ? prevF5.limit_down : null),
    outer_vol: v('f49') ?? prevF5.outer_vol ?? null,
    inner_vol: v('f161') ?? prevF5.inner_vol ?? null,
    total_cap: v('f116') ?? prevF5.total_cap ?? null,
    float_cap: v('f117') ?? prevF5.float_cap ?? null,
    pe_dyn: v('f162') ?? prevF5.pe_dyn ?? null,
    pe_ttm: v('f164') ?? v('f162') ?? prevF5.pe_ttm ?? null,
    pb: v('f167') ?? prevF5.pb ?? null,
    turnover_pct: v('f168') ?? prevF5.turnover_pct ?? null,
    amplitude_pct: v('f171') ?? prevF5.amplitude_pct ?? null,
    roe: v('f173') ?? prevF5.roe ?? null,
    industry: d.f127 && d.f127 !== '-' ? String(d.f127) : prevF5.industry || '',
    industry_code: prevF5.industry_code || '',
    region: d.f128 && d.f128 !== '-' ? String(d.f128) : prevF5.region || '',
    ticks: liveStream.ticks,
  };
  // Update all 4-tier capital flow fields atomically so `流入 - 流出 === 净流入'
  // always holds and Eastmoney SSE net fields never mix with Sina's different-threshold in/out!
  if (v('f135') !== null && v('f136') !== null) {
    nextF5.main_in = v('f135');
    nextF5.main_out = v('f136');
    nextF5.main_inflow = v('f137') ?? roundN(v('f135') - v('f136'), 0);
    nextF5.main_net_pct = v('f193') ?? prevF5.main_net_pct ?? null;
    if (v('f138') !== null && v('f139') !== null) {
      nextF5.super_in = v('f138');
      nextF5.super_out = v('f139');
      nextF5.super_inflow = v('f140') ?? roundN(v('f138') - v('f139'), 0);
    }
    if (v('f141') !== null && v('f142') !== null) {
      nextF5.large_in = v('f141');
      nextF5.large_out = v('f142');
      nextF5.large_inflow = v('f143') ?? roundN(v('f141') - v('f142'), 0);
    }
    if (v('f144') !== null && v('f145') !== null) {
      nextF5.med_in = v('f144');
      nextF5.med_out = v('f145');
      nextF5.med_inflow = v('f146') ?? roundN(v('f144') - v('f145'), 0);
    }
    if (v('f147') !== null && v('f148') !== null) {
      nextF5.small_in = v('f147');
      nextF5.small_out = v('f148');
      nextF5.small_inflow = v('f149') ?? roundN(v('f147') - v('f148'), 0);
    }
  } else if (prevF5.main_in == null && prevF5.super_in == null) {
    nextF5.main_inflow = v('f137') ?? prevF5.main_inflow ?? null;
    nextF5.super_inflow = v('f140') ?? prevF5.super_inflow ?? null;
    nextF5.large_inflow = v('f143') ?? prevF5.large_inflow ?? null;
    nextF5.med_inflow = v('f146') ?? prevF5.med_inflow ?? null;
    nextF5.small_inflow = v('f149') ?? prevF5.small_inflow ?? null;
  }
  if (nextF5.industry && !nextF5.industry_code) {
    nextF5.industry_code = industryBoardCodeMap.get(nextF5.industry) || '';
  }

  let deltaHands = 0;
  let deltaAmt = 0;
  if (canonHands != null) {
    if (liveStream.lastTotalHands != null && canonHands >= liveStream.lastTotalHands) {
      deltaHands = roundN(canonHands - liveStream.lastTotalHands, 2);
    }
    liveStream.lastTotalHands = canonHands;
  }
  if (amount != null) {
    if (liveStream.lastTotalAmount != null && amount >= liveStream.lastTotalAmount) {
      deltaAmt = amount - liveStream.lastTotalAmount;
    }
    liveStream.lastTotalAmount = amount;
  }

  liveStream.quote = nextQuote;
  liveStream.f5 = nextF5;
  liveStream.hasSessionActivity = hasSessionActivity;
  liveStream.stockSseLastFrameAt = Date.now();
  liveStream.modeLabel = 'sse';
  if (prevClose != null && liveStream.period !== '5d') liveStream.prevClose = prevClose;
  liveStream.lastEventAt = Date.now();

  const crossedDay =
    liveStream.lastTradeDate && liveStream.barsDate && liveStream.lastTradeDate > liveStream.barsDate;
  if (
    hasSessionActivity &&
    Number.isFinite(last) &&
    last > 0 &&
    (frame.full === 0 || deltaHands > 0 || crossedDay || liveStream.simulating)
  ) {
    const synth = synthesizeLiveBarFromTick(
      last,
      deltaHands,
      deltaAmt,
      avgPrice,
      canonHands,
      amount,
      liveStream.lastTradeDate,
      liveStream.lastTradeTime
    );
    if (synth) {
      if (synth.replacedBars) {
        liveStream.pendingReplaceBars = synth.replacedBars;
        liveStream.pendingTailBar = null;
        liveStream.pendingAppendBar = false;
      } else {
        liveStream.pendingTailBar = synth.tailBar;
        if (synth.appended) liveStream.pendingAppendBar = true;
      }
    }
  } else {
    syncLiveBarsToCache();
  }

  const alertEval = evaluateAlertsAgainstQuotes(liveStream.stateDir, { [sym]: nextQuote });
  if (alertEval.newly_triggered.length) {
    liveStream.pendingAlerts.push(...alertEval.newly_triggered);
  }
  scheduleLiveStreamFlush();
}

function ingestEastmoneyDetailsFrame(frame, gen) {
  if (gen !== liveStream.gen || !liveStream.active) return;
  const rows = frame?.data?.details;
  if (!Array.isArray(rows) || !rows.length) return;
  const usTzP = !liveStream.sseBase && isUsSessionSym(liveStream.symbol);
  const parsed = [];
  for (const raw of rows) {
    const p = String(raw).split(',');
    const px = toNum(p[1]);
    if (px === null) continue;
    const bs = Number(p[4]);
    const dir = bs === 2 ? 'B' : bs === 1 ? 'S' : 'N';
    let tickTime = p[0] || '';
    if (usTzP && tickTime) {
      const ny = convertShanghaiHmsToNewYork(tickTime);
      if (ny) {
        tickTime = ny.hms;
        liveStream.lastTradeDate = ny.dateYmd;
      }
    }
    liveStream.tickSeq += 1;
    parsed.push({
      seq: liveStream.tickSeq,
      time: tickTime,
      price: px,
      vol: toNum(p[2], 0),
      dir,
    });
  }
  if (!parsed.length) return;
  const newest = parsed[parsed.length - 1];
  if (newest.time) liveStream.lastTradeTime = newest.time;
  liveStream.latestTickDir = newest.dir;

  if (frame.full === 1) {
    // Deduplicate against existing prints on watchdog reconnect without losing newer prints
    const incoming = parsed.slice(-24).reverse();
    if (!liveStream.ticks.length) {
      liveStream.ticks = incoming;
    } else {
      const seen = new Set(incoming.map((t) => `${t.time}|${t.price}|${t.vol}|${t.dir}`));
      const extra = liveStream.ticks.filter(
        (t) => !seen.has(`${t.time}|${t.price}|${t.vol}|${t.dir}`) && t.time >= (incoming[0]?.time || '')
      );
      liveStream.ticks = [...extra, ...incoming].slice(0, 24);
    }
  } else {
    liveStream.ticks = [...parsed.reverse(), ...liveStream.ticks].slice(0, 24);
    if (liveStream.quote && Number.isFinite(newest.price) && newest.price > 0) {
      const prevPx = liveStream.quote.last;
      if (Number.isFinite(prevPx) && Math.abs(newest.price - prevPx) > 1e-6) {
        liveStream.flashSeq += 1;
        liveStream.flashDir = newest.price > prevPx ? 'up' : 'down';
      }
      const prevClose = liveStream.quote.prev_close ?? liveStream.prevClose;
      liveStream.quote = {
        ...liveStream.quote,
        last: newest.price,
        open: posOr(liveStream.quote.open, newest.price),
        high: Math.max(posOr(liveStream.quote.high, newest.price), newest.price),
        low: Math.min(posOr(liveStream.quote.low, newest.price), newest.price),
        change: prevClose ? roundN(newest.price - prevClose, 4) : liveStream.quote.change,
        change_pct: prevClose
          ? roundN(((newest.price - prevClose) / prevClose) * 100, 2)
          : liveStream.quote.change_pct,
        time: newest.time || liveStream.quote.time,
      };
      const isAuctionIndicative =
        newest.dir === 'N' &&
        !liveStream.hasSessionActivity &&
        !liveStream.simulating;
      const synth = isAuctionIndicative
        ? null
        : synthesizeLiveBarFromTick(
            newest.price,
            0,
            0,
            liveStream.f5?.avg_price,
            liveStream.lastTotalHands,
            liveStream.lastTotalAmount,
            liveStream.lastTradeDate,
            newest.time
          );
      if (synth) {
        if (synth.replacedBars) {
          liveStream.pendingReplaceBars = synth.replacedBars;
          liveStream.pendingTailBar = null;
          liveStream.pendingAppendBar = false;
        } else {
          liveStream.pendingTailBar = synth.tailBar;
          if (synth.appended) liveStream.pendingAppendBar = true;
        }
      }
    }
  }
  if (liveStream.f5) {
    liveStream.f5 = { ...liveStream.f5, ticks: liveStream.ticks };
  }
  liveStream.detailsSseLastFrameAt = Date.now();
  liveStream.lastEventAt = Date.now();
  scheduleLiveStreamFlush();
}

function ingestEastmoneyTrendsFrame(frame, gen) {
  if (gen !== liveStream.gen || !liveStream.active || liveStream.mode !== 'intraday') return;
  const trends = frame?.data?.trends;
  if (!Array.isArray(trends) || !trends.length) return;
  const ndays = liveStream.period === '5d' ? 5 : 1;
  const usTzP = !liveStream.sseBase && isUsSessionSym(liveStream.symbol);
  const idxLeadP = isIndexOrBoardSym(liveStream.symbol);
  const parseLine = (line) => {
    const p = String(line).split(',');
    const close = toNum(p[2]);
    const rawOpen = toNum(p[1]);
    const rawHigh = toNum(p[3]);
    const rawLow = toNum(p[4]);
    const rawAvg = toNum(p[7]);
    const dt = usTzP ? convertShanghaiTsToNewYork(p[0]) : String(p[0] || '');
    if (dt.length >= 10) liveStream.lastTradeDate = dt.slice(0, 10);
    const hasLead =
      rawAvg !== null && close !== null && rawAvg > close * 0.5 && rawAvg < close * 1.5;
    const rec = {
      day: ndays === 1 ? dt.slice(11, 16) : dt.slice(5, 16),
      full_time: dt,
      open: rawOpen !== null && rawOpen > 0 ? rawOpen : close,
      close,
      high: rawHigh !== null && rawHigh > 0 ? rawHigh : close,
      low: rawLow !== null && rawLow > 0 ? rawLow : close,
      volume: toNum(p[5], 0),
      amount: toNum(p[6], 0),
      avg: hasLead ? rawAvg : null,
    };
    if (hasLead && idxLeadP) rec._lead = true;
    return rec;
  };
  if (frame.full === 1) {
    const fullBars = trends
      .map(parseLine)
      .filter(
        (b) =>
          b.close !== null &&
          isRegularSubdailyTs(
            liveStream.symbol,
            liveStream.period,
            b.full_time || canonicalBarTs(b, liveStream.period),
            b.volume,
            Boolean(liveStream.includeAuction)
          )
      );
    if (fullBars.length) {
      let mergedBars = fullBars;
      let keptEarlier = false;
      if (ndays > 1 && Array.isArray(liveStream.bars) && liveStream.bars.length > fullBars.length) {
        const firstNewDate = extractBarDateYmd(fullBars[0]);
        if (firstNewDate) {
          const earlier = liveStream.bars.filter((b) => {
            const bd = extractBarDateYmd(b);
            return bd && bd < firstNewDate;
          });
          if (earlier.length > 0) {
            mergedBars = [...earlier, ...fullBars];
            keptEarlier = true;
          }
        }
      }
      ensureIntradayAvg(mergedBars);
      const prevTailBar = liveStream.bars.length ? liveStream.bars[liveStream.bars.length - 1] : null;
      const prevTailTs = String(prevTailBar?.full_time || '');
      const nextTailBar = mergedBars[mergedBars.length - 1];
      const nextTailTs = String(nextTailBar?.full_time || '');
      // Never let a slightly lagging SSE snapshot roll back today's newer tip bar
      if (
        prevTailBar &&
        prevTailTs.slice(0, 10) === nextTailTs.slice(0, 10) &&
        prevTailTs > nextTailTs
      ) {
        mergedBars.push({ ...prevTailBar });
        ensureIntradayAvg(mergedBars);
      }
      const effNextTail = mergedBars[mergedBars.length - 1];
      const effNextTs = String(effNextTail?.full_time || '');
      const unchangedSnapshot =
        !liveStream.simulating &&
        liveStream.bars.length === mergedBars.length &&
        prevTailTs !== '' &&
        prevTailTs === effNextTs &&
        Math.abs(toNum(prevTailBar?.close, 0) - toNum(effNextTail?.close, 0)) < 1e-6;
      liveStream.bars = mergedBars;
      liveStream.barsDate = extractBarDateYmd(mergedBars[mergedBars.length - 1]) || liveStream.barsDate;
      if (frame.data.preClose && !keptEarlier) liveStream.prevClose = toNum(frame.data.preClose);
      if (!unchangedSnapshot) {
        liveStream.pendingReplaceBars = mergedBars.map((b) => ({ ...b }));
        liveStream.pendingTailBar = null;
        liveStream.pendingAppendBar = false;
        syncLiveBarsToCache();
        persistLiveStreamSettlement({ immediate: true, full: true });
        scheduleLiveStreamFlush();
      }
    }
  } else {
    let appended = false;
    let replaced = false;
    let touched = false;
    for (const line of trends) {
      const b = parseLine(line);
      if (
        b.close === null ||
        !isRegularSubdailyTs(
          liveStream.symbol,
          liveStream.period,
          b.full_time || canonicalBarTs(b, liveStream.period),
          b.volume,
          Boolean(liveStream.includeAuction)
        )
      ) {
        continue;
      }
      touched = true;
      const bDate = extractBarDateYmd(b);
      if (ndays === 1 && bDate && liveStream.barsDate && bDate > liveStream.barsDate) {
        liveStream.bars = [b];
        liveStream.barsDate = bDate;
        replaced = true;
        continue;
      }
      const lastIdx = liveStream.bars.length - 1;
      const lastFull = lastIdx >= 0 ? String(liveStream.bars[lastIdx].full_time || liveStream.bars[lastIdx].day) : '';
      const curFull = String(b.full_time || b.day);
      if (lastIdx >= 0 && liveStream.bars[lastIdx].day === b.day && (!bDate || bDate === liveStream.barsDate)) {
        liveStream.bars[lastIdx] = b;
      } else if (lastIdx < 0 || curFull > lastFull) {
        liveStream.bars.push(b);
        if (bDate) liveStream.barsDate = bDate;
        appended = true;
      }
    }
    if (touched && liveStream.bars.length) {
      ensureIntradayAvg(liveStream.bars);
      if (replaced) {
        liveStream.pendingReplaceBars = liveStream.bars.map((b) => ({ ...b }));
        liveStream.pendingTailBar = null;
        liveStream.pendingAppendBar = false;
      } else {
        liveStream.pendingTailBar = { ...liveStream.bars[liveStream.bars.length - 1] };
        if (appended) liveStream.pendingAppendBar = true;
      }
      syncLiveBarsToCache();
      persistLiveStreamSettlement({ immediate: appended || replaced, full: replaced });
      scheduleLiveStreamFlush();
    }
  }
}

async function consumeSseLoop(pathAndQuery, gen, signal, onFrame, customBase = '', watchdogMs = 45000) {
  const bases = customBase
    ? [customBase.replace(/\/+$/, '')]
    : ['https://82.push2.eastmoney.com', 'https://push2.eastmoney.com'];
  let attempt = 0;
  let connectedOnce = false;
  const effWatchdog = Math.max(150, Number(watchdogMs) || 45000);
  while (!signal.aborted && gen === liveStream.gen) {
    const base = bases[attempt % bases.length];
    const url = `${base}${pathAndQuery}`;
    const connCtrl = new AbortController();
    const onParentAbort = () => connCtrl.abort();
    signal.addEventListener('abort', onParentAbort, { once: true });
    let wdTimer = null;
    const armWatchdog = () => {
      if (wdTimer) clearTimeout(wdTimer);
      wdTimer = setTimeout(() => {
        try { connCtrl.abort(); } catch { /* ignore */ }
      }, effWatchdog);
    };
    try {
      armWatchdog();
      const res = await fetch(url, {
        headers: {
          ...EM_HEADERS,
          Accept: 'text/event-stream',
          'Cache-Control': 'no-cache',
        },
        signal: connCtrl.signal,
      });
      if (!res.ok || !res.body) {
        throw new Error(`SSE HTTP ${res.status}`);
      }
      if (connectedOnce) liveStream.reconnectCount += 1;
      connectedOnce = true;
      attempt = 0;
      const reader = res.body.getReader();
      const decoder = new TextDecoder('utf-8');
      let buf = '';
      while (!signal.aborted && !connCtrl.signal.aborted && gen === liveStream.gen) {
        armWatchdog();
        const { value, done } = await reader.read();
        if (done) break;
        buf += decoder.decode(value, { stream: true });
        let nl;
        while ((nl = buf.indexOf('\n')) >= 0) {
          const line = buf.slice(0, nl).trim();
          buf = buf.slice(nl + 1);
          if (line.startsWith('data:')) {
            const rawJson = line.slice(5).trim();
            if (rawJson) {
              try {
                onFrame(JSON.parse(rawJson), gen);
              } catch { /* ignore malformed frame */ }
            }
          }
        }
      }
    } catch {
      if (signal.aborted || gen !== liveStream.gen) break;
    } finally {
      if (wdTimer) clearTimeout(wdTimer);
      signal.removeEventListener('abort', onParentAbort);
    }
    attempt += 1;
    if (!signal.aborted && gen === liveStream.gen) {
      await sleepMs(Math.min(4000, Math.min(effWatchdog, 300) * attempt));
    }
  }
}

async function subscribeLiveStream(stateDir, params = {}) {
  if (params.paused) return stopLiveStream();
  const sym = await resolveSymbol(params.symbol || liveStream.symbol || 'sh601899');
  const period = normalizePeriodCode(params.period || liveStream.period || '1D');
  const adj = ['qfq', 'hfq', 'none'].includes(String(params.adj)) ? String(params.adj) : liveStream.adj || 'qfq';
  const sseBase = String(params.sse_base ?? process.env.EGAF_MARKET_SSE_BASE ?? '').trim();
  const watchdogMs = Number(params.sse_watchdog_ms) > 0 ? Number(params.sse_watchdog_ms) : 45000;

  if (
    liveStream.active &&
    !liveStream.simulating &&
    liveStream.symbol === sym &&
    liveStream.period === period &&
    liveStream.adj === adj &&
    liveStream.sseBase === sseBase &&
    liveStream.watchdogMs === watchdogMs
  ) {
    if (params.seed_kline) syncLiveStreamBaseline(params.seed_kline);
    return {
      active: true,
      symbol: sym,
      period,
      stream_mode: liveStream.modeLabel,
    };
  }

  // Preserve outgoing symbol's freshest live quote & settled bars before switching so its
  // left watchlist row and local SQLite warehouse never lose a single real-time tick!
  if (liveStream.symbol && liveStream.quote && liveStream.quote.last != null) {
    cacheSet(`q:${liveStream.symbol}`, liveStream.quote);
  }
  persistLiveStreamSettlement({ immediate: true });
  if (params.watch_symbols || params.benchmark_symbols) {
    updateQuotesPulseTargets(params.watch_symbols, params.benchmark_symbols);
  }

  clearLiveTimersAndSockets();
  const gen = ++liveStream.gen;
  liveStream.active = true;
  liveStream.simulating = false;
  liveStream.symbol = sym;
  liveStream.period = period;
  liveStream.adj = adj;
  liveStream.mode = period === '1d' || period === '5d' ? 'intraday' : 'candle';
  liveStream.stateDir = stateDir || getDefaultStateDir();
  liveStream.sseBase = sseBase;
  liveStream.watchdogMs = watchdogMs;
  liveStream.includeAuction = Boolean(
    params.include_auction && period === '1d' && /^(sh|sz|bj)\d{6}$/i.test(sym)
  );
  liveStream.rawStock = {};
  liveStream.barsDate = '';
  liveStream.hfqFactor = null;
  liveStream.lastTotalHands = null;
  liveStream.lastTotalAmount = null;
  liveStream.lastTradeTime = '';
  liveStream.lastTradeDate = '';
  liveStream.hasSessionActivity = false;
  liveStream.stockSseLastFrameAt = 0;
  liveStream.detailsSseLastFrameAt = 0;
  liveStream.reconnectCount = 0;
  liveStream.pendingTailBar = null;
  liveStream.pendingAppendBar = false;
  liveStream.pendingReplaceBars = null;
  liveStream.pendingAlerts = [];

  const hasExplicitSeed =
    Boolean(params.seed_kline) &&
    params.seed_kline.symbol === sym &&
    params.seed_kline.period === period;
  let seed = hasExplicitSeed
    ? params.seed_kline
    : cacheGet(`k2:${sym}:${period}:${adj}`, 60000);
  if (!seed) {
    const prefix = `k2:${sym}:${period}:${adj}:`;
    const nowMs = Date.now();
    for (const [ck, entry] of memCache.entries()) {
      if (ck.startsWith(prefix) && entry?.val && nowMs - entry.ts < 60000) {
        seed = entry.val;
        break;
      }
    }
  }
  const seedStoredF5 = (() => {
    const memF5 = cacheGet(`f5:${sym}`, 600000);
    if (memF5?._full_f5) return memF5;
    const dsF5 = getCachedDataset(liveStream.stateDir, `f5:${sym}`)?.payload;
    if (!dsF5) return null;
    const expTd = latestCnTradeDateYmd();
    const sameTd = !dsF5.trade_date || String(dsF5.trade_date).slice(0, 10) === expTd;
    if (sameTd) return dsF5;
    const clean = { ...dsF5 };
    for (const k of [
      'asks', 'bids', 'ticks', 'weibi', 'weicha', 'outer_vol', 'inner_vol',
      'cur_lots', 'vol_ratio', 'avg_price', 'after_vol', 'after_amt',
      'main_in', 'main_out', 'main_inflow', 'main_net_pct',
      'super_in', 'super_out', 'super_inflow', 'large_in', 'large_out', 'large_inflow',
      'med_in', 'med_out', 'med_inflow', 'small_in', 'small_out', 'small_inflow',
      'limit_up', 'limit_down', '_full_f5',
    ]) {
      delete clean[k];
    }
    return clean;
  })();
  if (
    seed &&
    Array.isArray(seed.bars) &&
    (hasExplicitSeed ||
      Boolean(sseBase) ||
      isSeriesAtExchangeWatermark(seed.bars, sym, period, {
        mode: seed.mode || liveStream.mode,
        updatedAtMs: Date.now(),
        includeAuction: liveStream.includeAuction,
        liveQuote: seed.quote,
      }))
  ) {
    liveStream.bars = seed.bars.map((b) => ({ ...b }));
    if ((seed.mode || liveStream.mode) === 'intraday') ensureIntradayAvg(liveStream.bars);
    liveStream.barsDate = extractBarDateYmd(liveStream.bars[liveStream.bars.length - 1]);
    liveStream.mode = seed.mode || liveStream.mode;
    liveStream.prevClose = seed.prev_close ?? seed.quote?.prev_close ?? null;
    liveStream.quote = seed.quote ? { ...seed.quote } : null;
    liveStream.f5 = seed.f5
      ? { ...(seedStoredF5 || {}), ...seed.f5 }
      : seedStoredF5
        ? { ...seedStoredF5 }
        : null;
    liveStream.ticks = Array.isArray(seed.f5?.ticks) ? seed.f5.ticks.slice(0, 24) : [];
    liveStream.hfqFactor = computeHfqFactor(liveStream.bars, liveStream.quote, adj, sym);
  } else {
    liveStream.bars = [];
    liveStream.quote = null;
    liveStream.f5 = seedStoredF5 ? { ...seedStoredF5, asks: [], bids: [], ticks: [] } : null;
    liveStream.ticks = [];
    fetchKline(sym, {
      period,
      adj,
      days: 360,
      include_auction: liveStream.includeAuction,
      state_dir: liveStream.stateDir,
    })
      .then((kl) => {
        if (gen === liveStream.gen) syncLiveStreamBaseline(kl);
      })
      .catch(() => { /* ignore */ });
  }

  const secid = sseBase && params.secid ? String(params.secid) : await resolveEmSecid(sym);
  if (gen !== liveStream.gen) return { active: false };
  liveStream.secid = secid;

  if (secid) {
    const ctrl = new AbortController();
    liveStream.abortCtrl = ctrl;
    liveStream.modeLabel = 'sse';
    // `f530' is mandatory for Eastmoney `stock/sse` to emit live 5-level order book (`f11..f20,f31..f40');
    // `f59' supplies official decimal precision and `f86' supplies authoritative exchange Unix timestamp.
    const stockFields =
      'f11,f12,f13,f14,f15,f16,f17,f18,f19,f20,f31,f32,f33,f34,f35,f36,f37,f38,f39,f40,' +
      'f43,f44,f45,f46,f47,f48,f49,f50,f51,f52,f57,f58,f59,f60,f71,f86,f116,f117,f127,f128,' +
      'f135,f136,f137,f138,f139,f140,f141,f142,f143,f144,f145,f146,f147,f148,f149,' +
      'f161,f162,f164,f167,f168,f169,f170,f171,f173,f191,f192,f193,f530';
    // Eastmoney's public `stock/sse' drops US `105/106/107.*' sockets, whereas
    // `details/sse' + `trends2/sse' + `runHybridTick' stream live US ticks & 1m bars cleanly.
    const skipPublicUsStockSse = !sseBase && isUsSessionSym(sym);
    if (!skipPublicUsStockSse) {
      consumeSseLoop(
        `/api/qt/stock/sse?fltt=2&invt=2&mpi=1000&dpt=pc.hq&ut=fa5fd1943c7b386f172d6893dbfba10b&secid=${encodeURIComponent(secid)}&fields=${stockFields}`,
        gen,
        ctrl.signal,
        ingestEastmoneyStockFrame,
        sseBase,
        watchdogMs
      );
    }
    consumeSseLoop(
      `/api/qt/stock/details/sse?secid=${encodeURIComponent(secid)}&mpi=1000&dpt=pc.hq&ut=fa5fd1943c7b386f172d6893dbfba10b&fields1=f1,f2,f3,f4&fields2=f51,f52,f53,f54,f55&pos=-18`,
      gen,
      ctrl.signal,
      ingestEastmoneyDetailsFrame,
      sseBase,
      watchdogMs
    );
    if (liveStream.mode === 'intraday') {
      const ndays = period === '5d' ? 5 : 1;
      const iscr = liveStream.includeAuction && ndays === 1 ? 1 : 0;
      consumeSseLoop(
        `/api/qt/stock/trends2/sse?secid=${encodeURIComponent(secid)}&mpi=1000&dpt=pc.hq&ut=fa5fd1943c7b386f172d6893dbfba10b&fields1=f1,f2,f3,f4,f5,f6,f7,f8,f9,f10,f11,f12,f13&fields2=f51,f52,f53,f54,f55,f56,f57,f58&ndays=${ndays}&iscr=${iscr}`,
        gen,
        ctrl.signal,
        ingestEastmoneyTrendsFrame,
        sseBase,
        watchdogMs
      );
    }
    // Hybrid sub-second fast-feed monitor: whenever Eastmoney `stock/sse` is
    // silent/dropped (> 2.2s, common during 09:30–10:00 peak), race Sina + Tencent
    // every 900ms with strict monotonic guard so price, 5-level order book & K-line
    // stay synchronized to every single 3-second exchange snapshot (~2.1s latency,
    // 3–4 seconds faster than `details/sse` batch pushes alone!).
    if (!sseBase) {
      let hybridBusy = false;
      const runHybridTick = async () => {
        if (hybridBusy || gen !== liveStream.gen || !liveStream.active || liveStream.simulating) return;
        if (Date.now() - liveStream.stockSseLastFrameAt < 2500) return;
        hybridBusy = true;
        try {
          const snap = await fetchFastQuoteAndBook(sym);
          if (gen !== liveStream.gen || !liveStream.active || !snap?.quote) return;
          const fq = snap.quote;
          if (!Number.isFinite(fq.last) || fq.last <= 0) return;
          const prevQ = liveStream.quote || {};
          const prevF5 = liveStream.f5 || { symbol: sym };
          // `fq.volume` from `fetchFastQuoteAndBook` is already in canonical volume units (`手` for CN, `股` for HK/US)!
          const newHands = toNum(fq.volume, 0) > 0 ? toNum(fq.volume, 0) : null;
          const newTime = String(fq.time || '').trim();
          const curTime = String(liveStream.lastTradeTime || prevQ.time || '').trim();
          const fqTd = String(fq.trade_date || '').slice(0, 10);
          const prevTd = String(liveStream.lastTradeDate || prevQ.trade_date || '').slice(0, 10);
          const dayRolledOver =
            (fqTd && prevTd && fqTd > prevTd) ||
            (!fqTd && curTime >= '14:55:00' && newTime >= '09:15:00' && newTime < '14:50:00');
          if (dayRolledOver) {
            liveStream.lastTradeDate = fqTd || formatMarketDateTime(Math.floor(Date.now() / 1000), sym)?.dateYmd || '';
            liveStream.lastTradeTime = '';
            liveStream.lastTotalHands = null;
            liveStream.lastTotalAmount = null;
            liveStream.ticks = [];
          } else {
            if (fqTd && prevTd && fqTd < prevTd) return;
            // Strict monotonic guard against slower CDN nodes or older snapshots on the SAME trade date
            if (newTime && curTime && newTime < curTime) return;
            if (
              newHands != null &&
              liveStream.lastTotalHands != null &&
              newHands < liveStream.lastTotalHands &&
              (!newTime || newTime <= curTime)
            ) {
              return;
            }
          }
          const fp = snap.f5Patch || {};
          const bookKey = (b) =>
            `${(b?.asks || []).map((x) => `${x.price}:${x.vol}`).join(',')}|${(b?.bids || []).map((x) => `${x.price}:${x.vol}`).join(',')}`;
          const priceChanged = !Number.isFinite(prevQ.last) || Math.abs(fq.last - prevQ.last) > 1e-6;
          const volChanged = newHands != null && newHands !== liveStream.lastTotalHands;
          const bookChanged =
            (fp.asks?.length || fp.bids?.length) && bookKey(fp) !== bookKey(prevF5);
          if (!priceChanged && !volChanged && !bookChanged) return;

          const todayYmd = formatMarketDateTime(Math.floor(Date.now() / 1000), sym)?.dateYmd || '';
          const hasActivity =
            posNum(fq.open) !== null ||
            posNum(fq.high) !== null ||
            posNum(fq.low) !== null ||
            (newHands !== null && newHands > 0) ||
            (toNum(fq.amount, 0) > 0);
          const deltaHands =
            newHands != null && liveStream.lastTotalHands != null && newHands > liveStream.lastTotalHands
              ? newHands - liveStream.lastTotalHands
              : 0;
          const newAmt = toNum(fq.amount, null);
          const deltaAmt =
            newAmt != null && liveStream.lastTotalAmount != null && newAmt > liveStream.lastTotalAmount
              ? newAmt - liveStream.lastTotalAmount
              : 0;
          if (newHands != null) liveStream.lastTotalHands = newHands;
          if (newAmt != null) liveStream.lastTotalAmount = newAmt;
          if (newTime) liveStream.lastTradeTime = newTime;
          if (fqTd || todayYmd) liveStream.lastTradeDate = fqTd || todayYmd;

          const nextQuote = {
            ...prevQ,
            ...fq,
            symbol: sym,
            name: getCanonicalName(sym) || (fq.name && fq.name !== sym ? fq.name : prevQ.name || sym),
            decimals: isCnFundSym(sym) ? 3 : (prevQ.decimals ?? fq.decimals ?? null),
            open: posNum(fq.open) ?? (hasActivity ? posNum(prevQ.open) ?? fq.last : null),
            high: posNum(fq.high) ?? (hasActivity ? Math.max(fq.last, posOr(prevQ.high, fq.last)) : null),
            low: posNum(fq.low) ?? (hasActivity ? Math.min(fq.last, posOr(prevQ.low, fq.last)) : null),
            time: newTime || prevQ.time || new Date().toTimeString().slice(0, 8),
          };
          const mergedFp = {};
          if (fp) {
            for (const [k, val] of Object.entries(fp)) {
              if (val !== null && val !== undefined && val !== '') mergedFp[k] = val;
            }
          }
          const nextF5 = {
            ...prevF5,
            ...mergedFp,
            symbol: sym,
            asks: fp?.asks?.length ? fp.asks : prevF5.asks || [],
            bids: fp?.bids?.length ? fp.bids : prevF5.bids || [],
            weibi: fp?.weibi ?? prevF5.weibi ?? null,
            weicha: fp?.weicha ?? prevF5.weicha ?? null,
            avg_price: fp?.avg_price ?? prevF5.avg_price ?? null,
            ticks: liveStream.ticks,
          };
          // If details/sse hasn't pushed this exchange tick yet during an active session, prepend live tick
          if (
            deltaHands > 0 &&
            newTime &&
            (isMarketSessionOpenNow(sym) || !liveStream.ticks.length) &&
            (!liveStream.ticks.length || newTime > (liveStream.ticks[0]?.time || ''))
          ) {
            const dir =
              Number.isFinite(prevQ.last) && fq.last < prevQ.last
                ? 'S'
                : Number.isFinite(prevQ.last) && fq.last > prevQ.last
                  ? 'B'
                  : (fp.asks?.length && fq.last >= fp.asks[fp.asks.length - 1].price ? 'B' : 'S');
            liveStream.tickSeq += 1;
            liveStream.latestTickDir = dir;
            liveStream.ticks = [
              { seq: liveStream.tickSeq, time: newTime, price: fq.last, vol: deltaHands, dir },
              ...liveStream.ticks,
            ].slice(0, 24);
            nextF5.ticks = liveStream.ticks;
          }
          liveStream.quote = nextQuote;
          liveStream.f5 = nextF5;
          liveStream.hasSessionActivity = hasActivity;
          liveStream.modeLabel = Date.now() - liveStream.detailsSseLastFrameAt < 15000 ? 'sse' : 'fast-stream';
          liveStream.lastEventAt = Date.now();
          if (hasActivity && (priceChanged || deltaHands > 0)) {
            const synth = synthesizeLiveBarFromTick(
              fq.last,
              deltaHands,
              deltaAmt,
              nextF5.avg_price,
              newHands,
              newAmt,
              liveStream.lastTradeDate,
              liveStream.lastTradeTime
            );
            if (synth) {
              if (synth.replacedBars) {
                liveStream.pendingReplaceBars = synth.replacedBars;
                liveStream.pendingTailBar = null;
                liveStream.pendingAppendBar = false;
              } else {
                liveStream.pendingTailBar = synth.tailBar;
                if (synth.appended) liveStream.pendingAppendBar = true;
              }
            }
          } else {
            syncLiveBarsToCache();
          }
          const alertEval = evaluateAlertsAgainstQuotes(liveStream.stateDir, { [sym]: nextQuote });
          if (alertEval.newly_triggered.length) {
            liveStream.pendingAlerts.push(...alertEval.newly_triggered);
          }
          scheduleLiveStreamFlush();
        } catch { /* ignore transient network blip */ }
        finally {
          hybridBusy = false;
        }
      };
      setTimeout(runHybridTick, 180);
      liveStream.hybridPollTimer = setInterval(runHybridTick, 900);
    }
    ensureQuotesPulse();
  } else {
    // Commodity / Global futures fallback: lightweight 1.2s single-ticker fast stream
    liveStream.modeLabel = 'fast-stream';
    liveStream.fastPollTimer = setInterval(async () => {
      if (gen !== liveStream.gen || !liveStream.active) return;
      try {
        const map = await fetchSinaBatch([sym]);
        const q = map[sym];
        if (!q || !Number.isFinite(q.last)) return;
        const prevPx = liveStream.quote?.last;
        const prevVol = liveStream.quote?.volume;
        const changed =
          !prevPx ||
          Math.abs(q.last - prevPx) > 1e-6 ||
          (Number.isFinite(q.volume) && q.volume !== prevVol);
        if (!changed) return;
        if (Number.isFinite(prevPx) && Math.abs(q.last - prevPx) > 1e-6) {
          liveStream.flashSeq += 1;
          liveStream.flashDir = q.last > prevPx ? 'up' : 'down';
        }
        const dVol = prevVol != null && q.volume > prevVol ? roundN(q.volume - prevVol, 2) : 0;
        const dir = prevPx && q.last < prevPx ? 'S' : 'B';
        const tm = q.time || new Date().toTimeString().slice(0, 8);
        if (dVol > 0) {
          liveStream.tickSeq += 1;
          liveStream.latestTickDir = dir;
          liveStream.ticks = [
            { seq: liveStream.tickSeq, time: tm, price: q.last, vol: dVol, dir },
            ...liveStream.ticks,
          ].slice(0, 24);
        }
        liveStream.quote = q;
        liveStream.f5 = {
          ...(liveStream.f5 || { symbol: sym }),
          asks: q.ask ? [{ level: 1, price: q.ask, vol: 12 }] : [],
          bids: q.bid ? [{ level: 1, price: q.bid, vol: 15 }] : [],
          ticks: liveStream.ticks,
        };
        liveStream.lastTradeTime = tm;
        liveStream.lastEventAt = Date.now();
        const synth = synthesizeLiveBarFromTick(
          q.last,
          dVol,
          0,
          null,
          q.volume,
          null,
          new Date().toISOString().slice(0, 10),
          tm
        );
        if (synth) {
          liveStream.pendingTailBar = synth.tailBar;
          if (synth.appended) liveStream.pendingAppendBar = true;
        }
        scheduleLiveStreamFlush();
      } catch { /* ignore transient network blip */ }
    }, 1000);
    ensureQuotesPulse();
  }

  return {
    active: true,
    symbol: sym,
    secid,
    period,
    stream_mode: liveStream.modeLabel,
  };
}

async function startMarketSimulation(stateDir, params = {}) {
  const sym = await resolveSymbol(params.symbol || liveStream.symbol || 'sh601899');
  const period = normalizePeriodCode(params.period || liveStream.period || '1d');
  const adj = ['qfq', 'hfq', 'none'].includes(String(params.adj)) ? String(params.adj) : 'qfq';
  const intervalMs = Math.max(25, Math.min(2000, Number(params.interval_ms) || 100));
  const totalSteps = Math.max(5, Math.min(5000, Number(params.count) || 120));
  const timeStrideSec = Math.max(1, Math.min(120, Number(params.time_stride_sec) || 6));

  clearLiveTimersAndSockets();
  const baseKl = await fetchKline(sym, { period, adj, days: 360, state_dir: stateDir || getDefaultStateDir() });
  const gen = ++liveStream.gen;
  liveStream.active = true;
  liveStream.simulating = true;
  liveStream.modeLabel = 'sim-exchange';
  liveStream.symbol = sym;
  liveStream.secid = (await resolveEmSecid(sym)) || '1.601899';
  liveStream.period = period;
  liveStream.adj = adj;
  liveStream.mode = ['1d', '5d'].includes(period) ? 'intraday' : 'candle';
  liveStream.stateDir = stateDir || getDefaultStateDir();
  liveStream.rawStock = {};

  let bars = Array.isArray(baseKl.bars) && baseKl.bars.length ? baseKl.bars.map((b) => ({ ...b })) : [];
  const basePx = toNum(baseKl.quote?.last) || toNum(bars[bars.length - 1]?.close) || 24.86;
  const prevClose = toNum(baseKl.prev_close) || toNum(baseKl.quote?.prev_close) || basePx;
  const tickStep = basePx >= 100 ? 0.05 : basePx >= 5 ? 0.01 : 0.001;
  const decimals = basePx >= 5 ? 2 : 3;

  // When simulating intraday `1d` after market close (already 241 full bars ending at `15:00`),
  // slice to mid-morning `10:15` (46 bars) so live intraday curve extension, VWAP & breathing dot
  // play out authentically just like a live morning trading session!
  let simClockSec = 10 * 3600 + 15 * 60;
  let simDate = extractBarDateYmd(bars[bars.length - 1]) || new Date().toISOString().slice(0, 10);
  if (liveStream.mode === 'intraday' && period === '1d' && bars.length > 60) {
    bars = bars.slice(0, 46);
    simDate = extractBarDateYmd(bars[bars.length - 1]) || simDate;
    const tailHm = String(bars[bars.length - 1]?.day || '10:15').split(':');
    if (tailHm.length >= 2) {
      simClockSec = Number(tailHm[0]) * 3600 + Number(tailHm[1]) * 60 + 3;
    }
  } else if (bars.length) {
    const lastDay = String(bars[bars.length - 1].day || '');
    const mHm = lastDay.match(/(\d{2}):(\d{2})$/);
    if (mHm) {
      simClockSec = Number(mHm[1]) * 3600 + Number(mHm[2]) * 60 + 6;
    }
    if (/^\d{4}-\d{2}-\d{2}$/.test(lastDay)) simDate = lastDay;
  }

  let curPx = toNum(bars[bars.length - 1]?.close, basePx);
  let openPx = toNum(baseKl.quote?.open, curPx);
  let highPx = Math.max(curPx, toNum(bars[bars.length - 1]?.high, curPx));
  let lowPx = Math.min(curPx, toNum(bars[bars.length - 1]?.low, curPx));
  const lotMult = cnLotMultiplier(sym);
  let cumHands =
    liveStream.mode === 'intraday'
      ? Math.max(12000, toNum(bars.reduce((s, b) => s + toNum(b.volume, 0), 0), 85000))
      : Math.max(12000, toNum(bars[bars.length - 1]?.volume, 85000));
  let cumAmt = cumHands * lotMult * curPx;
  let outerHands = Math.round(cumHands * 0.52);
  let innerHands = cumHands - outerHands;
  let mainInflow = toNum(baseKl.f5?.main_inflow, 48000000);

  liveStream.bars = bars;
  liveStream.barsDate = extractBarDateYmd(bars[bars.length - 1]) || simDate;
  liveStream.prevClose = prevClose;
  liveStream.quote = { ...(baseKl.quote || { symbol: sym, name: baseKl.name || sym, market: marketTagOf(sym) }) };
  liveStream.f5 = { ...(baseKl.f5 || { symbol: sym }) };
  liveStream.ticks = Array.isArray(baseKl.f5?.ticks) ? baseKl.f5.ticks.slice(0, 12) : [];
  liveStream.lastTotalHands = cumHands;
  liveStream.lastTotalAmount = cumAmt;

  let stepIdx = 0;
  const pad2 = (n) => String(n).padStart(2, '0');
  const fmtClock = (sec) => {
    let s = sec;
    // Skip CN lunch break 11:30..13:00
    if (s >= 11 * 3600 + 30 * 60 && s < 13 * 3600) {
      s += 90 * 60;
    }
    const hh = Math.floor(s / 3600) % 24;
    const mm = Math.floor((s % 3600) / 60);
    const ss = s % 60;
    return { effectiveSec: s, hms: `${pad2(hh)}:${pad2(mm)}:${pad2(ss)}` };
  };

  liveStream.simTimer = setInterval(() => {
    if (gen !== liveStream.gen || !liveStream.active || !liveStream.simulating) {
      clearLiveTimersAndSockets();
      return;
    }
    stepIdx += 1;
    simClockSec += timeStrideSec;
    const clk = fmtClock(simClockSec);
    simClockSec = clk.effectiveSec;
    liveStream.lastTradeDate = simDate;
    liveStream.lastTradeTime = clk.hms;

    // Realistic microstructure wave + momentum bursts
    const drift = Math.sin(stepIdx * 0.19) * 1.4 + Math.cos(stepIdx * 0.47) * 0.9;
    const tickDelta = Math.round(drift + ((stepIdx % 5) - 2) * 0.45);
    curPx = Math.max(tickStep * 5, roundN(curPx + tickDelta * tickStep, decimals));
    highPx = Math.max(highPx, curPx);
    lowPx = Math.min(lowPx, curPx);

    const isBuy = tickDelta > 0 || (tickDelta === 0 && stepIdx % 2 === 0);
    const tradeHands = Math.max(8, Math.round(35 + 140 * Math.abs(Math.sin(stepIdx * 0.73)) + (stepIdx % 7 === 0 ? 480 : 0)));
    const tradeAmt = tradeHands * lotMult * curPx;
    cumHands += tradeHands;
    cumAmt += tradeAmt;
    if (isBuy) {
      outerHands += tradeHands;
      if (tradeHands >= 200) mainInflow += tradeAmt;
    } else {
      innerHands += tradeHands;
      if (tradeHands >= 200) mainInflow -= tradeAmt;
    }
    const vwap = canonicalVwapFromVolAmt(sym, cumHands, cumAmt) ?? roundN(curPx, decimals + 1);

    // Emit realistic incremental `details/sse` frame (1-2 prints per burst)
    const detailLines = [];
    if (stepIdx % 3 === 0) {
      const subHands = Math.max(2, Math.round(tradeHands * 0.32));
      detailLines.push(`${clk.hms},${curPx.toFixed(decimals)},${subHands},2,${isBuy ? 2 : 1}`);
      detailLines.push(`${clk.hms},${curPx.toFixed(decimals)},${tradeHands - subHands},4,${isBuy ? 2 : 1}`);
    } else {
      detailLines.push(`${clk.hms},${curPx.toFixed(decimals)},${tradeHands},3,${isBuy ? 2 : 1}`);
    }
    ingestEastmoneyDetailsFrame({ full: 0, data: { details: detailLines } }, gen);

    // Emit realistic incremental `stock/sse` 5-level order book & quote frame
    const bid1 = isBuy ? roundN(curPx - tickStep, decimals) : curPx;
    const ask1 = isBuy ? curPx : roundN(curPx + tickStep, decimals);
    const bookVol = (seed) => Math.max(12, Math.round(180 + 420 * Math.abs(Math.sin(stepIdx * 0.31 + seed))));
    const floatShares =
      toNum(baseKl.f5?.float_cap) && basePx > 0
        ? baseKl.f5.float_cap / basePx
        : 2000000000;
    const stockDelta = {
      f58: liveStream.quote?.name || sym,
      f59: decimals,
      f43: curPx,
      f44: highPx,
      f45: lowPx,
      f46: openPx,
      f60: prevClose,
      f47: cumHands,
      f48: roundN(cumAmt, 2),
      f49: outerHands,
      f161: innerHands,
      f71: vwap,
      f50: roundN(1.18 + 0.35 * Math.sin(stepIdx * 0.1), 2),
      f168: roundN(((cumHands * 100) / Math.max(1e6, floatShares)) * 100, 2),
      f169: roundN(curPx - prevClose, decimals),
      f170: roundN(((curPx - prevClose) / prevClose) * 100, 2),
      f171: roundN(((highPx - lowPx) / prevClose) * 100, 2),
      f137: roundN(mainInflow, 0),
      f39: ask1, f40: bookVol(1.1),
      f37: roundN(ask1 + tickStep, decimals), f38: bookVol(2.2),
      f35: roundN(ask1 + 2 * tickStep, decimals), f36: bookVol(3.3),
      f33: roundN(ask1 + 3 * tickStep, decimals), f34: bookVol(4.4),
      f31: roundN(ask1 + 4 * tickStep, decimals), f32: bookVol(5.5),
      f19: bid1, f20: bookVol(6.6),
      f17: roundN(bid1 - tickStep, decimals), f18: bookVol(7.7),
      f15: roundN(bid1 - 2 * tickStep, decimals), f16: bookVol(8.8),
      f13: roundN(bid1 - 3 * tickStep, decimals), f14: bookVol(9.9),
      f11: roundN(bid1 - 4 * tickStep, decimals), f12: bookVol(10.5),
    };
    ingestEastmoneyStockFrame({ full: stepIdx === 1 ? 1 : 0, data: stockDelta }, gen);

    if (stepIdx >= totalSteps) {
      clearInterval(liveStream.simTimer);
      liveStream.simTimer = null;
      liveStream.simulating = false;
      liveStream.modeLabel = 'sim-complete';
      emitEvent('stream_status', {
        symbol: sym,
        period,
        simulating: false,
        completed_steps: stepIdx,
      });
    }
  }, intervalMs);

  syncLiveBarsToCache();
  return {
    simulating: true,
    symbol: sym,
    period,
    mode: liveStream.mode,
    interval_ms: intervalMs,
    total_steps: totalSteps,
    initial_bars: bars.length,
    kline: {
      ...baseKl,
      symbol: sym,
      period,
      adj,
      mode: liveStream.mode,
      prev_close: prevClose,
      bars: bars.map((b) => ({ ...b })),
      quote: liveStream.quote,
      f5: liveStream.f5,
    },
  };
}


registerSyncLiveStreamBaseline(syncLiveStreamBaseline);

export {
  stopLiveStream, syncLiveStreamBaseline, subscribeLiveStream, startMarketSimulation,
  updateQuotesPulseTargets,
};
