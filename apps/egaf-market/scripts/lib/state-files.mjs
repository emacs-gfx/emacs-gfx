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

const PORTABLE_SYNC_FILES = [
  'watchlist.json',
  'watchlist_groups.json',
  'alerts.json',
  'drawings.json',
  'notes.json',
  'real_holdings.json',
  'ledger.json',
];

const CLOUD_ROOT_BASENAME_RE =
  /^(OneDrive(\s*-.*)?|iCloud|iCloudDrive|com~apple~CloudDocs|Dropbox|Nutstore(\s*Files)?|坚果云|Google\s*Drive|BaiduSyncdisk|WPS\s*Cloud)$/i;

function normalizeCloudSyncTarget(rawDir) {
  const clean = typeof rawDir === 'string' ? rawDir.trim() : '';
  if (!clean) return '';
  const resolved = path.resolve(clean);
  const base = path.basename(resolved);
  return CLOUD_ROOT_BASENAME_RE.test(base) ? path.join(resolved, 'egaf-market') : resolved;
}

function syncConfigPath(stateDir) {
  return path.join(stateDir, 'sync-config.json');
}

function resolveSyncDir(stateDir) {
  const cfg = readJsonSafe(syncConfigPath(stateDir), null);
  const raw = typeof cfg?.sync_dir === 'string' ? cfg.sync_dir.trim() : '';
  if (!raw) return stateDir;
  const resolved = normalizeCloudSyncTarget(raw);
  try {
    ensureDir(resolved);
    return resolved;
  } catch {
    return stateDir;
  }
}

function getSyncDirStatus(stateDir) {
  const cfg = readJsonSafe(syncConfigPath(stateDir), null);
  const raw = typeof cfg?.sync_dir === 'string' ? cfg.sync_dir.trim() : '';
  const syncDir = resolveSyncDir(stateDir);
  return {
    state_dir: stateDir,
    sync_dir: syncDir,
    custom: Boolean(raw && path.resolve(syncDir) !== path.resolve(stateDir)),
    portable_files: PORTABLE_SYNC_FILES,
  };
}

function configureSyncDir(stateDir, nextSyncDir = '') {
  ensureDir(stateDir);
  const prevDir = resolveSyncDir(stateDir);
  const cleanNext = typeof nextSyncDir === 'string' ? nextSyncDir.trim() : '';
  const targetDir = cleanNext ? normalizeCloudSyncTarget(cleanNext) : stateDir;
  ensureDir(targetDir);

  const seededFiles = [];
  const existingFiles = [];
  if (path.resolve(targetDir) !== path.resolve(prevDir)) {
    const srcDirs = [prevDir];
    if (path.resolve(stateDir) !== path.resolve(prevDir)) srcDirs.push(stateDir);
    for (const fname of PORTABLE_SYNC_FILES) {
      const dst = path.join(targetDir, fname);
      if (fs.existsSync(dst)) {
        existingFiles.push(fname);
        continue;
      }
      const src = srcDirs.map((d) => path.join(d, fname)).find((p) => fs.existsSync(p));
      if (src) {
        try {
          fs.copyFileSync(src, dst);
          seededFiles.push(fname);
        } catch { /* ignore */ }
      }
    }
    const dstNotes = path.join(targetDir, 'notes');
    for (const sdir of srcDirs) {
      const srcNotes = path.join(sdir, 'notes');
      if (!fs.existsSync(srcNotes)) continue;
      try {
        ensureDir(dstNotes);
        for (const ent of fs.readdirSync(srcNotes)) {
          if (!ent.endsWith('.org')) continue;
          const dstOrg = path.join(dstNotes, ent);
          const srcOrg = path.join(srcNotes, ent);
          if (!fs.existsSync(dstOrg)) {
            fs.copyFileSync(srcOrg, dstOrg);
            seededFiles.push(`notes/${ent}`);
          } else {
            existingFiles.push(`notes/${ent}`);
          }
        }
      } catch { /* ignore */ }
    }
  }

  writeJsonAtomic(syncConfigPath(stateDir), {
    sync_dir: cleanNext && path.resolve(targetDir) !== path.resolve(stateDir) ? targetDir : '',
    updated_at: Date.now(),
  });
  return {
    ...getSyncDirStatus(stateDir),
    seeded_files: seededFiles,
    existing_files: existingFiles,
  };
}

