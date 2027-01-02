#!/usr/bin/env node
// Thin Keep-Alive NDJSON RPC entry for `egaf-market' (modular zero-npm ESM + node:sqlite).

import fs from 'node:fs';
import { createInterface } from 'node:readline';
import {
  setDefaultStateDir, getDefaultStateDir, ensureDir, readJsonSafe, writeJsonAtomic, toNum, roundN, nowStamp,
} from './lib/http.mjs';
import {
  getDbStats, getCachedF9, getCachedDataset, pruneBarsCache, listAlertHistory, clearAlertHistory,
  listRealTxns, listDailyNav, getAiAnalysis, listAiAnalyses, listAiAnalysisHistory, clearAiAnalyses, closeAllDbs,
  resolveSettledTradeDate, listAvailableIntradayDates, backfillMissingTechnicals, countCnFundamentalsCoverage,
  queryScreenerView, queryConvertibleBondsView,
} from './lib/storage.mjs';
import { runBacktestOnBars } from './lib/indicators.mjs';
import { liveStream, emitEvent, registerBreadthFetcher } from './lib/live-state.mjs';
import {
  normalizeSync, searchSymbols, resolveSymbol, marketTagOf, normalizePeriodCode,
} from './lib/symbols.mjs';
import {
  stateFiles, resolveSyncDir, getSyncDirStatus, configureSyncDir,
  loadWatchlistGroups, saveWatchlistGroups, loadWatchlistPinnedTop, saveWatchlistPinnedTop,
  loadAlerts, saveAlerts,
  loadSymbolDrawings, saveSymbolDrawings, loadSymbolNotes, saveSymbolNotes,
  scanSymbolOrgNoteDates, loadRealHoldingsRaw, saveRealHoldingsRaw,
  importPiMarketSeedIfNeeded, loadWatchlist, saveWatchlist,
} from './lib/state-files.mjs';
import {
  previewWatchlistImport, commitWatchlistImport, exportWatchlistToFile,
} from './lib/watchlist-io.mjs';
import { fetchQuotesMap, searchWithLiveQuotes, fetchF5Snapshot, fetchFullDayTicks } from './lib/quotes.mjs';
import {
  fetchKline, fetchHistoricalIntraday, prefetchKlinePeriods, isSeriesAtExchangeWatermark,
  getMarketDataSyncStatus, syncMarketDataWarehouse, cancelMarketDataWarehouseSync,
} from './lib/kline.mjs';
import { fetchOptionChainDispatch, fetchOptionContractKline } from './lib/options.mjs';
import { readBrokerCredentials } from './lib/broker-adapter.mjs';
import {
  fetchBreadthSnapshot, fetchSectorsAndBreadth, fetchScreener, fetchAnnouncementDetail,
  fetchStockDeepBrief, fetchF9Profile, syncAllCnBulkFundamentals,
  fetchReviewDispatch, fetchMarketRadar, fetchMultiStockPk, probeSourceHealth,
} from './lib/research.mjs';
import {
  evaluateAlertsAgainstQuotes, buildRealHoldingsSnapshot,
  addRealTxn, removeRealTxn, upsertRealHoldingCompat, deleteRealHoldingCompat,
  replaceAllRealHoldingsCompat, previewBrokerCsv, importBrokerCsv, exportRealPortfolioCsv,
  buildPortfolioSnapshot, placeOrder, closePosition, cancelPlans,
} from './lib/portfolio.mjs';
import {
  ALERT_KINDS, defaultCooldownMin, evaluateAllAlerts,
} from './lib/alerts-engine.mjs';
import {
  stopLiveStream, subscribeLiveStream, startMarketSimulation, updateQuotesPulseTargets,
} from './lib/stream.mjs';
import {
  getAiStatus, saveAiCredentials, probeAiConnection, cancelActiveAiStream,
} from './lib/ai-engine.mjs';
import {
  dispatchAiAnalyze, runAiNaturalScreener,
} from './lib/ai-context.mjs';

