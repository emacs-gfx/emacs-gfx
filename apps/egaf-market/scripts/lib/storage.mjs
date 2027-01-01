// SQLite WAL local data warehouse for `egaf-market', built on EGAF's shared
// zero-dependency `egaf-db.mjs' engine (`node:sqlite' + `_egaf_meta' + `_egaf_watermarks').
//
// Architecture:
// - Row-level clustered B-Tree `ohlcv_bars' (`WITHOUT ROWID', `PRIMARY KEY (symbol, period, adj, ts)')
//   permanently stores immutable historical candles and settled intraday/minute bars.
// - `_egaf_watermarks' tracks `(min_cursor, max_cursor, item_count, exhausted_head)' per series
//   so settled historical data is fetched at most once, delta sync fetches only missing tail bars,
//   and live stream settlement writes directly to SQLite WAL.
// - Shares the exact same `market.sqlite' schema with Emacs built-in C `sqlite-*' (`egaf-db.el')
//   for `< 0.5 ms' main-thread zero-IPC reads.

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));

async function loadEgafDbModule() {
  const candidates = [];
  if (process.env.EGAF_DB_MODULE) {
    candidates.push(path.resolve(process.env.EGAF_DB_MODULE));
  }
  // 1. Monorepo relative path (`apps/egaf-market/scripts/lib` -> `packages/egaf/scripts/egaf-db.mjs`)
  candidates.push(path.resolve(__dirname, '../../../../packages/egaf/scripts/egaf-db.mjs'));
  // 2. Installed ELPA / straight sibling package scan (`.../elpa/egaf-*/scripts/egaf-db.mjs`)
  const pkgParent = path.resolve(__dirname, '../../..');
  try {
    const entries = fs.readdirSync(pkgParent);
    for (const ent of entries.sort().reverse()) {
      if (ent === 'egaf' || ent.startsWith('egaf-')) {
        candidates.push(path.join(pkgParent, ent, 'scripts', 'egaf-db.mjs'));
      }
    }
  } catch { /* ignore */ }

  for (const cand of candidates) {
    try {
      if (fs.existsSync(cand)) {
        return await import(pathToFileURL(cand).href);
      }
    } catch { /* try next */ }
  }
  throw new Error('Cannot locate shared packages/egaf/scripts/egaf-db.mjs');
}

const {
  isSqliteAvailable,
  openEgafDb,
  closeAllEgafDbs,
  withTransaction,
  getMeta: egafGetMeta,
  putMeta: egafPutMeta,
  getWatermark,
  putWatermark,
} = await loadEgafDbModule();

const DAILY_PLUS_PERIODS = new Set(['1D', '1W', '1M', '1Q', '1Y']);
const AGG_CALENDAR_PERIODS = new Set(['1W', '1M', '1Q', '1Y']);
const MINUTE_CANDLE_PERIODS = new Set(['1m', '5m', '15m', '30m', '60m']);

export function isValidBarTsForPeriod(ts, period = '1D') {
  const s = String(ts || '');
  if (DAILY_PLUS_PERIODS.has(period)) {
    return /^\d{4}-\d{2}-\d{2}$/.test(s);
  }
  return /^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$/.test(s);
}

export function isRegularSubdailyTs(symbol = '', period = '1D', ts = '', vol = null, allowAuction = false) {
  if (DAILY_PLUS_PERIODS.has(period)) return true;
  const s = String(ts || '').trim();
  const m = s.match(/(\d{2}:\d{2})$/);
  if (!m) return true;
  const hhmm = m[1];
  const sym = String(symbol || '');
  if (/^(sh|sz|bj)\d{6}$/i.test(sym)) {
    if (allowAuction && period === '1d' && hhmm >= '09:15' && hhmm < '09:30') {
      return true;
    }
    if (!((hhmm >= '09:30' && hhmm <= '11:30') || (hhmm >= '13:00' && hhmm <= '15:00'))) {
      return false;
    }
    if (hhmm === '13:00') {
      if (MINUTE_CANDLE_PERIODS.has(period)) return false;
      if (vol === null || vol === undefined || Number(vol) <= 0) return false;
    }
    return true;
  }
  if (/^hk/i.test(sym)) {
    return (hhmm >= '09:30' && hhmm <= '12:00') || (hhmm >= '13:00' && hhmm <= '16:00');
  }
  if (
    /^yh_/i.test(sym) &&
    !sym.includes('=X') &&
    !sym.includes('=F') &&
    !/^yh_(dx-y\.nyb|\^tnx|.*-usd)$/i.test(sym)
  ) {
    return hhmm >= '09:30' && hhmm <= '16:00';
  }
  return true;
}

export function periodCalendarBucket(ts, period = '1D') {
  const s = String(ts || '').slice(0, 10);
  if (!/^\d{4}-\d{2}-\d{2}$/.test(s)) return s;
  if (period === '1Y') return s.slice(0, 4);
  if (period === '1M') return s.slice(0, 7);
  if (period === '1Q') {
    const m = Number(s.slice(5, 7)) || 1;
    return `${s.slice(0, 4)}-Q${Math.floor((m - 1) / 3) + 1}`;
  }
  if (period === '1W') {
    const [y, m, d] = s.split('-').map(Number);
    const dt = new Date(Date.UTC(y, m - 1, d));
    const dayNum = dt.getUTCDay() || 7;
    dt.setUTCDate(dt.getUTCDate() + 4 - dayNum);
    const yearStart = new Date(Date.UTC(dt.getUTCFullYear(), 0, 1));
    const weekNo = Math.ceil(((dt - yearStart) / 86400000 + 1) / 7);
    return `${dt.getUTCFullYear()}-W${String(weekNo).padStart(2, '0')}`;
  }
  return s;
}

export function canonicalBarTs(bar, period = '1D') {
  if (!bar) return '';
  const ft = String(bar.full_time || '').trim();
  const dy = String(bar.day || '').trim();
  if (DAILY_PLUS_PERIODS.has(period)) {
    const src = /^\d{4}-\d{2}-\d{2}/.test(dy) ? dy : ft;
    return src ? src.slice(0, 10) : dy;
  }
  if (/^\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}/.test(ft)) {
    return `${ft.slice(0, 10)} ${ft.slice(11, 16)}`;
  }
  if (/^\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}/.test(dy)) {
    return `${dy.slice(0, 10)} ${dy.slice(11, 16)}`;
  }
  const curYear = new Date().getFullYear();
  if (/^\d{2}-\d{2}\s+\d{2}:\d{2}/.test(dy)) {
    return `${curYear}-${dy.slice(0, 5)} ${dy.slice(6, 11)}`;
  }
  if (/^\d{2}:\d{2}/.test(dy)) {
    const today = /^\d{4}-\d{2}-\d{2}/.test(ft)
      ? ft.slice(0, 10)
      : new Date().toISOString().slice(0, 10);
    return `${today} ${dy.slice(0, 5)}`;
  }
  return ft || dy;
}

function seriesKeyOf(symbol, period, adj) {
  return `${symbol}:${period}:${adj || 'qfq'}`;
}

