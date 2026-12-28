// Local JSON/Org state persistence for watchlist, groups, alerts, drawings, notes, holdings & ledger.
import fs from 'node:fs';
import path from 'node:path';
import { ensureDir, readJsonSafe, writeJsonAtomic, toNum, roundN } from './http.mjs';
import { normalizeSync } from './symbols.mjs';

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
    ai: path.join(stateDir, 'ai.json'),
  };
}

function loadWatchlistGroups(stateDir) {
  const { groups } = stateFiles(stateDir);
  const existing = readJsonSafe(groups, null);
  if (Array.isArray(existing?.groups)) {
    let migrated = false;
    const list = existing.groups.map((g) => {
      if (g?.id === 'core' && g.name === '核心持仓') {
        migrated = true;
        return { ...g, name: '持仓' };
      }
      if (g?.id === 'global' && g.name === '海外科技') {
        migrated = true;
        return { ...g, name: '科技' };
      }
      return g;
    });
    if (migrated) writeJsonAtomic(groups, { groups: list });
    return list;
  }
  const wl = loadWatchlist(stateDir);
  const seeded = [
    {
      id: 'core',
      name: '持仓',
      symbols: wl.filter((s) => /^(sh6|sz0|sz3|hk00700)/.test(s)).slice(0, 6),
    },
    {
      id: 'global',
      name: '科技',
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


export {
  DEFAULT_WATCHLIST, stateFiles,
  loadWatchlistGroups, saveWatchlistGroups,
  loadAlerts, saveAlerts,
  loadAllDrawings, loadSymbolDrawings, saveSymbolDrawings,
  loadAllNotes, loadSymbolNotes, saveSymbolNotes, scanSymbolOrgNoteDates,
  loadRealHoldingsRaw, saveRealHoldingsRaw,
  importPiMarketSeedIfNeeded, loadWatchlist, saveWatchlist, loadLedger, saveLedger,
};