for (let i = 2; i < process.argv.length; i++) {
  if (process.argv[i] === '--state-dir' && process.argv[i + 1]) {
    setDefaultStateDir(process.argv[++i]);
  }
}

process.on('exit', () => closeAllDbs());
registerBreadthFetcher(fetchBreadthSnapshot);

// Incrementally finish backfilling 250-day `security_technicals` on migrated databases
// in small idle slices so `v_security_overview` has 100% factor coverage without blocking RPCs.
function scheduleBackgroundTechnicalsBackfill(delayMs = 250) {
  const timer = setTimeout(() => {
    try {
      const sd = getDefaultStateDir();
      if (!sd) return;
      const res = backfillMissingTechnicals(sd, 950);
      if (res.remaining > 0) scheduleBackgroundTechnicalsBackfill(60);
    } catch { /* non-fatal */ }
  }, delayMs);
  if (typeof timer?.unref === 'function') timer.unref();
}
scheduleBackgroundTechnicalsBackfill();

function scheduleBackgroundFundamentalsBackfill(delayMs = 1200) {
  const timer = setTimeout(async () => {
    try {
      const sd = getDefaultStateDir();
      if (!sd || process.env.EGAF_TEST_OFFLINE === '1') return;
      if (countCnFundamentalsCoverage(sd) < 4800) {
        await syncAllCnBulkFundamentals(sd, { force: false });
      }
    } catch { /* non-fatal */ }
  }, delayMs);
  if (typeof timer?.unref === 'function') timer.unref();
}
scheduleBackgroundFundamentalsBackfill();

const BENCHMARK_INDICES = ['sh000001', 'sh000300', 'sz399006', 'hkHSTECH', 'yh_^IXIC', 'hf_GC', 'yh_USDCNH=X'];
let alertIdSeq = 0;