const MARKET_MIGRATIONS = [
  {
    version: 1,
    up(db) {
      db.exec(`
        CREATE TABLE IF NOT EXISTS kv_meta (
          key TEXT PRIMARY KEY,
          value TEXT
        );

        CREATE TABLE IF NOT EXISTS f9_cache (
          symbol TEXT PRIMARY KEY,
          updated_at INTEGER NOT NULL,
          data_json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS symbol_meta (
          symbol TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          market TEXT DEFAULT '',
          type_label TEXT DEFAULT '',
          decimals INTEGER,
          updated_at INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS ticks_cache (
          symbol TEXT NOT NULL,
          trade_date TEXT NOT NULL,
          prev_close REAL,
          updated_at INTEGER NOT NULL,
          ticks_json TEXT NOT NULL,
          PRIMARY KEY (symbol, trade_date)
        );
        CREATE INDEX IF NOT EXISTS idx_ticks_cache_updated ON ticks_cache(updated_at DESC);

        CREATE TABLE IF NOT EXISTS real_txns (
          id TEXT PRIMARY KEY,
          ts TEXT NOT NULL,
          date TEXT NOT NULL,
          symbol TEXT NOT NULL,
          name TEXT DEFAULT '',
          market TEXT DEFAULT 'CN',
          action TEXT NOT NULL,
          qty REAL DEFAULT 0,
          price REAL DEFAULT 0,
          fee REAL DEFAULT 0,
          cash_delta REAL DEFAULT 0,
          split_ratio REAL DEFAULT 1,
          note TEXT DEFAULT '',
          dedup_key TEXT UNIQUE
        );
        CREATE INDEX IF NOT EXISTS idx_real_txns_sym_date ON real_txns(symbol, date, ts);

        CREATE TABLE IF NOT EXISTS real_nav_daily (
          date TEXT PRIMARY KEY,
          total_value_cny REAL NOT NULL,
          total_cost_cny REAL NOT NULL,
          cash_cny REAL DEFAULT 0,
          realized_pnl_cny REAL DEFAULT 0,
          unrealized_pnl_cny REAL DEFAULT 0,
          nav REAL DEFAULT 1.0,
          bench_hs300 REAL,
          bench_sp500 REAL
        );

        CREATE TABLE IF NOT EXISTS alert_history (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          triggered_at TEXT NOT NULL,
          alert_id TEXT NOT NULL,
          symbol TEXT NOT NULL,
          name TEXT DEFAULT '',
          kind TEXT NOT NULL,
          rule_label TEXT DEFAULT '',
          trigger_price REAL,
          message TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_alert_hist_time ON alert_history(id DESC);
      `);
    },
  },
  {
    version: 2,
    up(db) {
      db.exec(`
        CREATE TABLE IF NOT EXISTS ohlcv_bars (
          symbol TEXT NOT NULL,
          period TEXT NOT NULL,
          adj TEXT NOT NULL,
          ts TEXT NOT NULL,
          day TEXT NOT NULL,
          open REAL NOT NULL,
          high REAL NOT NULL,
          low REAL NOT NULL,
          close REAL NOT NULL,
          volume REAL DEFAULT 0,
          amount REAL DEFAULT 0,
          avg REAL,
          turnover REAL,
          amplitude REAL,
          change_pct REAL,
          change_amt REAL,
          PRIMARY KEY (symbol, period, adj, ts)
        ) WITHOUT ROWID;
      `);

      // Automatically migrate any pre-existing JSON-blob `bars_cache` rows into
      // row-level `ohlcv_bars` + `_egaf_watermarks`, then retire `bars_cache`.
      const hasLegacy = db
        .prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'bars_cache'")
        .get();
      if (hasLegacy) {
        const legacyRows = db
          .prepare('SELECT symbol, period, adj, mode, prev_close, exhausted, updated_at, bars_json FROM bars_cache')
          .all();
        const ins = db.prepare(`
          INSERT OR REPLACE INTO ohlcv_bars
            (symbol, period, adj, ts, day, open, high, low, close, volume, amount, avg, turnover, amplitude, change_pct, change_amt)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        `);
        const wmIns = db.prepare(`
          INSERT OR REPLACE INTO _egaf_watermarks
            (scope, series_key, min_cursor, max_cursor, item_count, exhausted_head, meta_json, updated_at)
          VALUES ('ohlcv', ?, ?, ?, ?, ?, ?, ?)
        `);
        for (const r of legacyRows) {
          try {
            const arr = JSON.parse(r.bars_json);
            if (!Array.isArray(arr) || !arr.length) continue;
            let minTs = '';
            let maxTs = '';
            let cnt = 0;
            for (const b of arr) {
              const c = Number(b?.close);
              if (!Number.isFinite(c) || c <= 0) continue;
              const ts = canonicalBarTs(b, r.period);
              if (!ts) continue;
              const o = Number.isFinite(Number(b.open)) && Number(b.open) > 0 ? Number(b.open) : c;
              const h = Math.max(Number.isFinite(Number(b.high)) && Number(b.high) > 0 ? Number(b.high) : c, o, c);
              const l = Math.min(Number.isFinite(Number(b.low)) && Number(b.low) > 0 ? Number(b.low) : c, o, c);
              ins.run(
                r.symbol,
                r.period,
                r.adj || 'qfq',
                ts,
                String(b.day || ts),
                o,
                h,
                l,
                c,
                Number(b.volume) || 0,
                Number(b.amount) || 0,
                Number.isFinite(Number(b.avg)) ? Number(b.avg) : null,
                Number.isFinite(Number(b.turnover)) ? Number(b.turnover) : null,
                Number.isFinite(Number(b.amplitude)) ? Number(b.amplitude) : null,
                Number.isFinite(Number(b.change_pct)) ? Number(b.change_pct) : null,
                Number.isFinite(Number(b.change ?? b.change_amt)) ? Number(b.change ?? b.change_amt) : null
              );
              if (!minTs || ts < minTs) minTs = ts;
              if (!maxTs || ts > maxTs) maxTs = ts;
              cnt += 1;
            }
            if (cnt > 0) {
              wmIns.run(
                seriesKeyOf(r.symbol, r.period, r.adj || 'qfq'),
                minTs,
                maxTs,
                cnt,
                r.exhausted ? 1 : 0,
                JSON.stringify({
                  mode: r.mode || (r.period === '1d' || r.period === '5d' ? 'intraday' : 'candle'),
                  prev_close: Number.isFinite(Number(r.prev_close)) ? Number(r.prev_close) : null,
                }),
                Number(r.updated_at) || Date.now()
              );
            }
          } catch { /* skip malformed legacy row */ }
        }
        db.exec('DROP TABLE IF EXISTS bars_cache;');
      }

      // Copy legacy `kv_meta` entries into `_egaf_meta` for unified access
      const kvRows = db.prepare('SELECT key, value FROM kv_meta').all();
      const metaIns = db.prepare(
        'INSERT OR IGNORE INTO _egaf_meta (key, value, updated_at) VALUES (?, ?, ?)'
      );
      const now = Date.now();
      for (const kv of kvRows) {
        if (kv?.key && kv.value != null) {
          metaIns.run(String(kv.key), String(kv.value), now);
        }
      }
    },
  },
  {
    version: 3,
    up(db) {
      db.exec(`
        CREATE TABLE IF NOT EXISTS dataset_cache (
          cache_key TEXT PRIMARY KEY,
          scope TEXT NOT NULL,
          trade_date TEXT DEFAULT '',
          immutable INTEGER NOT NULL DEFAULT 0,
          updated_at INTEGER NOT NULL,
          payload_json TEXT NOT NULL
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_dataset_cache_scope ON dataset_cache(scope, updated_at DESC);
      `);
    },
  },
  {
    version: 4,
    up(db) {
      // Purge pre-v4 multi-source un-normalized OHLCV & tick rows (`手` vs `股`/`张` mix,
      // duplicate in-progress `1W/1M/1Q/1Y` bars, and 1-bar stub rows) while preserving
      // 100% of user portfolio transactions, NAV history, alerts, F9, symbol metadata,
      // and immutable announcement datasets.
      db.exec(`
        DELETE FROM ohlcv_bars;
        DELETE FROM _egaf_watermarks WHERE scope = 'ohlcv';
        DELETE FROM ticks_cache;
        DELETE FROM dataset_cache WHERE scope IN ('f5', 'f1_ticks');
        DELETE FROM _egaf_meta WHERE key IN ('last_sync_trade_date', 'last_sync_at');
        DELETE FROM kv_meta WHERE key IN ('last_sync_trade_date', 'last_sync_at');
      `);
    },
  },
  {
    version: 5,
    up(db) {
      // Purge out-of-session post-close fixed-price (`15:05..15:30') flat horizontal bars
      // and synthetic zero-volume `13:00' bridge duplicates from sub-daily series, then
      // synchronize `_egaf_watermarks' cursors and counts.
      db.exec(`
        DELETE FROM ohlcv_bars
        WHERE period IN ('1d', '5d', '1m', '5m', '15m', '30m', '60m')
          AND (
            ((symbol LIKE 'sh%' OR symbol LIKE 'sz%' OR symbol LIKE 'bj%')
             AND (substr(ts, 12, 5) < '09:30'
                  OR substr(ts, 12, 5) > '15:00'
                  OR (substr(ts, 12, 5) > '11:30' AND substr(ts, 12, 5) < '13:00')
                  OR (substr(ts, 12, 5) = '13:00'
                      AND (period IN ('1m', '5m', '15m', '30m', '60m')
                           OR COALESCE(volume, 0) <= 0))))
            OR (symbol LIKE 'hk%'
                AND (substr(ts, 12, 5) < '09:30'
                     OR substr(ts, 12, 5) > '16:00'
                     OR (substr(ts, 12, 5) > '12:00' AND substr(ts, 12, 5) < '13:00')))
            OR (symbol LIKE 'yh_%'
                AND symbol NOT LIKE '%=X'
                AND symbol NOT LIKE '%=F'
                AND (substr(ts, 12, 5) < '09:30' OR substr(ts, 12, 5) > '16:00'))
          );
      `);
      const wms = db
        .prepare("SELECT series_key FROM _egaf_watermarks WHERE scope = 'ohlcv'")
        .all();
      const aggStmt = db.prepare(
        'SELECT MIN(ts) AS min_ts, MAX(ts) AS max_ts, COUNT(*) AS cnt FROM ohlcv_bars WHERE symbol = ? AND period = ? AND adj = ?'
      );
      const updStmt = db.prepare(
        "UPDATE _egaf_watermarks SET min_cursor = ?, max_cursor = ?, item_count = ? WHERE scope = 'ohlcv' AND series_key = ?"
      );
      const delStmt = db.prepare(
        "DELETE FROM _egaf_watermarks WHERE scope = 'ohlcv' AND series_key = ?"
      );
      for (const w of wms) {
        const sk = String(w.series_key || '');
        const parts = sk.split(':');
        if (parts.length < 3) continue;
        const adj = parts.pop();
        const per = parts.pop();
        const sym = parts.join(':');
        const agg = aggStmt.get(sym, per, adj);
        const cnt = Number(agg?.cnt) || 0;
        if (cnt <= 0) {
          delStmt.run(sk);
        } else {
          updStmt.run(agg.min_ts, agg.max_ts, cnt, sk);
        }
      }
    },
  },
  {
    version: 6,
    up(db) {
      db.exec(`
        CREATE TABLE IF NOT EXISTS ai_analyses (
          cache_key TEXT PRIMARY KEY,
          scope TEXT NOT NULL,
          symbols_key TEXT NOT NULL,
          title TEXT DEFAULT '',
          trade_date TEXT NOT NULL,
          provider TEXT DEFAULT '',
          model TEXT DEFAULT '',
          reasoning TEXT DEFAULT '',
          content TEXT NOT NULL,
          meta_json TEXT DEFAULT '{}',
          updated_at INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_ai_analyses_updated ON ai_analyses(updated_at DESC);
        CREATE INDEX IF NOT EXISTS idx_ai_analyses_sym ON ai_analyses(symbols_key, updated_at DESC);
      `);
    },
  },
  {
    version: 7,
    up(db) {
      db.exec(`
        CREATE TABLE IF NOT EXISTS ai_analysis_log (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          cache_key TEXT NOT NULL,
          scope TEXT NOT NULL,
          symbols_key TEXT DEFAULT '',
          trade_date TEXT DEFAULT '',
          ref_price REAL,
          provider TEXT DEFAULT '',
          model TEXT DEFAULT '',
          title TEXT DEFAULT '',
          content TEXT NOT NULL,
          meta_json TEXT DEFAULT '{}',
          created_at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_ai_analysis_log_key
          ON ai_analysis_log(cache_key, created_at DESC);
      `);
    },
  },
  {
    version: 8,
    up(db) {
      // Heal legacy partial/timezone-misaligned US, HK & global-futures sub-daily rows
      // (including 360-bar truncated `5d' series and UTC-formatted `yh_*' minute bars)
      // while preserving all historical daily candles, holdings, notes, and AI analyses.
      db.exec(`
        DELETE FROM ohlcv_bars
         WHERE (period IN ('1d', '5d', '1m', '5m', '15m', '30m', '60m')
                AND (symbol LIKE 'yh_%' OR symbol LIKE 'hk%' OR symbol LIKE 'hf_%'))
            OR period = '5d';
        DELETE FROM _egaf_watermarks
         WHERE scope = 'ohlcv'
           AND ((series_key LIKE 'yh_%' OR series_key LIKE 'hk%' OR series_key LIKE 'hf_%')
                AND (series_key LIKE '%:1d:%'
                     OR series_key LIKE '%:5d:%'
                     OR series_key LIKE '%:1m:%'
                     OR series_key LIKE '%:5m:%'
                     OR series_key LIKE '%:15m:%'
                     OR series_key LIKE '%:30m:%'
                     OR series_key LIKE '%:60m:%'))
            OR (scope = 'ohlcv' AND series_key LIKE '%:5d:%');
        DELETE FROM ticks_cache WHERE symbol LIKE 'yh_%';
      `);
      try {
        db.exec("DELETE FROM dataset_cache WHERE cache_key LIKE 'f5:yh_%' OR cache_key LIKE 'f1:yh_%';");
      } catch { /* dataset_cache created in v5 */ }
    },
  },
  {
    version: 9,
    up(db) {
      db.exec("DELETE FROM ticks_cache WHERE symbol LIKE 'yh_%';");
      try {
        db.exec("DELETE FROM dataset_cache WHERE cache_key LIKE 'f5:yh_%' OR cache_key LIKE 'f1:yh_%';");
      } catch { /* optional */ }
    },
  },
  {
    version: 10,
    up(db) {
      // Purge any `1d` / `5d` intraday series poisoned by legacy 5m/15m
      // `mode:"candle"` fallback writes or multi-day `MM-DD HH:MM` labels stored
      // under `period = '1d'`, leaving all candle periods and clean intraday untouched.
      const badWms = db
        .prepare(
          `SELECT series_key FROM _egaf_watermarks
            WHERE scope = 'ohlcv'
              AND (series_key GLOB '*:1d:*' OR series_key GLOB '*:5d:*')
              AND meta_json LIKE '%"mode":"candle"%'`
        )
        .all();
      const bad1dSyms = db
        .prepare(
          `SELECT DISTINCT symbol, period, adj FROM ohlcv_bars
            WHERE period = '1d' AND length(day) > 5`
        )
        .all();
      const delBars = db.prepare(
        'DELETE FROM ohlcv_bars WHERE symbol = ? AND period = ? AND adj = ?'
      );
      const delWm = db.prepare(
        "DELETE FROM _egaf_watermarks WHERE scope = 'ohlcv' AND series_key = ?"
      );
      for (const w of badWms) {
        const sk = String(w.series_key || '');
        const parts = sk.split(':');
        if (parts.length >= 3) {
          const adj = parts.pop();
          const per = parts.pop();
          const sym = parts.join(':');
          delBars.run(sym, per, adj);
          delWm.run(sk);
        }
      }
      for (const r of bad1dSyms) {
        delBars.run(r.symbol, r.period, r.adj);
        delWm.run(`${r.symbol}:${r.period}:${r.adj}`);
      }
    },
  },
  {
    version: 11,
    up(db) {
      // Heal false `exhausted_head = 1' watermarks written by legacy single-page
      // 640/1023-bar upstream caps (e.g. `sh000001' stuck at `2023-07-14') while
      // preserving 100% of stored OHLCV rows, holdings, notes, and F9 datasets.
      db.exec(`
        UPDATE _egaf_watermarks
           SET exhausted_head = 0
         WHERE scope = 'ohlcv'
           AND exhausted_head = 1
           AND (
             (series_key GLOB '*:1D:*' AND item_count <= 1300)
             OR (series_key GLOB '*:1W:*' AND item_count <= 1100)
             OR (series_key GLOB '*:1M:*' AND item_count <= 650)
           );
      `);
    },
  },
  {
    version: 12,
    up(db) {
      try {
        db.exec(`
          CREATE INDEX IF NOT EXISTS idx_dataset_cache_scope_ts
            ON dataset_cache(scope, updated_at);
        `);
      } catch { /* optional if dataset_cache omitted in partial test DB */ }
    },
  },
];