function stateFiles(stateDir) {
  const portableDir = resolveSyncDir(stateDir);
  return {
    syncDir: portableDir,
    watchlist: path.join(portableDir, 'watchlist.json'),
    groups: path.join(portableDir, 'watchlist_groups.json'),
    alerts: path.join(portableDir, 'alerts.json'),
    drawings: path.join(portableDir, 'drawings.json'),
    notesJson: path.join(portableDir, 'notes.json'),
    notesDir: path.join(portableDir, 'notes'),
    realHoldings: path.join(portableDir, 'real_holdings.json'),
    ledger: path.join(portableDir, 'ledger.json'),
    // Machine-local `0600` credentials & SQLite caches NEVER enter cloud sync folders!
    broker: path.join(stateDir, 'broker.json'),
    ai: path.join(stateDir, 'ai.json'),
  };
}

function loadWatchlistGroups(stateDir) {
  const { groups } = stateFiles(stateDir);
  const existing = readJsonSafe(groups, null);
  const prevPins = Array.isArray(existing?.pinned_top) ? existing.pinned_top : [];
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
    if (migrated) writeJsonAtomic(groups, { groups: list, pinned_top: prevPins });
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
  writeJsonAtomic(groups, { groups: seeded, pinned_top: prevPins });
  return seeded;
}

function saveWatchlistGroups(stateDir, groupsList) {
  const f = stateFiles(stateDir).groups;
  const existing = readJsonSafe(f, null);
  const prevPins = Array.isArray(existing?.pinned_top) ? existing.pinned_top : [];
  const clean = (Array.isArray(groupsList) ? groupsList : [])
    .map((g) => ({
      id: String(g.id || `g_${Date.now()}`).trim(),
      name: String(g.name || '自选分组').trim(),
      symbols: [...new Set((g.symbols || []).map((s) => normalizeSync(s) || s).filter(Boolean))],
    }))
    .filter((g) => g.id && g.name);
  writeJsonAtomic(f, { groups: clean, pinned_top: prevPins });
  return clean;
}

function loadWatchlistPinnedTop(stateDir) {
  const f = stateFiles(stateDir).groups;
  const existing = readJsonSafe(f, null);
  if (!Array.isArray(existing?.pinned_top)) return [];
  const wlSet = new Set(loadWatchlist(stateDir));
  const out = [];
  for (const s of existing.pinned_top) {
    const n = normalizeSync(s) || String(s || '').trim();
    if (n && wlSet.has(n) && !out.includes(n)) out.push(n);
  }
  return out;
}

function saveWatchlistPinnedTop(stateDir, symbols) {
  const f = stateFiles(stateDir).groups;
  const groups = loadWatchlistGroups(stateDir);
  const clean = [];
  for (const s of symbols || []) {
    const n = normalizeSync(s) || String(s || '').trim();
    if (n && !clean.includes(n)) clean.push(n);
  }
  writeJsonAtomic(f, { groups, pinned_top: clean });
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
  normalizeCloudSyncTarget, resolveSyncDir, getSyncDirStatus, configureSyncDir,
  loadWatchlistGroups, saveWatchlistGroups,
  loadWatchlistPinnedTop, saveWatchlistPinnedTop,
  loadAlerts, saveAlerts,
  loadAllDrawings, loadSymbolDrawings, saveSymbolDrawings,
  loadAllNotes, loadSymbolNotes, saveSymbolNotes, scanSymbolOrgNoteDates,
  loadRealHoldingsRaw, saveRealHoldingsRaw,
  importPiMarketSeedIfNeeded, loadWatchlist, saveWatchlist, loadLedger, saveLedger,
};