async function fetchDashboard(stateDir, params = {}) {
  const watchSymbols = loadWatchlist(stateDir);
  const bmList =
    Array.isArray(params.benchmarks) && params.benchmarks.length
      ? params.benchmarks.map((s) => String(s || '').trim()).filter(Boolean)
      : BENCHMARK_INDICES;
  const activeSym = params.symbol ? await resolveSymbol(params.symbol).catch(() => watchSymbols[0]) : watchSymbols[0];
  const period = normalizePeriodCode(params.period ?? params.scale ?? '1D');
  const adj = params.adj || 'qfq';

  const pinnedSyms = Array.isArray(params.pinned_symbols)
    ? params.pinned_symbols.map((s) => String(s || '').trim()).filter(Boolean)
    : [];
  const watchGroups = loadWatchlistGroups(stateDir);
  const pinnedTop = loadWatchlistPinnedTop(stateDir);
  const currentAlerts = loadAlerts(stateDir);
  const alertSyms = currentAlerts
    .filter((a) => a.enabled && !a.triggered && a.symbol)
    .map((a) => a.symbol);

  const streamHealthy =
    Boolean(params.skip_kline_when_streaming) &&
    liveStream.active &&
    !liveStream.simulating &&
    liveStream.symbol === activeSym &&
    liveStream.period === period &&
    (liveStream.adj || 'qfq') === adj &&
    liveStream.bars.length > 0 &&
    Date.now() - liveStream.lastEventAt < 60000 &&
    isSeriesAtExchangeWatermark(liveStream.bars, activeSym, period, {
      mode: liveStream.mode,
      updatedAtMs: liveStream.lastEventAt,
      includeAuction: Boolean(params.include_auction),
      liveQuote: liveStream.quote,
    });

  const forceQuotes = Boolean(params.force_quotes);
  const [quotesMap, klineData, secBreadth, portfolio, realHoldings] = await Promise.all([
    fetchQuotesMap(
      [...new Set([...bmList, ...watchSymbols, ...pinnedSyms, activeSym, ...alertSyms])],
      { force: forceQuotes }
    ),
    streamHealthy
      ? Promise.resolve(null)
      : fetchKline(activeSym, {
          period,
          adj,
          days: Number(params.days) || 360,
          include_auction: Boolean(params.include_auction),
          include_prepost: Boolean(params.include_prepost),
          indicator_cfg: params.indicator_cfg || null,
          state_dir: stateDir,
        }).catch((err) => ({
          symbol: activeSym,
          name: activeSym,
          period,
          adj,
          mode: 'candle',
          bars: [],
          error: err.message,
        })),
    params.include_sectors !== false
      ? fetchSectorsAndBreadth(params.board_kind || 'industry', stateDir)
      : fetchBreadthSnapshot().then((breadth) => ({ sectors: null, breadth })).catch(() => null),
    buildPortfolioSnapshot(stateDir),
    buildRealHoldingsSnapshot(stateDir),
  ]);

  const alertEval = await evaluateAllAlerts(stateDir, quotesMap, {
    autoBreakoutPush: Boolean(params.auto_breakout_push),
  });
  const benchmarks = bmList
    .map((s) => quotesMap[s] || quotesMap[normalizeSync(s)])
    .filter(Boolean);
  const watchlist = watchSymbols.map(
    (s) => quotesMap[s] || { symbol: s, name: s, market: marketTagOf(s), last: null, change_pct: null }
  );

  const pinnedQuotes = pinnedSyms
    .map((s) => quotesMap[s] || quotesMap[normalizeSync(s)])
    .filter(Boolean);

  updateQuotesPulseTargets([...new Set([...watchSymbols, ...pinnedSyms])], bmList);
  const streamStaleOnReveal =
    Boolean(params.ensure_stream) &&
    (!liveStream.active ||
      liveStream.symbol !== activeSym ||
      liveStream.period !== period ||
      (liveStream.adj || 'qfq') !== adj ||
      Date.now() - liveStream.lastEventAt > 15000);
  // Only `bootstrap`, explicit `ensure_stream` reveal recovery, or an inactive stream attaches here;
  // periodic 5s `poll` must NEVER overwrite `liveStream.symbol`/`period` while the user clicks tabs!
  if (
    (params.attach_stream !== false || streamStaleOnReveal) &&
    params.stream !== false &&
    !params.paused &&
    !liveStream.simulating &&
    (params._op === 'bootstrap' || !liveStream.active || streamStaleOnReveal)
  ) {
    subscribeLiveStream(stateDir, {
      symbol: activeSym,
      period,
      adj,
      include_auction: Boolean(params.include_auction),
      seed_kline: klineData || undefined,
      watch_symbols: watchSymbols,
      benchmark_symbols: bmList,
    }).catch(() => { /* optional stream attach */ });
  }

  return {
    benchmarks,
    watchlist,
    pinned_quotes: pinnedQuotes,
    watchlist_groups: watchGroups,
    pinned_top: pinnedTop,
    alerts: alertEval.alerts,
    newly_triggered_alerts: alertEval.newly_triggered,
    active_symbol: activeSym,
    kline: klineData,
    stream_healthy: streamHealthy,
    sectors: secBreadth?.sectors || null,
    breadth: secBreadth?.breadth || null,
    portfolio,
    real_holdings: realHoldings,
    sync_dir: resolveSyncDir(stateDir),
    stream_mode: liveStream.modeLabel || 'poll',
    updated_at: new Date().toTimeString().slice(0, 8),
  };
}