export function cnSessionInfo(nowMs = Date.now()) {
  const d = new Date(nowMs);
  const shFmt = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Asia/Shanghai',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    hour12: false,
  });
  const parts = Object.fromEntries(shFmt.formatToParts(d).map((p) => [p.type, p.value]));
  const ymd = `${parts.year}-${parts.month}-${parts.day}`;
  const hh = Number(parts.hour || 0) % 24;
  const mm = Number(parts.minute || 0);
  const hhmm = hh * 100 + mm;
  const shDate = new Date(`${ymd}T12:00:00+08:00`);
  const dow = shDate.getUTCDay();
  const isWeekend = dow === 0 || dow === 6;
  const isPostClose = isWeekend || hhmm >= 1508 || hhmm < 915;
  return { ymd, hhmm, dow, isWeekend, isPostClose };
}

export function latestCnTradeDateYmd(nowMs = Date.now()) {
  const info = cnSessionInfo(nowMs);
  let backDays = 0;
  if (info.dow === 6) backDays = 1;
  else if (info.dow === 0) backDays = 2;
  else if (info.hhmm < 915) backDays = info.dow === 1 ? 3 : 1;
  if (backDays === 0) return info.ymd;
  const base = new Date(`${info.ymd}T12:00:00+08:00`);
  base.setUTCDate(base.getUTCDate() - backDays);
  return cnSessionInfo(base.getTime()).ymd;
}

export function isLatestCnSessionSettled(tradeDate = '', updatedAtMs = 0, nowMs = Date.now()) {
  const nowInfo = cnSessionInfo(nowMs);
  if (!nowInfo.isPostClose) return false;
  const expectedTd = latestCnTradeDateYmd(nowMs);
  const td = String(tradeDate || '').slice(0, 10);
  if (!td || td !== expectedTd) return false;
  if (updatedAtMs > 0) {
    const updInfo = cnSessionInfo(updatedAtMs);
    return updInfo.ymd > td || (updInfo.ymd === td && updInfo.hhmm >= 1502);
  }
  return true;
}

export function isCnPostCloseSettled(tradeDate = '', updatedAtMs = 0) {
  const nowInfo = cnSessionInfo();
  const td = tradeDate ? String(tradeDate).slice(0, 10) : '';
  // Weekday statutory holiday detection (e.g. Jan 1 New Year, Spring Festival,
  // National Day): if an exchange snapshot fetched TODAY after 09:25 CST still
  // reports `td < nowInfo.ymd`, today is a closed exchange holiday and `td` is
  // 100% settled for the entire day.
  if (!nowInfo.isPostClose) {
    if (td && td < nowInfo.ymd && updatedAtMs > 0) {
      const updInfo = cnSessionInfo(updatedAtMs);
      if (updInfo.ymd === nowInfo.ymd && updInfo.hhmm >= 925 && nowInfo.hhmm >= 925) {
        return true;
      }
    }
    return false;
  }
  if (!td) return true;
  if (td < nowInfo.ymd) {
    if (updatedAtMs > 0) {
      const updInfo = cnSessionInfo(updatedAtMs);
      return updInfo.ymd > td || (updInfo.ymd === td && updInfo.hhmm >= 1502);
    }
    return true;
  }
  if (td === nowInfo.ymd && nowInfo.hhmm >= 1508) {
    if (updatedAtMs > 0) {
      const updInfo = cnSessionInfo(updatedAtMs);
      return updInfo.ymd === td && updInfo.hhmm >= 1502;
    }
    return true;
  }
  return false;
}

export function marketDbPath(stateDir) {
  return path.join(path.resolve(stateDir), 'market.sqlite');
}

export function openMarketDb(stateDir) {
  if (!isSqliteAvailable() || !stateDir) return null;
  return openEgafDb(marketDbPath(stateDir), { migrations: MARKET_MIGRATIONS });
}

export function closeAllDbs() {
  closeAllEgafDbs();
}

export function getMeta(stateDir, key) {
  const db = openMarketDb(stateDir);
  if (!db) return null;
  const val = egafGetMeta(db, key, null);
  if (val !== null && val !== undefined) return String(val);
  try {
    const row = db.prepare('SELECT value FROM kv_meta WHERE key = ?').get(key);
    return row ? row.value : null;
  } catch {
    return null;
  }
}

export function setMeta(stateDir, key, value) {
  const db = openMarketDb(stateDir);
  if (!db) return;
  const str = String(value);
  egafPutMeta(db, key, str);
  try {
    db.prepare('INSERT OR REPLACE INTO kv_meta (key, value) VALUES (?, ?)').run(key, str);
  } catch { /* optional compat mirror */ }
}

// ------------------------------------------------------------------ Symbol Metadata

export function loadAllSymbolMeta(stateDir) {
  const db = openMarketDb(stateDir);
  if (!db) return [];
  try {
    return db
      .prepare('SELECT symbol, name, market, type_label, decimals, updated_at FROM symbol_meta')
      .all();
  } catch {
    return [];
  }
}

export function upsertSymbolMeta(stateDir, item) {
  const db = openMarketDb(stateDir);
  if (!db || !item?.symbol || !item?.name) return;
  try {
    db.prepare(
      `INSERT OR REPLACE INTO symbol_meta (symbol, name, market, type_label, decimals, updated_at)
       VALUES (?, ?, ?, ?, ?, ?)`
    ).run(
      String(item.symbol),
      String(item.name),
      String(item.market || ''),
      String(item.type_label || ''),
      Number.isInteger(item.decimals) ? item.decimals : null,
      Date.now()
    );
  } catch { /* non-fatal */ }
}

// ------------------------------------------------------------------ Row-Level Permanent Incremental OHLCV Engine

export function getSeriesWatermark(stateDir, symbol, period, adj = 'qfq') {
  const db = openMarketDb(stateDir);
  if (!db || !symbol || !period) return null;
  return getWatermark(db, 'ohlcv', seriesKeyOf(symbol, period, adj));
}

function rowToBar(row, period) {
  const b = {
    day: row.day || row.ts,
    full_time: row.ts,
    open: Number(row.open),
    high: Number(row.high),
    low: Number(row.low),
    close: Number(row.close),
    volume: Number(row.volume) || 0,
    amount: Number(row.amount) || 0,
  };
  if (row.avg != null) b.avg = Number(row.avg);
  if (row.turnover != null) b.turnover = Number(row.turnover);
  if (row.amplitude != null) b.amplitude = Number(row.amplitude);
  if (row.change_pct != null) b.change_pct = Number(row.change_pct);
  if (row.change_amt != null) b.change = Number(row.change_amt);
  if (DAILY_PLUS_PERIODS.has(period)) {
    b.day = String(row.ts).slice(0, 10);
  } else if (period === '1d' && /^\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}/.test(String(row.ts || ''))) {
    b.day = String(row.ts).slice(11, 16);
  }
  return b;
}

export function queryOhlcvBars(
  stateDir,
  symbol,
  period,
  adj = 'qfq',
  { limit = 450, sinceTs = '', untilTs = '', includeAuction = false } = {}
) {
  const db = openMarketDb(stateDir);
  if (!db || !symbol || !period) {
    return { bars: [], watermark: null, mode: 'candle', prev_close: null, exhausted_head: false, updated_at: 0 };
  }
  const isIntraPeriod = period === '1d' || period === '5d';
  const effAdj = adj || 'qfq';
  const wm = getWatermark(db, 'ohlcv', seriesKeyOf(symbol, period, effAdj));
  if (isIntraPeriod && wm?.meta?.mode === 'candle') {
    return { bars: [], watermark: null, mode: 'intraday', prev_close: null, exhausted_head: false, updated_at: 0 };
  }
  const lim = Math.max(1, Math.min(20000, Number(limit) || 450));
  let rows;
  if (sinceTs && untilTs) {
    rows = db
      .prepare(
        `SELECT ts, day, open, high, low, close, volume, amount, avg, turnover, amplitude, change_pct, change_amt
         FROM ohlcv_bars
         WHERE symbol = ? AND period = ? AND adj = ? AND ts >= ? AND ts <= ?
         ORDER BY ts DESC LIMIT ?`
      )
      .all(symbol, period, effAdj, String(sinceTs), String(untilTs), lim);
  } else if (sinceTs) {
    rows = db
      .prepare(
        `SELECT ts, day, open, high, low, close, volume, amount, avg, turnover, amplitude, change_pct, change_amt
         FROM ohlcv_bars
         WHERE symbol = ? AND period = ? AND adj = ? AND ts >= ?
         ORDER BY ts DESC LIMIT ?`
      )
      .all(symbol, period, effAdj, String(sinceTs), lim);
  } else {
    rows = db
      .prepare(
        `SELECT ts, day, open, high, low, close, volume, amount, avg, turnover, amplitude, change_pct, change_amt
         FROM ohlcv_bars
         WHERE symbol = ? AND period = ? AND adj = ?
         ORDER BY ts DESC LIMIT ?`
      )
      .all(symbol, period, effAdj, lim);
  }
  rows.reverse();
  if (!DAILY_PLUS_PERIODS.has(period) && rows.length > 0) {
    rows = rows.filter((r) => isRegularSubdailyTs(symbol, period, r.ts, r.volume, Boolean(includeAuction)));
  }

  // For single-day intraday (`1d'), isolate strictly to the latest stored trading date
  if (period === '1d' && rows.length > 0) {
    const latestDate = String(rows[rows.length - 1].ts || '').slice(0, 10);
    if (/^\d{4}-\d{2}-\d{2}$/.test(latestDate)) {
      rows = rows.filter((r) => String(r.ts || '').startsWith(latestDate));
    }
  }

  const bars = rows.map((r) => rowToBar(r, period));
  const mode = isIntraPeriod ? 'intraday' : 'candle';
  const prevClose = Number.isFinite(Number(wm?.meta?.prev_close)) ? Number(wm.meta.prev_close) : null;
  return {
    bars,
    watermark: wm,
    mode,
    prev_close: prevClose,
    exhausted_head: Boolean(wm?.exhausted_head),
    updated_at: Number(wm?.updated_at) || 0,
  };
}

export function upsertOhlcvBars(
  stateDir,
  symbol,
  period,
  adj = 'qfq',
  bars = [],
  { mode, prev_close, exhausted_head, allow_partial_drift_abort = false, replace_all = false } = {}
) {
  const db = openMarketDb(stateDir);
  if (!db || !symbol || !period || !Array.isArray(bars) || !bars.length) {
    return { written: 0, drift_need_full_refresh: false, watermark: null };
  }
  const effAdj = adj || 'qfq';
  const effMode = period === '1d' || period === '5d' ? 'intraday' : 'candle';
  const skey = seriesKeyOf(symbol, period, effAdj);

  const rawNormalized = [];
  for (const b of bars) {
    const c = Number(b?.close);
    if (!Number.isFinite(c) || c <= 0) continue;
    const ts = canonicalBarTs(b, period);
    if (!ts || !isValidBarTsForPeriod(ts, period)) continue;
    if (!isRegularSubdailyTs(symbol, period, ts, b.volume, period === '1d')) continue;
    const o = Number.isFinite(Number(b.open)) && Number(b.open) > 0 ? Number(b.open) : c;
    const h = Math.max(Number.isFinite(Number(b.high)) && Number(b.high) > 0 ? Number(b.high) : c, o, c);
    const l = Math.min(Number.isFinite(Number(b.low)) && Number(b.low) > 0 ? Number(b.low) : c, o, c);
    rawNormalized.push({
      ts,
      day: DAILY_PLUS_PERIODS.has(period)
        ? ts.slice(0, 10)
        : period === '1d'
          ? ts.slice(11, 16)
          : String(b.day || ts),
      open: o,
      high: h,
      low: l,
      close: c,
      volume: Number(b.volume) || 0,
      amount: Number(b.amount) || 0,
      avg: Number.isFinite(Number(b.avg)) ? Number(b.avg) : null,
      turnover: Number.isFinite(Number(b.turnover)) ? Number(b.turnover) : null,
      amplitude: Number.isFinite(Number(b.amplitude)) ? Number(b.amplitude) : null,
      change_pct: Number.isFinite(Number(b.change_pct)) ? Number(b.change_pct) : null,
      change_amt: Number.isFinite(Number(b.change ?? b.change_amt)) ? Number(b.change ?? b.change_amt) : null,
    });
  }
  let normalized = rawNormalized;
  if (AGG_CALENDAR_PERIODS.has(period) && rawNormalized.length > 1) {
    const byBucket = new Map();
    for (const r of rawNormalized) {
      const bkt = periodCalendarBucket(r.ts, period);
      const prev = byBucket.get(bkt);
      if (!prev || r.ts >= prev.ts) byBucket.set(bkt, r);
    }
    normalized = [...byBucket.values()].sort((a, b) => (a.ts < b.ts ? -1 : a.ts > b.ts ? 1 : 0));
  }
  if (!normalized.length) {
    return { written: 0, drift_need_full_refresh: false, watermark: null };
  }

  return withTransaction(db, () => {
    let shouldResetSeries = Boolean(replace_all);

    // Detect `qfq'/`hfq' price adjustment shift OR multi-provider volume scale drift
    // on finalized historical overlapping bars (`i < normalized.length - 1`).
    if (!shouldResetSeries && effMode === 'candle' && normalized.length >= 2) {
      const probeStmt = db.prepare(
        'SELECT close, volume FROM ohlcv_bars WHERE symbol = ? AND period = ? AND adj = ? AND ts = ?'
      );
      const checkAdjClose = effAdj === 'qfq' || effAdj === 'hfq';
      const checkEnd = Math.max(1, normalized.length - 1);
      const step = Math.max(1, Math.floor(checkEnd / 4));
      for (let i = 0; i < checkEnd; i += step) {
        const nb = normalized[i];
        const existing = probeStmt.get(symbol, period, effAdj, nb.ts);
        if (!existing) continue;
        const oc = Number(existing.close);
        const ov = Number(existing.volume);
        const priceDrift = checkAdjClose && oc > 0 && Math.abs(nb.close - oc) / nb.close > 0.0015;
        const volDrift = ov > 0 && nb.volume > 0 && (nb.volume / ov > 6.0 || ov / nb.volume > 6.0);
        if (priceDrift || volDrift) {
          if (allow_partial_drift_abort && normalized.length < 100) {
            return { written: 0, drift_need_full_refresh: true, watermark: getWatermark(db, 'ohlcv', skey) };
          }
          shouldResetSeries = true;
          break;
        }
      }
    }

    if (shouldResetSeries) {
      db.prepare('DELETE FROM ohlcv_bars WHERE symbol = ? AND period = ? AND adj = ?').run(
        symbol,
        period,
        effAdj
      );
    } else if (AGG_CALENDAR_PERIODS.has(period)) {
      // Remove superseded in-progress bars from the same calendar week/month/quarter/year
      // (e.g. Friday `2026-12-25` superseded by Monday `2026-12-28` on `1M`/`1Q`/`1Y`).
      const minIncomingYear = normalized[0].ts.slice(0, 4);
      const existingCandidates = db
        .prepare(
          'SELECT ts FROM ohlcv_bars WHERE symbol = ? AND period = ? AND adj = ? AND ts >= ?'
        )
        .all(symbol, period, effAdj, `${minIncomingYear}-01-01`);
      if (existingCandidates.length) {
        const incomingByBucket = new Map(
          normalized.map((r) => [periodCalendarBucket(r.ts, period), r.ts])
        );
        const delStmt = db.prepare(
          'DELETE FROM ohlcv_bars WHERE symbol = ? AND period = ? AND adj = ? AND ts = ?'
        );
        for (const row of existingCandidates) {
          const bkt = periodCalendarBucket(row.ts, period);
          const targetTs = incomingByBucket.get(bkt);
          if (targetTs && targetTs !== row.ts) {
            delStmt.run(symbol, period, effAdj, row.ts);
          }
        }
      }
    }

    // Keep ephemeral `1d` / `5d` intraday bounded to recent sessions while keeping all candle periods permanent!
    if (period === '1d') {
      const latestYmd = normalized[normalized.length - 1].ts.slice(0, 10);
      if (/^\d{4}-\d{2}-\d{2}$/.test(latestYmd)) {
        db.prepare(
          "DELETE FROM ohlcv_bars WHERE symbol = ? AND period = '1d' AND adj = ? AND ts < ?"
        ).run(symbol, effAdj, `${latestYmd} 00:00`);
      }
    } else if (period === '5d') {
      const cutoffYmd = new Date(Date.now() - 12 * 86400000).toISOString().slice(0, 10);
      db.prepare(
        "DELETE FROM ohlcv_bars WHERE symbol = ? AND period = '5d' AND adj = ? AND ts < ?"
      ).run(symbol, effAdj, `${cutoffYmd} 00:00`);
    }

    const ins = db.prepare(`
      INSERT OR REPLACE INTO ohlcv_bars
        (symbol, period, adj, ts, day, open, high, low, close, volume, amount, avg, turnover, amplitude, change_pct, change_amt)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `);
    for (const r of normalized) {
      ins.run(
        symbol,
        period,
        effAdj,
        r.ts,
        r.day,
        r.open,
        r.high,
        r.low,
        r.close,
        r.volume,
        r.amount,
        r.avg,
        r.turnover,
        r.amplitude,
        r.change_pct,
        r.change_amt
      );
    }

    const agg = db
      .prepare(
        'SELECT MIN(ts) AS min_ts, MAX(ts) AS max_ts, COUNT(*) AS cnt FROM ohlcv_bars WHERE symbol = ? AND period = ? AND adj = ?'
      )
      .get(symbol, period, effAdj);
    const prevWm = getWatermark(db, 'ohlcv', skey);
    const nextExhausted =
      shouldResetSeries
        ? Boolean(exhausted_head)
        : exhausted_head !== undefined
          ? Boolean(exhausted_head || prevWm?.exhausted_head)
          : Boolean(prevWm?.exhausted_head);
    const nextPrevClose =
      Number.isFinite(Number(prev_close)) && Number(prev_close) > 0
        ? Number(prev_close)
        : (prevWm?.meta?.prev_close ?? null);

    const wm = putWatermark(db, 'ohlcv', skey, {
      min_cursor: agg?.min_ts || normalized[0].ts,
      max_cursor: agg?.max_ts || normalized[normalized.length - 1].ts,
      item_count: Number(agg?.cnt) || normalized.length,
      exhausted_head: nextExhausted,
      meta: {
        mode: effMode,
        prev_close: nextPrevClose,
      },
    });
    return {
      written: normalized.length,
      drift_need_full_refresh: false,
      drift_reset: shouldResetSeries,
      watermark: wm,
    };
  });
}