async function dispatchRpc(msg) {
  const stateDir = msg.state_dir || getDefaultStateDir();
  ensureDir(stateDir);
  const p = msg.params || {};

  switch (msg.op) {
    case 'ping':
      return { pong: true, broker: readBrokerCredentials(stateDir).mode };
    case 'sync_dir_status':
      return getSyncDirStatus(stateDir);
    case 'sync_dir_set':
      return configureSyncDir(stateDir, p.sync_dir || '');
    case 'bootstrap': {
      const dash = await fetchDashboard(stateDir, { ...p, _op: msg.op });
      // Pre-warm settled All-A relational overview (`v_security_overview')
      // silently in background if missing or stale so clicking `选股 -> 全部A股' opens in 0ms!
      setTimeout(() => {
        try {
          const settledTd = resolveSettledTradeDate(stateDir, 'sh000001');
          const curView = queryScreenerView(stateDir, { preset: 'all_cn', limit: 10 });
          const freshEnough =
            (Number(curView?.universe_count) || 0) >= 4000 &&
            String(curView?.trade_date || '') >= settledTd;
          if (!freshEnough) {
            fetchScreener(stateDir, { preset: 'all_cn' }).catch(() => { /* best-effort */ });
          }
          // Pre-seed ETF, HK, US, and Convertible Bond relational views once if empty
          // so every single Screener preset button renders in `< 5 ms' on Frame 0!
          if ((queryScreenerView(stateDir, { preset: 'etf_core', limit: 5 })?.universe_count || 0) < 15) {
            fetchScreener(stateDir, { preset: 'etf_core', force_network: true }).catch(() => null);
          }
          if ((queryScreenerView(stateDir, { preset: 'hk_hot', limit: 5 })?.universe_count || 0) < 15) {
            fetchScreener(stateDir, { preset: 'hk_hot', force_network: true }).catch(() => null);
          }
          if ((queryScreenerView(stateDir, { preset: 'us_hot', limit: 5 })?.universe_count || 0) < 15) {
            fetchScreener(stateDir, { preset: 'us_hot', force_network: true }).catch(() => null);
          }
          if ((queryConvertibleBondsView(stateDir, 5)?.length || 0) < 5) {
            fetchScreener(stateDir, { preset: 'cbond', force_network: true }).catch(() => null);
          }
        } catch { /* ignore */ }
      }, 450);
      return dash;
    }
    case 'poll':
      return await fetchDashboard(stateDir, { ...p, _op: msg.op });
    case 'stream_subscribe':
      return await subscribeLiveStream(stateDir, p);
    case 'stream_unsubscribe':
      return stopLiveStream();
    case 'stream_simulate':
      return await startMarketSimulation(stateDir, p);
    case 'stream_stop_simulate':
      stopLiveStream();
      return await subscribeLiveStream(stateDir, p);
    case 'quotes': {
      const rawSyms = Array.isArray(p.symbols)
        ? p.symbols.map((s) => String(s || '').trim()).filter(Boolean)
        : [];
      const syms = [];
      for (const rs of rawSyms) {
        const resolved = await resolveSymbol(rs).catch(() => normalizeSync(rs));
        if (resolved && !syms.includes(resolved)) syms.push(resolved);
      }
      if (p.update_benchmarks && syms.length > 0) {
        updateQuotesPulseTargets(null, syms);
      }
      const qm = await fetchQuotesMap(syms, { force: Boolean(p.force) });
      return {
        symbols: syms,
        items: syms.map((s) => qm[s] || qm[normalizeSync(s)] || {
          symbol: s,
          name: s,
          market: marketTagOf(s),
        }).filter(Boolean),
      };
    }
    case 'kline':
      return await fetchKline(p.symbol, { ...p, state_dir: stateDir });
    case 'kline_prefetch':
      return await prefetchKlinePeriods(p.symbol, { ...p, state_dir: stateDir });
    case 'f5':
      return await fetchF5Snapshot(await resolveSymbol(p.symbol), null, stateDir);
    case 'f1_ticks':
      return await fetchFullDayTicks(stateDir, p.symbol, { force: Boolean(p.force) });
    case 'f9':
      return await fetchF9Profile(p.symbol, stateDir);
    case 'stock_brief':
      return await fetchStockDeepBrief(p.symbol, stateDir);
    case 'ann_detail':
      return await fetchAnnouncementDetail(p.art_code, stateDir);
    case 'review':
      return await fetchReviewDispatch(p.kind || 'telegraph', stateDir, p);
    case 'screener':
      return await fetchScreener(stateDir, p);
    case 'watchlist_groups_get':
      return { groups: loadWatchlistGroups(stateDir), pinned_top: loadWatchlistPinnedTop(stateDir) };
    case 'watchlist_group_save': {
      const groups = loadWatchlistGroups(stateDir);
      const gid = String(p.id || `grp_${Date.now() % 100000}`).trim();
      const gname = String(p.name || '新分组').trim();
      let initSyms = null;
      if (Array.isArray(p.symbols)) {
        initSyms = [];
        for (const raw of p.symbols) {
          try {
            const s = await resolveSymbol(raw);
            if (s && !initSyms.includes(s)) initSyms.push(s);
          } catch { /* skip */ }
        }
      } else if (p.symbol) {
        initSyms = [await resolveSymbol(p.symbol)];
      }
      const idx = groups.findIndex((g) => g.id === gid);
      if (idx >= 0) {
        groups[idx].name = gname;
        if (initSyms !== null) groups[idx].symbols = initSyms;
      } else {
        groups.push({ id: gid, name: gname, symbols: initSyms || [] });
      }
      if (initSyms && initSyms.length) {
        const wl = loadWatchlist(stateDir);
        const missing = initSyms.filter((s) => !wl.includes(s));
        if (missing.length) saveWatchlist(stateDir, [...missing, ...wl]);
      }
      return { groups: saveWatchlistGroups(stateDir, groups) };
    }
    case 'watchlist_group_reorder': {
      const groups = loadWatchlistGroups(stateDir);
      const gid = String(p.id || '').trim();
      const isDown = p.dir === 'down' || Number(p.dir) > 0;
      const idx = groups.findIndex((g) => g.id === gid);
      if (idx >= 0) {
        const swapIdx = isDown ? idx + 1 : idx - 1;
        if (swapIdx >= 0 && swapIdx < groups.length) {
          const tmp = groups[idx];
          groups[idx] = groups[swapIdx];
          groups[swapIdx] = tmp;
        }
      }
      return { groups: saveWatchlistGroups(stateDir, groups) };
    }
    case 'watchlist_group_set_order': {
      const groups = loadWatchlistGroups(stateDir);
      const ids = Array.isArray(p.ids) ? p.ids.map((x) => String(x || '').trim()).filter(Boolean) : [];
      const byId = new Map(groups.map((g) => [g.id, g]));
      const next = [];
      for (const id of ids) {
        if (byId.has(id)) {
          next.push(byId.get(id));
          byId.delete(id);
        }
      }
      for (const g of byId.values()) next.push(g);
      return { groups: saveWatchlistGroups(stateDir, next) };
    }
    case 'watchlist_group_set_symbols': {
      const groups = loadWatchlistGroups(stateDir);
      const gid = String(p.group_id || '').trim();
      const mode = String(p.mode || 'replace');
      const g = groups.find((x) => x.id === gid);
      const resolved = [];
      for (const raw of Array.isArray(p.symbols) ? p.symbols : []) {
        try {
          const s = await resolveSymbol(raw);
          if (s && !resolved.includes(s)) resolved.push(s);
        } catch { /* skip */ }
      }
      if (g) {
        if (mode === 'add') {
          g.symbols = [...new Set([...resolved, ...(g.symbols || [])])];
        } else if (mode === 'remove') {
          const rmSet = new Set(resolved);
          g.symbols = (g.symbols || []).filter((s) => !rmSet.has(s));
        } else {
          g.symbols = resolved;
        }
      }
      const wl = loadWatchlist(stateDir);
      if (mode !== 'remove' && resolved.length) {
        const missing = resolved.filter((s) => !wl.includes(s));
        if (missing.length) {
          const nextWl = [...missing, ...wl];
          saveWatchlist(stateDir, nextWl);
          updateQuotesPulseTargets(nextWl, null);
        }
      }
      return {
        group_id: gid,
        groups: saveWatchlistGroups(stateDir, groups),
        watchlist_symbols: loadWatchlist(stateDir),
      };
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
      const curPins = loadWatchlistPinnedTop(stateDir);
      const wasPinned = p.pinned !== undefined ? !p.pinned : curPins.includes(sym);
      const nextPins = wasPinned
        ? curPins.filter((x) => x !== sym)
        : [sym, ...curPins.filter((x) => x !== sym)];
      const savedPins = saveWatchlistPinnedTop(stateDir, nextPins);
      const cur = loadWatchlist(stateDir);
      const pinSet = new Set(savedPins);
      const next = [
        ...savedPins.filter((x) => cur.includes(x) || x === sym),
        ...cur.filter((x) => !pinSet.has(x)),
      ];
      saveWatchlist(stateDir, next);
      updateQuotesPulseTargets(next, null);
      const qmap = await fetchQuotesMap(next);
      return {
        symbol: sym,
        pinned: !wasPinned,
        pinned_top: savedPins,
        watchlist: next.map((s) => qmap[s] || { symbol: s, name: s, market: marketTagOf(s) }),
      };
    }
    case 'alerts_get':
      return { alerts: loadAlerts(stateDir), history: listAlertHistory(stateDir, 60) };
    case 'alerts_evaluate_all': {
      const res = await evaluateAllAlerts(stateDir, null, { force: true });
      return { ...res, history: listAlertHistory(stateDir, 60) };
    }
    case 'alert_add': {
      const kind = ALERT_KINDS.includes(p.kind) ? p.kind : 'price_above';
      const isSectorRule = kind === 'sector_surge';
      const sym = isSectorRule && !p.symbol ? 'sh000001' : await resolveSymbol(p.symbol);
      const qmap = isSectorRule ? {} : await fetchQuotesMap([sym]).catch(() => ({}));
      const q = qmap[sym];
      const alerts = loadAlerts(stateDir);
      const defaultTh =
        kind === 'sector_surge' ? 1.8 :
        kind === 'rsi_overbought' ? 75 :
        kind === 'rsi_oversold' ? 25 :
        kind === 'vol_breakout' ? 2.0 :
        kind === 'ma_golden' || kind === 'ma_death' || kind === 'limit_open' ? 0 :
        q?.last || 0;
      const cdMin =
        p.cooldown_min !== undefined && p.cooldown_min !== null
          ? Math.max(0, Math.round(Number(p.cooldown_min) || 0))
          : defaultCooldownMin(kind);
      const item = {
        id: `AL${Date.now() % 1000000}-${++alertIdSeq}`,
        symbol: sym,
        name: String(p.name || (isSectorRule ? '全市场热门板块' : q?.name || sym)),
        kind,
        threshold: roundN(toNum(p.threshold, defaultTh), 4),
        cooldown_min: cdMin,
        enabled: true,
        triggered: false,
        triggered_at: '',
        last_triggered_ms: 0,
        triggered_val: null,
        trigger_count: 0,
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
          it.last_triggered_ms = 0;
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
    case 'real_holding_upsert':
      return await upsertRealHoldingCompat(stateDir, p);
    case 'real_holding_delete':
      return await deleteRealHoldingCompat(stateDir, p.symbol);
    case 'real_holdings_set':
      return await replaceAllRealHoldingsCompat(stateDir, p.items || []);
    case 'real_txn_add':
      return await addRealTxn(stateDir, p);
    case 'real_txn_delete':
      return await removeRealTxn(stateDir, p.id);
    case 'real_txns_list':
      return { items: listRealTxns(stateDir).reverse() };
    case 'real_nav_history':
      return { items: listDailyNav(stateDir, p.limit || 180) };
    case 'real_csv_preview':
      return await previewBrokerCsv(stateDir, p.csv || '', p.file_path || '');
    case 'real_csv_import':
      return await importBrokerCsv(stateDir, p.csv || '', p.file_path || '');
    case 'real_csv_export':
      return exportRealPortfolioCsv(stateDir, p.file_path || '');
    case 'health_check':
      return await probeSourceHealth(stateDir);
    case 'db_stats':
      return getDbStats(stateDir);
    case 'db_prune':
      return pruneBarsCache(
        stateDir,
        p.max_age_days ?? 30,
        [...new Set([...BENCHMARK_INDICES, ...loadWatchlist(stateDir)])]
      );
    case 'data_sync_status': {
      const holdingSyms = loadRealHoldingsRaw(stateDir)
        .map((h) => normalizeSync(h?.symbol))
        .filter(Boolean);
      return getMarketDataSyncStatus(
        stateDir,
        [...new Set([...loadWatchlist(stateDir), ...holdingSyms])],
        Array.isArray(p.benchmarks) && p.benchmarks.length ? p.benchmarks : BENCHMARK_INDICES
      );
    }
    case 'data_sync_run': {
      const bmList =
        Array.isArray(p.benchmarks) && p.benchmarks.length ? p.benchmarks : BENCHMARK_INDICES;
      const holdingSyms = loadRealHoldingsRaw(stateDir)
        .map((h) => normalizeSync(h?.symbol))
        .filter(Boolean);
      const targets =
        Array.isArray(p.symbols) && p.symbols.length
          ? p.symbols
          : [...new Set([...bmList, ...loadWatchlist(stateDir), ...holdingSyms])];
      const syncRes = await syncMarketDataWarehouse(stateDir, {
        scope: p.scope || 'watchlist',
        datasets: Array.isArray(p.datasets) && p.datasets.length ? p.datasets : null,
        span: p.span || 'incremental',
        symbols: targets,
        periods: Array.isArray(p.periods) && p.periods.length ? p.periods : null,
        days: Number(p.days) || null,
        force: Boolean(p.force),
        extraHooks: {
          syncBulkF9: async ({ force } = {}) => {
            const r = await syncAllCnBulkFundamentals(stateDir, { force: Boolean(force) });
            return { skipped: Boolean(r?.skipped), updated: Number(r?.updated) > 0 };
          },
          syncF9Symbol: async (sym, { force } = {}) => {
            if (!force) {
              const hit = getCachedF9(stateDir, sym, 14 * 86400 * 1000);
              if (hit) return { skipped: true, updated: false };
            }
            const [f9, brief] = await Promise.allSettled([
              fetchF9Profile(sym, stateDir),
              fetchStockDeepBrief(sym, stateDir),
            ]);
            return {
              skipped: false,
              updated: f9.status === 'fulfilled' || brief.status === 'fulfilled',
            };
          },
          syncMarketReview: async ({ force } = {}) => {
            const settledTd = resolveSettledTradeDate(stateDir, 'sh000001');
            if (!force) {
              const sqlView = queryScreenerView(stateDir, { preset: 'all_cn', limit: 20 });
              if (sqlView?.universe_count >= 4000 && sqlView.trade_date >= settledTd) {
                return { skipped: true, updated: 0 };
              }
            }
            const jobs = await Promise.allSettled([
              fetchSectorsAndBreadth('industry', stateDir),
              fetchSectorsAndBreadth('concept', stateDir),
              fetchReviewDispatch('ladder', stateDir),
              fetchReviewDispatch('lhb', stateDir),
              fetchMarketRadar('', { stateDir, scope: 'all', category: 'all' }),
              fetchScreener(stateDir, { preset: 'all_cn', force_network: true }),
              fetchScreener(stateDir, { preset: 'etf_core', force_network: true }),
              fetchScreener(stateDir, { preset: 'hk_hot', force_network: true }),
              fetchScreener(stateDir, { preset: 'us_hot', force_network: true }),
              fetchScreener(stateDir, { preset: 'cbond', force_network: true }),
              syncAllCnBulkFundamentals(stateDir, { force: Boolean(force) }),
            ]);
            return { updated: jobs.filter((j) => j.status === 'fulfilled').length };
          },
        },
        onProgress: (prog) => emitEvent('data_sync_progress', prog),
      });
      if ((p.scope || 'watchlist') === 'all_cn' && !syncRes?.cancelled) {
        const settledTd = resolveSettledTradeDate(stateDir, 'sh000001');
        const curView = queryScreenerView(stateDir, { preset: 'all_cn', limit: 10 });
        if (Boolean(p.force) || curView.universe_count < 4000 || curView.trade_date < settledTd) {
          await fetchScreener(stateDir, { preset: 'all_cn', force_network: true }).catch(() => null);
        }
      }
      return syncRes;
    }
    case 'data_sync_cancel':
      return cancelMarketDataWarehouseSync();
    case 'watchlist_import_preview':
      return await previewWatchlistImport(stateDir, p);
    case 'watchlist_import_commit': {
      const res = await commitWatchlistImport(stateDir, p);
      updateQuotesPulseTargets(loadWatchlist(stateDir), null);
      return res;
    }
    case 'watchlist_export':
      return await exportWatchlistToFile(stateDir, p);
    case 'alert_history':
      return { items: listAlertHistory(stateDir, p.limit || 80) };
    case 'alert_history_clear':
      clearAlertHistory(stateDir);
      return { items: [] };
    case 'backtest': {
      const kl = await fetchKline(p.symbol, { period: p.period || '1D', adj: p.adj || 'qfq', days: Number(p.days) || 360, include_f5: false, state_dir: stateDir });
      return { symbol: kl.symbol, name: kl.name, period: kl.period, ...runBacktestOnBars(kl.bars || [], p) };
    }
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
      if (exists) {
        const curPins = loadWatchlistPinnedTop(stateDir);
        if (curPins.includes(sym)) {
          saveWatchlistPinnedTop(stateDir, curPins.filter((x) => x !== sym));
        }
      }
      updateQuotesPulseTargets(next, null);
      const qmap = await fetchQuotesMap(next);
      return {
        symbol: sym,
        in_watchlist: !exists,
        pinned_top: loadWatchlistPinnedTop(stateDir),
        watchlist: next.map((s) => qmap[s] || { symbol: s, name: s, market: marketTagOf(s) }),
      };
    }
    case 'hist_intraday':
      return await fetchHistoricalIntraday(p.symbol, p.date, stateDir);
    case 'intraday_dates': {
      const sym = await resolveSymbol(p.symbol);
      return { symbol: sym, dates: listAvailableIntradayDates(stateDir, sym, p.limit || 120) };
    }
    case 'breadth':
      return await fetchBreadthSnapshot();
    case 'sectors':
    case 'boards':
      return await fetchSectorsAndBreadth(p.kind || 'industry', stateDir);
    case 'options_chain':
      return await fetchOptionChainDispatch(p.underlying, p.expiry, stateDir);
    case 'option_kline':
      return await fetchOptionContractKline(p, stateDir);
    case 'market_radar':
      return await fetchMarketRadar(p.symbol || '', {
        scope: p.scope || 'all',
        category: p.category || 'all',
        symbols: Array.isArray(p.symbols) ? p.symbols : undefined,
        stateDir,
      });
    case 'watchlist_set': {
      const resolved = [];
      for (const raw of p.symbols || []) {
        try {
          const s = await resolveSymbol(raw);
          if (s && !resolved.includes(s)) resolved.push(s);
        } catch { /* skip invalid */ }
      }
      const saved = saveWatchlist(stateDir, resolved);
      updateQuotesPulseTargets(saved, null);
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
      updateQuotesPulseTargets(next, null);
      return await fetchDashboard(stateDir, {
        symbol: sym,
        period: p.period ?? p.scale ?? '1D',
        adj: p.adj || 'qfq',
        include_sectors: false,
        _op: 'bootstrap',
      });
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
    case 'ai_status':
      return getAiStatus(stateDir, p);
    case 'ai_save_key':
      return saveAiCredentials(stateDir, p);
    case 'ai_test':
      return await probeAiConnection(stateDir, p);
    case 'ai_analyze':
      return await dispatchAiAnalyze(stateDir, p);
    case 'ai_screener':
      return await runAiNaturalScreener(stateDir, p);
    case 'ai_cancel':
      return cancelActiveAiStream(p.req_id || null);
    case 'ai_get_cached':
      return { record: getAiAnalysis(stateDir, p.cache_key) };
    case 'ai_history':
      return {
        items: p.cache_key
          ? listAiAnalysisHistory(stateDir, p.cache_key, p.limit || 5)
          : listAiAnalyses(stateDir, p.limit || 20),
      };
    case 'ai_clear':
      return clearAiAnalyses(stateDir, p.cache_key || null);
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