export function mergeBarSeries(existingBars, incomingBars, { mode = 'candle', period = '1D', adj = 'qfq' } = {}) {
  if (!Array.isArray(incomingBars) || !incomingBars.length) {
    return Array.isArray(existingBars) ? existingBars : [];
  }
  if (!Array.isArray(existingBars) || !existingBars.length || mode === 'intraday') {
    return incomingBars.slice();
  }
  const useBucketKey = AGG_CALENDAR_PERIODS.has(period);
  const keyFn = (b) => {
    const ts = canonicalBarTs(b, period);
    return ts ? (useBucketKey ? periodCalendarBucket(ts, period) : ts) : '';
  };
  const oldMap = new Map();
  for (const b of existingBars) {
    const k = keyFn(b);
    if (k) oldMap.set(k, b);
  }
  const checkEnd = Math.max(0, incomingBars.length - 2);
  for (let i = 0; i < checkEnd; i++) {
    const nb = incomingBars[i];
    const ob = oldMap.get(keyFn(nb));
    if (!ob) continue;
    const nc = Number(nb.close);
    const oc = Number(ob.close);
    const nv = Number(nb.volume) || 0;
    const ov = Number(ob.volume) || 0;
    const priceDrift = (adj === 'qfq' || adj === 'hfq') && nc > 0 && oc > 0 && Math.abs(nc - oc) / nc > 0.0015;
    const volDrift = nv > 0 && ov > 0 && (nv / ov > 6.0 || ov / nv > 6.0);
    if (priceDrift || volDrift) {
      return incomingBars.slice();
    }
  }
  for (const nb of incomingBars) {
    const k = keyFn(nb);
    if (k) oldMap.set(k, nb);
  }
  return [...oldMap.values()].sort((a, b) => {
    const ka = canonicalBarTs(a, period);
    const kb = canonicalBarTs(b, period);
    return ka < kb ? -1 : ka > kb ? 1 : 0;
  });
}

// Compat wrappers delegating directly to row-level `ohlcv_bars`
export function getCachedBars(stateDir, symbol, period, adj, maxAgeMs = 0, limit = 500) {
  const res = queryOhlcvBars(stateDir, symbol, period, adj, { limit });
  if (!res.bars.length) return null;
  if (maxAgeMs > 0 && res.updated_at > 0 && Date.now() - res.updated_at > maxAgeMs) {
    return null;
  }
  return {
    mode: res.mode,
    prev_close: res.prev_close,
    exhausted: res.exhausted_head,
    updated_at: res.updated_at,
    watermark: res.watermark,
    bars: res.bars,
  };
}

export function putCachedBars(stateDir, symbol, period, adj, { mode, prev_close, exhausted, bars }) {
  upsertOhlcvBars(stateDir, symbol, period, adj, bars, {
    mode,
    prev_close,
    exhausted_head: exhausted,
  });
}

// ------------------------------------------------------------------ Full-Day Ticks & F9 Cache

export function getCachedTicks(stateDir, symbol, tradeDate = '', maxAgeMs = 0) {
  const db = openMarketDb(stateDir);
  if (!db || !symbol) return null;
  try {
    const row = tradeDate
      ? db
          .prepare('SELECT trade_date, prev_close, updated_at, ticks_json FROM ticks_cache WHERE symbol = ? AND trade_date = ?')
          .get(symbol, tradeDate)
      : db
          .prepare('SELECT trade_date, prev_close, updated_at, ticks_json FROM ticks_cache WHERE symbol = ? ORDER BY trade_date DESC LIMIT 1')
          .get(symbol);
    if (!row) return null;
    if (maxAgeMs > 0 && Date.now() - Number(row.updated_at) > maxAgeMs) return null;
    const ticks = JSON.parse(row.ticks_json);
    if (!Array.isArray(ticks) || !ticks.length) return null;
    return {
      trade_date: row.trade_date,
      prev_close: row.prev_close ?? null,
      updated_at: Number(row.updated_at),
      ticks,
    };
  } catch {
    return null;
  }
}

export function putCachedTicks(stateDir, symbol, tradeDate, prevClose, ticks) {
  const db = openMarketDb(stateDir);
  if (!db || !symbol || !tradeDate || !Array.isArray(ticks) || !ticks.length) return;
  try {
    db.prepare(
      `INSERT OR REPLACE INTO ticks_cache (symbol, trade_date, prev_close, updated_at, ticks_json)
       VALUES (?, ?, ?, ?, ?)`
    ).run(
      String(symbol),
      String(tradeDate).slice(0, 10),
      Number.isFinite(prevClose) ? prevClose : null,
      Date.now(),
      JSON.stringify(ticks)
    );
    const cutoff = Date.now() - 14 * 86400000;
    db.prepare('DELETE FROM ticks_cache WHERE updated_at < ?').run(cutoff);
  } catch { /* non-fatal */ }
}

export function getCachedF9(stateDir, symbol, maxAgeMs = 6 * 3600 * 1000) {
  const db = openMarketDb(stateDir);
  if (!db) return null;
  try {
    const row = db.prepare('SELECT updated_at, data_json FROM f9_cache WHERE symbol = ?').get(symbol);
    if (!row) return null;
    if (maxAgeMs > 0 && Date.now() - Number(row.updated_at) > maxAgeMs) return null;
    return JSON.parse(row.data_json);
  } catch {
    return null;
  }
}

export function putCachedF9(stateDir, symbol, payload) {
  const db = openMarketDb(stateDir);
  if (!db || !payload) return;
  try {
    db.prepare('INSERT OR REPLACE INTO f9_cache (symbol, updated_at, data_json) VALUES (?, ?, ?)').run(
      symbol,
      Date.now(),
      JSON.stringify(payload)
    );
  } catch { /* non-fatal */ }
}

export function getCachedDataset(stateDir, cacheKey, { maxAgeMs = 0 } = {}) {
  const db = openMarketDb(stateDir);
  if (!db || !cacheKey) return null;
  try {
    const row = db
      .prepare(
        'SELECT trade_date, immutable, updated_at, payload_json FROM dataset_cache WHERE cache_key = ?'
      )
      .get(String(cacheKey));
    if (!row || !row.payload_json) return null;
    const immutable = Number(row.immutable) === 1;
    const updatedAt = Number(row.updated_at) || 0;
    if (!immutable && maxAgeMs > 0 && Date.now() - updatedAt > maxAgeMs) {
      return null;
    }
    const payload = JSON.parse(row.payload_json);
    if (payload === null || payload === undefined) return null;
    return {
      payload,
      trade_date: row.trade_date || '',
      immutable,
      updated_at: updatedAt,
    };
  } catch {
    return null;
  }
}

export function putCachedDataset(
  stateDir,
  cacheKey,
  payload,
  { scope = 'general', tradeDate = '', immutable = false } = {}
) {
  const db = openMarketDb(stateDir);
  if (!db || !cacheKey || payload === null || payload === undefined) return;
  try {
    db.prepare(
      `INSERT OR REPLACE INTO dataset_cache
         (cache_key, scope, trade_date, immutable, updated_at, payload_json)
       VALUES (?, ?, ?, ?, ?, ?)`
    ).run(
      String(cacheKey),
      String(scope || 'general'),
      String(tradeDate || '').slice(0, 10),
      immutable ? 1 : 0,
      Date.now(),
      JSON.stringify(payload)
    );
  } catch { /* non-fatal */ }
}

// ------------------------------------------------------------------ Transaction-Driven Real Portfolio

export function listRealTxns(stateDir) {
  const db = openMarketDb(stateDir);
  if (!db) return [];
  return db
    .prepare('SELECT id, ts, date, symbol, name, market, action, qty, price, fee, cash_delta, split_ratio, note, dedup_key FROM real_txns ORDER BY date ASC, ts ASC, id ASC')
    .all();
}

export function insertRealTxn(stateDir, txn) {
  const db = openMarketDb(stateDir);
  if (!db) return { inserted: false };
  const id = txn.id || `TXN-${Date.now()}-${Math.random().toString(16).slice(2, 7)}`;
  const date = String(txn.date || new Date().toISOString().slice(0, 10)).slice(0, 10);
  const ts = String(txn.ts || `${date} 15:00:00`);
  const stmt = db.prepare(
    `INSERT OR IGNORE INTO real_txns
     (id, ts, date, symbol, name, market, action, qty, price, fee, cash_delta, split_ratio, note, dedup_key)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
  );
  const res = stmt.run(
    id,
    ts,
    date,
    String(txn.symbol || ''),
    String(txn.name || ''),
    String(txn.market || 'CN'),
    String(txn.action || 'buy'),
    Number(txn.qty || 0),
    Number(txn.price || 0),
    Number(txn.fee || 0),
    Number(txn.cash_delta || 0),
    Number(txn.split_ratio || 1),
    String(txn.note || ''),
    txn.dedup_key ? String(txn.dedup_key) : null
  );
  return { inserted: (res?.changes ?? 0) > 0, id };
}

export function deleteRealTxn(stateDir, id) {
  const db = openMarketDb(stateDir);
  if (!db) return false;
  const res = db.prepare('DELETE FROM real_txns WHERE id = ?').run(String(id));
  return (res?.changes ?? 0) > 0;
}

export function deleteRealTxnsBySymbol(stateDir, symbol) {
  const db = openMarketDb(stateDir);
  if (!db) return 0;
  const res = db.prepare('DELETE FROM real_txns WHERE symbol = ?').run(String(symbol));
  return res?.changes ?? 0;
}

export function clearAllRealTxns(stateDir) {
  const db = openMarketDb(stateDir);
  if (!db) return;
  db.prepare('DELETE FROM real_txns').run();
}

export function listExistingDedupKeys(stateDir) {
  const db = openMarketDb(stateDir);
  if (!db) return new Set();
  const rows = db.prepare('SELECT dedup_key FROM real_txns WHERE dedup_key IS NOT NULL').all();
  return new Set(rows.map((r) => String(r.dedup_key)));
}

export function migrateLegacyRealHoldingsIfNeeded(stateDir, legacyItems) {
  const db = openMarketDb(stateDir);
  if (!db) return;
  if (getMeta(stateDir, 'migrated_real_holdings_v1') === '1') return;
  const existingCount = db.prepare('SELECT COUNT(*) AS c FROM real_txns').get()?.c ?? 0;
  if (existingCount === 0 && Array.isArray(legacyItems) && legacyItems.length > 0) {
    const today = new Date().toISOString().slice(0, 10);
    for (let i = 0; i < legacyItems.length; i++) {
      const it = legacyItems[i];
      if (!it?.symbol || !(Number(it.qty) > 0)) continue;
      insertRealTxn(stateDir, {
        id: `INIT-${it.symbol}-${i}`,
        date: today,
        ts: `${today} 09:30:00`,
        symbol: it.symbol,
        name: it.name || '',
        market: it.market || 'CN',
        action: 'init',
        qty: Number(it.qty),
        price: Number(it.cost || 0),
        fee: 0,
        cash_delta: 0,
        split_ratio: 1,
        note: it.note || '期初迁移持仓',
        dedup_key: `init:${it.symbol}:${i}`,
      });
    }
  }
  setMeta(stateDir, 'migrated_real_holdings_v1', '1');
}

export function upsertDailyNav(stateDir, row) {
  const db = openMarketDb(stateDir);
  if (!db || !row?.date) return;
  db.prepare(
    `INSERT OR REPLACE INTO real_nav_daily
     (date, total_value_cny, total_cost_cny, cash_cny, realized_pnl_cny, unrealized_pnl_cny, nav, bench_hs300, bench_sp500)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`
  ).run(
    String(row.date).slice(0, 10),
    Number(row.total_value_cny || 0),
    Number(row.total_cost_cny || 0),
    Number(row.cash_cny || 0),
    Number(row.realized_pnl_cny || 0),
    Number(row.unrealized_pnl_cny || 0),
    Number(row.nav || 1.0),
    Number.isFinite(row.bench_hs300) ? row.bench_hs300 : null,
    Number.isFinite(row.bench_sp500) ? row.bench_sp500 : null
  );
}

export function listDailyNav(stateDir, limit = 180) {
  const db = openMarketDb(stateDir);
  if (!db) return [];
  const rows = db
    .prepare('SELECT * FROM real_nav_daily ORDER BY date DESC LIMIT ?')
    .all(Math.max(1, Number(limit) || 180));
  return rows.reverse();
}

// ------------------------------------------------------------------ Alert Trigger History

export function appendAlertHistory(stateDir, entry) {
  const db = openMarketDb(stateDir);
  if (!db || !entry) return;
  db.prepare(
    `INSERT INTO alert_history (triggered_at, alert_id, symbol, name, kind, rule_label, trigger_price, message)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?)`
  ).run(
    String(entry.triggered_at || new Date().toISOString().slice(0, 19).replace('T', ' ')),
    String(entry.alert_id || ''),
    String(entry.symbol || ''),
    String(entry.name || ''),
    String(entry.kind || 'price'),
    String(entry.rule_label || ''),
    Number.isFinite(entry.trigger_price) ? entry.trigger_price : null,
    String(entry.message || '')
  );
}

export function listAlertHistory(stateDir, limit = 80) {
  const db = openMarketDb(stateDir);
  if (!db) return [];
  return db
    .prepare('SELECT id, triggered_at, alert_id, symbol, name, kind, rule_label, trigger_price, message FROM alert_history ORDER BY id DESC LIMIT ?')
    .all(Math.max(1, Number(limit) || 80));
}

export function clearAlertHistory(stateDir) {
  const db = openMarketDb(stateDir);
  if (!db) return;
  db.prepare('DELETE FROM alert_history').run();
}

// ------------------------------------------------------------------ Diagnostics & Maintenance

export function getDbStats(stateDir) {
  const db = openMarketDb(stateDir);
  if (!db) {
    return {
      available: false, path: '', size_kb: 0, bars_entries: 0, ohlcv_rows: 0,
      cached_symbols: 0, daily_bars_total: 0, coverage_from: '', coverage_to: '',
      ticks_entries: 0, symbol_meta_entries: 0, f9_entries: 0,
      dataset_entries: 0, immutable_entries: 0, real_txns: 0,
      alert_history: 0, last_sync_date: '', last_sync_at: '',
    };
  }
  const dbPath = marketDbPath(stateDir);
  let sizeBytes = 0;
  try { sizeBytes = fs.statSync(dbPath).size; } catch { /* ignore */ }
  try { sizeBytes += fs.statSync(`${dbPath}-wal`).size; } catch { /* ignore */ }

  const wms = db
    .prepare(
      "SELECT series_key, min_cursor, max_cursor, item_count FROM _egaf_watermarks WHERE scope = 'ohlcv' AND item_count > 0"
    )
    .all();
  let seriesCnt = wms.length;
  let totalRows = 0;
  let dailyBarsTotal = 0;
  let minTs = '';
  let maxTs = '';
  const symSet = new Set();
  if (wms.length > 0) {
    for (const r of wms) {
      const sk = String(r.series_key || '');
      const c1 = sk.indexOf(':');
      const c2 = c1 > 0 ? sk.indexOf(':', c1 + 1) : -1;
      const sym = c1 > 0 ? sk.slice(0, c1) : sk;
      const per = c1 > 0 ? (c2 > c1 ? sk.slice(c1 + 1, c2) : sk.slice(c1 + 1)) : '';
      const cnt = Number(r.item_count) || 0;
      if (!sym || cnt <= 0) continue;
      totalRows += cnt;
      symSet.add(sym);
      if (per === '1D') {
        dailyBarsTotal += cnt;
        const mn = String(r.min_cursor || '').slice(0, 10);
        const mx = String(r.max_cursor || '').slice(0, 10);
        if (mn && (!minTs || mn < minTs)) minTs = mn;
        if (mx && (!maxTs || mx > maxTs)) maxTs = mx;
      }
    }
  } else {
    const dailyAgg = db
      .prepare("SELECT COUNT(*) AS cnt, MIN(ts) AS min_ts, MAX(ts) AS max_ts FROM ohlcv_bars WHERE period = '1D'")
      .get();
    totalRows = db.prepare('SELECT COUNT(*) AS c FROM ohlcv_bars').get()?.c ?? 0;
    dailyBarsTotal = Number(dailyAgg?.cnt) || 0;
    minTs = dailyAgg?.min_ts || '';
    maxTs = dailyAgg?.max_ts || '';
    const dSyms = db.prepare('SELECT COUNT(DISTINCT symbol) AS c FROM ohlcv_bars').get()?.c ?? 0;
    for (let i = 0; i < dSyms; i++) symSet.add(i);
  }
  const distinctSyms = symSet.size;

  return {
    available: true,
    engine: 'egaf-db (SQLite WAL WITHOUT ROWID)',
    path: dbPath,
    size_kb: Math.round((sizeBytes / 1024) * 10) / 10,
    bars_entries: seriesCnt,
    ohlcv_rows: totalRows,
    cached_symbols: distinctSyms,
    daily_bars_total: dailyBarsTotal,
    coverage_from: minTs,
    coverage_to: maxTs,
    ticks_entries: db.prepare('SELECT COUNT(*) AS c FROM ticks_cache').get()?.c ?? 0,
    symbol_meta_entries: db.prepare('SELECT COUNT(*) AS c FROM symbol_meta').get()?.c ?? 0,
    f9_entries:
      (db.prepare('SELECT COUNT(*) AS c FROM f9_cache').get()?.c ?? 0) +
      (db.prepare("SELECT COUNT(*) AS c FROM dataset_cache WHERE scope = 'f9'").get()?.c ?? 0),
    dataset_entries: db.prepare('SELECT COUNT(*) AS c FROM dataset_cache').get()?.c ?? 0,
    immutable_entries:
      db.prepare('SELECT COUNT(*) AS c FROM dataset_cache WHERE immutable = 1').get()?.c ?? 0,
    real_txns: db.prepare('SELECT COUNT(*) AS c FROM real_txns').get()?.c ?? 0,
    nav_days: db.prepare('SELECT COUNT(*) AS c FROM real_nav_daily').get()?.c ?? 0,
    alert_history: db.prepare('SELECT COUNT(*) AS c FROM alert_history').get()?.c ?? 0,
    ai_entries: db.prepare('SELECT COUNT(*) AS c FROM ai_analyses').get()?.c ?? 0,
    last_sync_date: getMeta(stateDir, 'last_sync_trade_date') || '',
    last_sync_at: getMeta(stateDir, 'last_sync_at') || '',
    last_sync_summary: getMeta(stateDir, 'last_sync_summary') || '',
  };
}

function fmtEpochYmdShanghai(ms) {
  const n = Number(ms);
  if (!Number.isFinite(n) || n <= 0) return '';
  return new Date(n + 8 * 3600 * 1000).toISOString().slice(0, 10);
}

function isF9EligibleSym(sym = '') {
  const s = String(sym || '').trim();
  if (!s) return false;
  if (/^(sh000|sz399|bj899)/i.test(s)) return false;
  if (/^(nf_|hf_)/i.test(s)) return false;
  if (/^yh_.*(=X|=F|\^)/i.test(s)) return false;
  return /^(sh|sz|bj|hk)\d{5,6}$/i.test(s) || /^yh_[A-Za-z0-9.-]+$/.test(s);
}

export function getWarehouseCategoryStats(stateDir, targetSymbols = [], expectedDateFn = null) {
  const db = openMarketDb(stateDir);
  const expFor = (sym) =>
    typeof expectedDateFn === 'function' ? expectedDateFn(sym) : fmtEpochYmdShanghai(Date.now());
  const expCn = expFor('sh000001');
  const targets = [...new Set((targetSymbols || []).filter(Boolean))];
  const f9Targets = targets.filter(isF9EligibleSym);

  const emptyCat = (wt = 0) => ({
    symbols: 0,
    rows: 0,
    coverage_from: '',
    coverage_to: '',
    watch_synced: 0,
    watch_total: wt,
    last_sync_date: '',
    last_sync_at: '',
    up_to_date: false,
  });
  if (!db) {
    return {
      daily: emptyCat(targets.length),
      min5_60: emptyCat(targets.length),
      min1_intra: emptyCat(targets.length),
      f9_finance: emptyCat(f9Targets.length),
      market_review: emptyCat(1),
    };
  }

  const dailySyms = new Set();
  const dailyMaxBySym = new Map();
  const dailyCntBySym = new Map();
  let dailyRows = 0;
  let dailyFrom = '';
  let dailyTo = '';

  const m560Syms = new Set();
  const m560MaxBySym = new Map();
  let m560Rows = 0;
  let m560To = '';

  const m1Syms = new Set();
  const m1MaxBySym = new Map();
  let m1Rows = 0;
  let m1To = '';

  const wms = db
    .prepare(
      "SELECT series_key, min_cursor, max_cursor, item_count FROM _egaf_watermarks WHERE scope = 'ohlcv' AND item_count > 0"
    )
    .all();
  for (const r of wms) {
    const parts = String(r.series_key || '').split(':');
    const sym = parts[0] || '';
    const per = parts[1] || '';
    const cnt = Number(r.item_count) || 0;
    const minYmd = String(r.min_cursor || '').slice(0, 10);
    const maxYmd = String(r.max_cursor || '').slice(0, 10);
    if (!sym || cnt <= 0) continue;

    if (DAILY_PLUS_PERIODS.has(per)) {
      dailyRows += cnt;
      if (per === '1D') {
        dailySyms.add(sym);
        const prevMax = dailyMaxBySym.get(sym) || '';
        if (maxYmd > prevMax) dailyMaxBySym.set(sym, maxYmd);
        dailyCntBySym.set(sym, Math.max(cnt, dailyCntBySym.get(sym) || 0));
        if (minYmd && (!dailyFrom || minYmd < dailyFrom)) dailyFrom = minYmd;
        if (maxYmd && (!dailyTo || maxYmd > dailyTo)) dailyTo = maxYmd;
      }
    } else if (per === '5m' || per === '15m' || per === '30m' || per === '60m') {
      m560Syms.add(sym);
      m560Rows += cnt;
      const prevMax = m560MaxBySym.get(sym) || '';
      if (maxYmd > prevMax) m560MaxBySym.set(sym, maxYmd);
      if (maxYmd && (!m560To || maxYmd > m560To)) m560To = maxYmd;
    } else if (per === '1m' || per === '5d' || per === '1d') {
      m1Syms.add(sym);
      m1Rows += cnt;
      const prevMax = m1MaxBySym.get(sym) || '';
      if (maxYmd > prevMax) m1MaxBySym.set(sym, maxYmd);
      if (maxYmd && (!m1To || maxYmd > m1To)) m1To = maxYmd;
    }
  }

  let dailyWatchSynced = 0;
  let m560WatchSynced = 0;
  let m1WatchSynced = 0;
  for (const sym of targets) {
    const exp = expFor(sym);
    if ((dailyMaxBySym.get(sym) || '') >= exp && (dailyCntBySym.get(sym) || 0) >= 30) {
      dailyWatchSynced += 1;
    }
    if ((m560MaxBySym.get(sym) || '') >= exp) m560WatchSynced += 1;
    if ((m1MaxBySym.get(sym) || '') >= exp) m1WatchSynced += 1;
  }

  // F9 Corporate Finance & Share Structure (`f9_cache` + `dataset_cache` `f9:<sym>` + `brief:<sym>`)
  const f9Rows = db.prepare('SELECT symbol, updated_at FROM f9_cache').all();
  const f9DsRows = db
    .prepare("SELECT cache_key, updated_at FROM dataset_cache WHERE scope = 'f9' OR cache_key GLOB 'f9:*'")
    .all();
  const f9FreshCutoff = Date.now() - 7 * 86400 * 1000;
  const f9AllSyms = new Set();
  const f9FreshSet = new Set();
  let f9MaxMs = 0;
  for (const r of f9Rows) {
    const ts = Number(r.updated_at) || 0;
    if (ts > f9MaxMs) f9MaxMs = ts;
    if (r.symbol) {
      f9AllSyms.add(r.symbol);
      if (ts >= f9FreshCutoff) f9FreshSet.add(r.symbol);
    }
  }
  for (const r of f9DsRows) {
    const ts = Number(r.updated_at) || 0;
    if (ts > f9MaxMs) f9MaxMs = ts;
    const ck = String(r.cache_key || '');
    const sym = ck.startsWith('f9:') ? ck.slice(3) : '';
    if (sym) {
      f9AllSyms.add(sym);
      if (ts >= f9FreshCutoff) f9FreshSet.add(sym);
    }
  }
  const briefCnt =
    db.prepare("SELECT COUNT(*) AS c FROM dataset_cache WHERE cache_key GLOB 'brief*'").get()?.c ?? 0;
  let f9WatchSynced = 0;
  for (const sym of f9Targets) {
    if (f9FreshSet.has(sym)) f9WatchSynced += 1;
  }
  const f9CovTo = getMeta(stateDir, 'sync_date:f9_finance') || fmtEpochYmdShanghai(f9MaxMs);

  // Market Boards, Breadth & Post-Market Review Archives (`dataset_cache`)
  const revAgg = db
    .prepare(
      "SELECT COUNT(*) AS cnt, MAX(trade_date) AS max_td, MAX(updated_at) AS max_ts FROM dataset_cache WHERE scope IN ('boards', 'review', 'screener', 'breadth') OR cache_key GLOB 'boards:*' OR cache_key GLOB 'review:*'"
    )
    .get();
  const revCnt = Number(revAgg?.cnt) || 0;
  const revMetaDate = getMeta(stateDir, 'sync_date:market_review') || '';
  const revCovTo =
    revMetaDate ||
    String(revAgg?.max_td || '').slice(0, 10) ||
    fmtEpochYmdShanghai(revAgg?.max_ts);

  return {
    daily: {
      symbols: dailySyms.size,
      rows: dailyRows,
      coverage_from: dailyFrom,
      coverage_to: dailyTo,
      watch_synced: dailyWatchSynced,
      watch_total: targets.length,
      core_ready: dailySyms.size >= 250 && dailyTo >= expCn,
      all_ready: dailySyms.size >= 4500 && dailyTo >= expCn,
      last_sync_date: getMeta(stateDir, 'sync_date:daily') || dailyTo,
      last_sync_at: getMeta(stateDir, 'sync_at:daily') || getMeta(stateDir, 'last_sync_at') || '',
      up_to_date:
        targets.length > 0 &&
        (dailyWatchSynced >= targets.length ||
          (Boolean(getMeta(stateDir, 'sync_date:daily') >= expCn) &&
            dailyWatchSynced >= Math.floor(targets.length * 0.75))),
    },
    min5_60: {
      symbols: m560Syms.size,
      rows: m560Rows,
      coverage_from: '',
      coverage_to: m560To,
      watch_synced: m560WatchSynced,
      watch_total: targets.length,
      last_sync_date: getMeta(stateDir, 'sync_date:min5_60') || m560To,
      last_sync_at: getMeta(stateDir, 'sync_at:min5_60') || '',
      up_to_date: targets.length > 0 && m560WatchSynced >= Math.max(1, Math.floor(targets.length * 0.85)),
    },
    min1_intra: {
      symbols: m1Syms.size,
      rows: m1Rows,
      coverage_from: '',
      coverage_to: m1To,
      watch_synced: m1WatchSynced,
      watch_total: targets.length,
      last_sync_date: getMeta(stateDir, 'sync_date:min1_intra') || m1To,
      last_sync_at: getMeta(stateDir, 'sync_at:min1_intra') || '',
      up_to_date: targets.length > 0 && m1WatchSynced >= Math.max(1, Math.floor(targets.length * 0.85)),
    },
    f9_finance: {
      symbols: f9AllSyms.size,
      rows: f9AllSyms.size + Number(briefCnt),
      coverage_from: '',
      coverage_to: f9CovTo,
      watch_synced: f9WatchSynced,
      watch_total: f9Targets.length,
      last_sync_date: f9CovTo,
      last_sync_at: getMeta(stateDir, 'sync_at:f9_finance') || '',
      up_to_date: f9Targets.length > 0 ? f9WatchSynced >= f9Targets.length : f9AllSyms.size > 0,
    },
    market_review: {
      symbols: revCnt,
      rows: revCnt,
      coverage_from: '',
      coverage_to: revCovTo,
      watch_synced: revCovTo && revCovTo >= expCn && revCnt >= 1 ? 1 : 0,
      watch_total: 1,
      last_sync_date: revCovTo,
      last_sync_at: getMeta(stateDir, 'sync_at:market_review') || '',
      up_to_date: Boolean(revCovTo && revCovTo >= expCn && revCnt >= 1),
    },
  };
}

// ------------------------------------------------------------------ AI Research Cache (`ai_analyses`)

export function putAiAnalysis(stateDir, rec = {}) {
  const db = openMarketDb(stateDir);
  if (!db || !rec?.cache_key || !rec?.content) return null;
  const now = Number(rec.updated_at) || Date.now();
  const td = String(rec.trade_date || cnSessionInfo(now).ymd).slice(0, 10);
  const metaObj =
    typeof rec.meta_json === 'string'
      ? (() => { try { return JSON.parse(rec.meta_json) || {}; } catch { return {}; } })()
      : { ...(rec.meta || {}) };
  const refPx = Number.isFinite(Number(rec.ref_price))
    ? Number(rec.ref_price)
    : Number.isFinite(Number(metaObj.ref_price))
      ? Number(metaObj.ref_price)
      : null;
  if (refPx !== null && metaObj.ref_price === undefined) {
    metaObj.ref_price = refPx;
  }
  const metaStr = JSON.stringify(metaObj);
  const ckey = String(rec.cache_key);

  db.prepare(`
    INSERT OR REPLACE INTO ai_analyses
      (cache_key, scope, symbols_key, title, trade_date, provider, model, reasoning, content, meta_json, updated_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  `).run(
    ckey,
    String(rec.scope || 'stock'),
    String(rec.symbols_key || ''),
    String(rec.title || ''),
    td,
    String(rec.provider || ''),
    String(rec.model || ''),
    String(rec.reasoning || ''),
    String(rec.content || ''),
    metaStr,
    now
  );

  try {
    db.prepare(`
      INSERT INTO ai_analysis_log
        (cache_key, scope, symbols_key, trade_date, ref_price, provider, model, title, content, meta_json, created_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `).run(
      ckey,
      String(rec.scope || 'stock'),
      String(rec.symbols_key || ''),
      td,
      refPx,
      String(rec.provider || ''),
      String(rec.model || ''),
      String(rec.title || ''),
      String(rec.content || ''),
      metaStr,
      now
    );
    db.prepare(`
      DELETE FROM ai_analysis_log
      WHERE cache_key = ?
        AND id NOT IN (
          SELECT id FROM ai_analysis_log
          WHERE cache_key = ?
          ORDER BY created_at DESC, id DESC
          LIMIT 8
        )
    `).run(ckey, ckey);
  } catch { /* non-fatal history log */ }

  return getAiAnalysis(stateDir, ckey);
}

export function listAiAnalysisHistory(stateDir, cacheKey, limit = 5) {
  const db = openMarketDb(stateDir);
  if (!db || !cacheKey) return [];
  const lim = Math.max(1, Math.min(20, Number(limit) || 5));
  try {
    const rows = db
      .prepare(
        `SELECT id, cache_key, scope, symbols_key, trade_date, ref_price, provider, model, title, content, meta_json, created_at
         FROM ai_analysis_log WHERE cache_key = ?
         ORDER BY created_at DESC, id DESC LIMIT ?`
      )
      .all(String(cacheKey), lim);
    return rows.map((r) => {
      let meta = {};
      try { meta = JSON.parse(r.meta_json || '{}') || {}; } catch { meta = {}; }
      return {
        id: Number(r.id),
        cache_key: r.cache_key,
        scope: r.scope,
        symbols_key: r.symbols_key,
        trade_date: r.trade_date,
        ref_price: Number.isFinite(Number(r.ref_price))
          ? Number(r.ref_price)
          : Number.isFinite(Number(meta.ref_price))
            ? Number(meta.ref_price)
            : null,
        provider: r.provider,
        model: r.model,
        title: r.title,
        content: r.content || '',
        meta,
        created_at: Number(r.created_at) || 0,
      };
    });
  } catch {
    return [];
  }
}

export function getPreviousAiAnalysis(stateDir, cacheKey) {
  const hist = listAiAnalysisHistory(stateDir, cacheKey, 2);
  if (hist.length > 0) return hist[0];
  return getAiAnalysis(stateDir, cacheKey);
}

export function getAiAnalysis(stateDir, cacheKey) {
  const db = openMarketDb(stateDir);
  if (!db || !cacheKey) return null;
  const row = db
    .prepare(
      `SELECT cache_key, scope, symbols_key, title, trade_date, provider, model, reasoning, content, meta_json, updated_at
       FROM ai_analyses WHERE cache_key = ?`
    )
    .get(String(cacheKey));
  if (!row) return null;
  let meta = {};
  try { meta = JSON.parse(row.meta_json || '{}') || {}; } catch { meta = {}; }
  return {
    cache_key: row.cache_key,
    scope: row.scope,
    symbols_key: row.symbols_key,
    title: row.title,
    trade_date: row.trade_date,
    provider: row.provider,
    model: row.model,
    reasoning: row.reasoning || '',
    content: row.content || '',
    meta,
    updated_at: Number(row.updated_at) || 0,
  };
}

export function listAiAnalyses(stateDir, limit = 20) {
  const db = openMarketDb(stateDir);
  if (!db) return [];
  const lim = Math.max(1, Math.min(100, Number(limit) || 20));
  const rows = db
    .prepare(
      `SELECT cache_key, scope, symbols_key, title, trade_date, provider, model, updated_at
       FROM ai_analyses ORDER BY updated_at DESC LIMIT ?`
    )
    .all(lim);
  return rows.map((r) => ({
    cache_key: r.cache_key,
    scope: r.scope,
    symbols_key: r.symbols_key,
    title: r.title,
    trade_date: r.trade_date,
    provider: r.provider,
    model: r.model,
    updated_at: Number(r.updated_at) || 0,
  }));
}

export function clearAiAnalyses(stateDir, cacheKey = null) {
  const db = openMarketDb(stateDir);
  if (!db) return { deleted: 0 };
  if (cacheKey) {
    const r = db.prepare('DELETE FROM ai_analyses WHERE cache_key = ?').run(String(cacheKey));
    try { db.prepare('DELETE FROM ai_analysis_log WHERE cache_key = ?').run(String(cacheKey)); } catch { /* ignore */ }
    return { deleted: r?.changes ?? 0 };
  }
  const r = db.prepare('DELETE FROM ai_analyses').run();
  try { db.prepare('DELETE FROM ai_analysis_log').run(); } catch { /* ignore */ }
  return { deleted: r?.changes ?? 0 };
}

export function listSymbolDailyWatermarks(stateDir, symbols) {
  const db = openMarketDb(stateDir);
  const out = new Map();
  if (!db || !Array.isArray(symbols) || !symbols.length) return out;
  for (const sym of symbols) {
    const wm = getWatermark(db, 'ohlcv', seriesKeyOf(sym, '1D', 'qfq'));
    if (wm && wm.item_count > 0) {
      out.set(sym, {
        min_day: String(wm.min_cursor || '').slice(0, 10),
        last_day: String(wm.max_cursor || '').slice(0, 10),
        count: wm.item_count,
        exhausted_head: wm.exhausted_head,
        updated_at: wm.updated_at,
      });
    }
  }
  return out;
}

export function listCachedDailySymbols(stateDir, { minCount = 30, cnEquitiesOnly = false } = {}) {
  const db = openMarketDb(stateDir);
  if (!db) return [];
  const minN = Math.max(1, Number(minCount) || 30);
  try {
    const rows = db
      .prepare(
        `SELECT series_key, min_cursor, max_cursor, item_count, updated_at
           FROM _egaf_watermarks
          WHERE scope = 'ohlcv'
            AND series_key GLOB '*:1D:qfq'
            AND item_count >= ?
          ORDER BY updated_at DESC`
      )
      .all(minN);
    const out = [];
    for (const r of rows) {
      const sk = String(r.series_key || '');
      const sym = sk.endsWith(':1D:qfq') ? sk.slice(0, -7) : sk.split(':')[0];
      if (!sym) continue;
      if (cnEquitiesOnly) {
        if (!/^(sh6|sz0|sz3|bj[489])\d{5}$/i.test(sym)) continue;
        if (/^(sh000|sz399|bj899)/i.test(sym)) continue;
      }
      out.push({
        symbol: sym,
        min_day: String(r.min_cursor || '').slice(0, 10),
        last_day: String(r.max_cursor || '').slice(0, 10),
        count: Number(r.item_count) || 0,
        updated_at: Number(r.updated_at) || 0,
      });
    }
    return out;
  } catch {
    return [];
  }
}

export function pruneBarsCache(stateDir, maxAgeDays = 30, protectedSymbols = []) {
  const db = openMarketDb(stateDir);
  if (!db) return { deleted: 0 };
  const rawDays = maxAgeDays === undefined || maxAgeDays === null ? 30 : Number(maxAgeDays);
  const days = Number.isFinite(rawDays) ? Math.max(0, rawDays) : 30;
  const cutoffMs = Date.now() - days * 86400000;
  const intraCutoffYmd = new Date(Date.now() - Math.max(1, days) * 86400000).toISOString().slice(0, 10);
  // Settled historical K-line candles (`1D`/`1W`/`1M`/`1Q`) for watchlist & benchmarks (`protectedSymbols`)
  // are permanent assets; prune only non-protected symbols older than `cutoffMs`, stale `1d`/`5d` rows,
  // old `f9_cache`, and old `ticks_cache`.
  let bDel = 0;
  const intraCutoffTs = `${intraCutoffYmd} 00:00`;
  const intraWms = db
    .prepare(
      "SELECT series_key FROM _egaf_watermarks WHERE scope = 'ohlcv' AND (series_key GLOB '*:1d:*' OR series_key GLOB '*:5d:*') AND min_cursor < ?"
    )
    .all(intraCutoffTs);
  const delIntraStmt = db.prepare(
    'DELETE FROM ohlcv_bars WHERE symbol = ? AND period = ? AND adj = ? AND ts < ?'
  );
  for (const row of intraWms) {
    const [sym, per, adj] = String(row.series_key || '').split(':');
    if (sym && (per === '1d' || per === '5d')) {
      const rIntra = delIntraStmt.run(sym, per, adj || 'qfq', intraCutoffTs);
      bDel += rIntra?.changes ?? 0;
    }
  }

  const staleWms = db
    .prepare("SELECT series_key FROM _egaf_watermarks WHERE scope = 'ohlcv' AND updated_at <= ?")
    .all(cutoffMs);
  const protSet = new Set(Array.isArray(protectedSymbols) ? protectedSymbols : []);
  for (const row of staleWms) {
    const [sym, per, adj] = String(row.series_key || '').split(':');
    if (sym && !protSet.has(sym)) {
      const rd = db
        .prepare('DELETE FROM ohlcv_bars WHERE symbol = ? AND period = ? AND adj = ?')
        .run(sym, per, adj || 'qfq');
      bDel += rd?.changes ?? 0;
      db.prepare("DELETE FROM _egaf_watermarks WHERE scope = 'ohlcv' AND series_key = ?").run(row.series_key);
    }
  }
  const r2 = db.prepare('DELETE FROM f9_cache WHERE updated_at <= ?').run(cutoffMs);
  const r3 = db.prepare('DELETE FROM ticks_cache WHERE updated_at <= ?').run(cutoffMs);
  const r4 = db
    .prepare('DELETE FROM dataset_cache WHERE immutable = 0 AND updated_at <= ?')
    .run(cutoffMs);
  return {
    deleted: bDel + (r2?.changes ?? 0) + (r3?.changes ?? 0) + (r4?.changes ?? 0),
  };
}
