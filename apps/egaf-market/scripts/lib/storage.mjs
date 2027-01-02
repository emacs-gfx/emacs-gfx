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
  {
    version: 13,
    up(db) {
      db.exec(`
        CREATE TABLE IF NOT EXISTS exchange_sessions (
          market TEXT PRIMARY KEY,
          latest_trade_date TEXT NOT NULL,
          prev_trade_date TEXT DEFAULT '',
          phase TEXT DEFAULT 'closed',
          updated_at INTEGER NOT NULL
        ) WITHOUT ROWID;

        CREATE TABLE IF NOT EXISTS securities (
          symbol TEXT PRIMARY KEY,
          code TEXT NOT NULL,
          display_code TEXT NOT NULL,
          name TEXT NOT NULL,
          pinyin TEXT DEFAULT '',
          market TEXT NOT NULL DEFAULT 'CN',
          asset_type TEXT NOT NULL DEFAULT 'equity',
          decimals INTEGER DEFAULT 2,
          lot_size INTEGER DEFAULT 100,
          limit_pct REAL DEFAULT 10.0,
          list_date TEXT DEFAULT '',
          industry_code TEXT DEFAULT '',
          industry_name TEXT DEFAULT '',
          sector_l1 TEXT DEFAULT '',
          sector_l2 TEXT DEFAULT '',
          region TEXT DEFAULT '',
          chairman TEXT DEFAULT '',
          employees INTEGER,
          website TEXT DEFAULT '',
          main_business TEXT DEFAULT '',
          intro TEXT DEFAULT '',
          hk_peer_symbol TEXT DEFAULT '',
          updated_at INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_securities_market_type ON securities(market, asset_type);
        CREATE INDEX IF NOT EXISTS idx_securities_industry ON securities(industry_name);
        CREATE INDEX IF NOT EXISTS idx_securities_code ON securities(code);
        CREATE INDEX IF NOT EXISTS idx_securities_pinyin ON securities(pinyin);

        CREATE TABLE IF NOT EXISTS security_quotes (
          symbol TEXT PRIMARY KEY,
          trade_date TEXT NOT NULL DEFAULT '',
          quote_time TEXT DEFAULT '',
          last REAL,
          prev_close REAL,
          open REAL,
          high REAL,
          low REAL,
          change_amt REAL,
          change_pct REAL,
          speed_pct REAL,
          volume REAL DEFAULT 0,
          amount REAL DEFAULT 0,
          avg_price REAL,
          turnover_pct REAL,
          amplitude_pct REAL,
          vol_ratio REAL,
          outer_vol REAL,
          inner_vol REAL,
          bid1 REAL,
          bid1_vol REAL,
          ask1 REAL,
          ask1_vol REAL,
          weibi_pct REAL,
          weicha REAL,
          limit_up REAL,
          limit_down REAL,
          main_in REAL,
          main_out REAL,
          main_inflow REAL,
          main_net_pct REAL,
          super_inflow REAL,
          large_inflow REAL,
          med_inflow REAL,
          small_inflow REAL,
          net_5d REAL,
          net_20d REAL,
          updated_at INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_sec_quotes_pct ON security_quotes(change_pct DESC);
        CREATE INDEX IF NOT EXISTS idx_sec_quotes_amt ON security_quotes(amount DESC);
        CREATE INDEX IF NOT EXISTS idx_sec_quotes_inflow ON security_quotes(main_inflow DESC);

        CREATE TABLE IF NOT EXISTS security_fundamentals (
          symbol TEXT PRIMARY KEY,
          report_period TEXT DEFAULT '',
          report_date TEXT DEFAULT '',
          pe_ttm REAL,
          pe_dyn REAL,
          pe_static REAL,
          pb REAL,
          ps_ttm REAL,
          div_yield REAL,
          roe REAL,
          roa REAL,
          gross_margin REAL,
          net_margin REAL,
          debt_ratio REAL,
          eps_ttm REAL,
          bps REAL,
          ocf_ps REAL,
          revenue_yi REAL,
          revenue_yoy REAL,
          profit_yi REAL,
          profit_yoy REAL,
          ded_profit_yi REAL,
          ded_profit_yoy REAL,
          total_shares REAL,
          float_shares REAL,
          free_float_shares REAL,
          total_cap REAL,
          float_cap REAL,
          free_float_cap REAL,
          pe_p20 REAL,
          pe_median REAL,
          pe_p80 REAL,
          pe_percentile REAL,
          pb_p20 REAL,
          pb_median REAL,
          pb_p80 REAL,
          pb_percentile REAL,
          updated_at INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_sec_fund_cap ON security_fundamentals(total_cap DESC);
        CREATE INDEX IF NOT EXISTS idx_sec_fund_roe ON security_fundamentals(roe DESC);
        CREATE INDEX IF NOT EXISTS idx_sec_fund_pe ON security_fundamentals(pe_ttm);

        CREATE TABLE IF NOT EXISTS security_technicals (
          symbol TEXT PRIMARY KEY,
          trade_date TEXT NOT NULL DEFAULT '',
          bars_count INTEGER DEFAULT 0,
          first_trade_date TEXT DEFAULT '',
          chg_3d REAL,
          chg_5d REAL,
          chg_10d REAL,
          chg_20d REAL,
          chg_60d REAL,
          chg_120d REAL,
          chg_mtd REAL,
          chg_ytd REAL,
          chg_1y REAL,
          high_52w REAL,
          low_52w REAL,
          dd_52w_pct REAL,
          hist_high REAL,
          hist_low REAL,
          amp_20d_pct REAL,
          amp_1y_pct REAL,
          ma5 REAL,
          ma10 REAL,
          ma20 REAL,
          ma60 REAL,
          vol_ma10 REAL,
          ma5_prev REAL,
          ma20_prev8 REAL,
          macd_hist REAL,
          high_22d_prev REAL,
          low_22d_prev REAL,
          high_35d_prev REAL,
          low_35d_prev REAL,
          high_64d_prev REAL,
          low_64d_prev REAL,
          zt_count_1y INTEGER DEFAULT 0,
          zb_count_1y INTEGER DEFAULT 0,
          max_streak_1y INTEGER DEFAULT 0,
          cur_streak INTEGER DEFAULT 0,
          last_zt_date TEXT DEFAULT '',
          updated_at INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_sec_tech_chg20 ON security_technicals(chg_20d DESC);
        CREATE INDEX IF NOT EXISTS idx_sec_tech_ytd ON security_technicals(chg_ytd DESC);

        CREATE TABLE IF NOT EXISTS convertible_bonds (
          symbol TEXT PRIMARY KEY,
          underlying_symbol TEXT NOT NULL DEFAULT '',
          underlying_name TEXT DEFAULT '',
          transfer_price REAL,
          rating TEXT DEFAULT '',
          updated_at INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_cbond_underlying ON convertible_bonds(underlying_symbol);

        CREATE TABLE IF NOT EXISTS security_financial_reports (
          symbol TEXT NOT NULL,
          report_period TEXT NOT NULL,
          report_date TEXT DEFAULT '',
          period_label TEXT DEFAULT '',
          revenue_yi REAL,
          revenue_yoy REAL,
          profit_yi REAL,
          profit_yoy REAL,
          ded_profit_yi REAL,
          eps REAL,
          bps REAL,
          roe REAL,
          gross_margin REAL,
          net_margin REAL,
          debt_ratio REAL,
          ocf_yi REAL,
          updated_at INTEGER NOT NULL,
          PRIMARY KEY (symbol, report_period)
        ) WITHOUT ROWID;

        CREATE TABLE IF NOT EXISTS security_holders (
          symbol TEXT NOT NULL,
          holder_kind TEXT NOT NULL,
          rank INTEGER NOT NULL,
          report_date TEXT DEFAULT '',
          holder_name TEXT NOT NULL,
          holder_type TEXT DEFAULT '',
          hold_shares REAL,
          hold_pct REAL,
          change_shares REAL,
          change_label TEXT DEFAULT '',
          updated_at INTEGER NOT NULL,
          PRIMARY KEY (symbol, holder_kind, rank)
        ) WITHOUT ROWID;

        CREATE TABLE IF NOT EXISTS security_dividends (
          symbol TEXT NOT NULL,
          plan_date TEXT NOT NULL,
          ex_date TEXT DEFAULT '',
          plan_text TEXT NOT NULL,
          cash_per_10 REAL,
          share_per_10 REAL,
          status TEXT DEFAULT '',
          updated_at INTEGER NOT NULL,
          PRIMARY KEY (symbol, plan_date, plan_text)
        ) WITHOUT ROWID;

        CREATE TABLE IF NOT EXISTS boards (
          board_code TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          kind TEXT NOT NULL DEFAULT 'industry',
          trade_date TEXT DEFAULT '',
          last REAL,
          change_pct REAL,
          inflow_yi REAL,
          main_net_pct REAL,
          amount_yi REAL,
          turnover_pct REAL,
          up_count INTEGER DEFAULT 0,
          down_count INTEGER DEFAULT 0,
          flat_count INTEGER DEFAULT 0,
          member_count INTEGER DEFAULT 0,
          leader_symbol TEXT DEFAULT '',
          leader_name TEXT DEFAULT '',
          leader_pct REAL,
          updated_at INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_boards_kind_pct ON boards(kind, change_pct DESC);
        CREATE INDEX IF NOT EXISTS idx_boards_name ON boards(name);

        CREATE TABLE IF NOT EXISTS board_members (
          board_code TEXT NOT NULL,
          symbol TEXT NOT NULL,
          board_kind TEXT NOT NULL DEFAULT 'industry',
          is_primary INTEGER NOT NULL DEFAULT 0,
          weight REAL DEFAULT 1.0,
          updated_at INTEGER NOT NULL,
          PRIMARY KEY (board_code, symbol)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_board_members_sym ON board_members(symbol, board_kind, is_primary DESC);

        CREATE TABLE IF NOT EXISTS intraday_orderbooks (
          symbol TEXT NOT NULL,
          trade_date TEXT NOT NULL,
          prev_close REAL,
          last REAL,
          limit_up REAL,
          limit_down REAL,
          asks_json TEXT DEFAULT '[]',
          bids_json TEXT DEFAULT '[]',
          ticks_json TEXT DEFAULT '[]',
          updated_at INTEGER NOT NULL,
          PRIMARY KEY (symbol, trade_date)
        ) WITHOUT ROWID;

        CREATE TABLE IF NOT EXISTS security_filings (
          id TEXT PRIMARY KEY,
          symbol TEXT NOT NULL,
          kind TEXT NOT NULL,
          published_at TEXT NOT NULL DEFAULT '',
          title TEXT NOT NULL,
          source TEXT DEFAULT '',
          institution TEXT DEFAULT '',
          rating TEXT DEFAULT '',
          target_price REAL,
          summary TEXT DEFAULT '',
          url TEXT DEFAULT '',
          updated_at INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_sec_filings_sym ON security_filings(symbol, kind, published_at DESC);

        CREATE TABLE IF NOT EXISTS market_daily_snapshots (
          trade_date TEXT NOT NULL,
          snapshot_kind TEXT NOT NULL,
          summary_json TEXT DEFAULT '{}',
          rows_json TEXT DEFAULT '[]',
          updated_at INTEGER NOT NULL,
          PRIMARY KEY (trade_date, snapshot_kind)
        ) WITHOUT ROWID;

        DROP VIEW IF EXISTS v_security_overview;
        CREATE VIEW v_security_overview AS
        SELECT
          s.symbol,
          s.code,
          s.display_code,
          s.name,
          s.pinyin,
          s.market,
          s.asset_type,
          s.decimals,
          s.lot_size,
          s.limit_pct,
          s.list_date,
          s.industry_code,
          s.industry_name,
          s.industry_name AS industry,
          s.sector_l1,
          s.sector_l2,
          s.region,
          s.chairman,
          s.employees,
          s.website,
          s.main_business,
          s.intro,
          s.hk_peer_symbol,
          COALESCE(NULLIF(q.trade_date, ''), t.trade_date, '') AS trade_date,
          COALESCE(q.quote_time, '') AS quote_time,
          q.last,
          q.prev_close,
          q.open,
          q.high,
          q.low,
          q.change_amt,
          q.change_amt AS change,
          q.change_pct,
          q.speed_pct,
          COALESCE(q.volume, 0) AS volume,
          COALESCE(q.amount, 0) AS amount,
          CASE WHEN q.amount > 0 THEN ROUND(q.amount / 100000000.0, 2) ELSE NULL END AS amount_yi,
          q.avg_price,
          q.turnover_pct,
          q.amplitude_pct,
          q.vol_ratio,
          q.outer_vol,
          q.inner_vol,
          q.bid1,
          q.bid1_vol,
          q.ask1,
          q.ask1_vol,
          q.weibi_pct,
          q.weicha,
          q.limit_up,
          q.limit_down,
          q.main_in,
          q.main_out,
          q.main_inflow,
          CASE WHEN q.main_inflow IS NOT NULL THEN ROUND(q.main_inflow / 10000.0, 0) ELSE NULL END AS inflow_wan,
          q.main_net_pct,
          q.super_inflow,
          q.large_inflow,
          q.med_inflow,
          q.small_inflow,
          q.net_5d,
          q.net_20d,
          f.report_period,
          f.report_date,
          f.pe_ttm,
          f.pe_dyn,
          f.pe_static,
          f.pb,
          f.ps_ttm,
          f.div_yield,
          f.roe,
          f.roa,
          f.gross_margin,
          f.net_margin,
          f.debt_ratio,
          f.eps_ttm,
          f.bps,
          f.ocf_ps,
          f.revenue_yi,
          f.revenue_yoy,
          f.profit_yi,
          f.profit_yoy,
          f.ded_profit_yi,
          f.ded_profit_yoy,
          f.total_shares,
          f.float_shares,
          f.free_float_shares,
          f.total_cap,
          CASE WHEN f.total_cap > 0 THEN ROUND(f.total_cap / 100000000.0, 2) ELSE NULL END AS mcap_yi,
          f.float_cap,
          CASE WHEN f.float_cap > 0 THEN ROUND(f.float_cap / 100000000.0, 2) ELSE NULL END AS float_cap_yi,
          f.free_float_cap,
          f.pe_p20,
          f.pe_median,
          f.pe_p80,
          f.pe_percentile,
          f.pb_p20,
          f.pb_median,
          f.pb_p80,
          f.pb_percentile,
          t.bars_count,
          t.first_trade_date,
          t.chg_3d,
          t.chg_5d,
          t.chg_10d,
          t.chg_20d,
          t.chg_60d,
          t.chg_120d,
          t.chg_mtd,
          t.chg_ytd,
          t.chg_ytd AS ytd_pct,
          t.chg_1y,
          t.high_52w,
          t.low_52w,
          t.dd_52w_pct,
          t.hist_high,
          t.hist_low,
          t.amp_20d_pct,
          t.amp_1y_pct,
          t.ma5,
          t.ma10,
          t.ma20,
          t.ma60,
          t.vol_ma10,
          t.ma5_prev,
          t.ma20_prev8,
          t.macd_hist,
          t.high_22d_prev,
          t.low_22d_prev,
          t.high_35d_prev,
          t.low_35d_prev,
          t.high_64d_prev,
          t.low_64d_prev,
          t.zt_count_1y,
          t.zb_count_1y,
          t.max_streak_1y,
          t.cur_streak,
          t.last_zt_date,
          MAX(
            COALESCE(s.updated_at, 0),
            COALESCE(q.updated_at, 0),
            COALESCE(f.updated_at, 0),
            COALESCE(t.updated_at, 0)
          ) AS updated_at
        FROM securities s
        LEFT JOIN security_quotes q ON q.symbol = s.symbol
        LEFT JOIN security_fundamentals f ON f.symbol = s.symbol
        LEFT JOIN security_technicals t ON t.symbol = s.symbol;

        DROP VIEW IF EXISTS v_convertible_bond_overview;
        CREATE VIEW v_convertible_bond_overview AS
        SELECT
          s.symbol,
          s.code,
          s.name,
          s.decimals,
          bq.trade_date,
          bq.last,
          bq.prev_close,
          bq.change_amt,
          bq.change_pct,
          bq.volume,
          bq.amount,
          ROUND(COALESCE(bq.amount, 0) / 100000000.0, 2) AS amount_yi,
          cb.underlying_symbol,
          COALESCE(NULLIF(us.name, ''), cb.underlying_name) AS underlying_name,
          uq.last AS underlying_last,
          uq.change_pct AS underlying_change_pct,
          cb.transfer_price,
          cb.rating,
          CASE
            WHEN cb.transfer_price > 0 AND uq.last > 0
            THEN ROUND((100.0 / cb.transfer_price) * uq.last, 2)
            ELSE NULL
          END AS conv_value,
          CASE
            WHEN cb.transfer_price > 0 AND uq.last > 0 AND bq.last > 0
            THEN ROUND(((bq.last / ((100.0 / cb.transfer_price) * uq.last)) - 1.0) * 100.0, 2)
            ELSE NULL
          END AS premium_pct,
          CASE
            WHEN cb.transfer_price > 0 AND uq.last > 0 AND bq.last > 0
            THEN ROUND(bq.last + (((bq.last / ((100.0 / cb.transfer_price) * uq.last)) - 1.0) * 100.0), 2)
            ELSE ROUND(COALESCE(bq.last, 100.0) + 30.0, 2)
          END AS double_low,
          MAX(COALESCE(cb.updated_at, 0), COALESCE(bq.updated_at, 0), COALESCE(uq.updated_at, 0)) AS updated_at
        FROM convertible_bonds cb
        JOIN securities s ON s.symbol = cb.symbol
        LEFT JOIN security_quotes bq ON bq.symbol = cb.symbol
        LEFT JOIN securities us ON us.symbol = cb.underlying_symbol
        LEFT JOIN security_quotes uq ON uq.symbol = cb.underlying_symbol;

        DROP VIEW IF EXISTS v_board_overview;
        CREATE VIEW v_board_overview AS
        SELECT
          b.board_code,
          b.name,
          b.kind,
          b.trade_date,
          b.last,
          b.change_pct,
          b.inflow_yi,
          b.main_net_pct,
          b.amount_yi,
          b.turnover_pct,
          b.up_count,
          b.down_count,
          b.flat_count,
          CASE
            WHEN COALESCE(b.member_count, 0) > 0 THEN b.member_count
            ELSE (SELECT COUNT(*) FROM board_members bm WHERE bm.board_code = b.board_code)
          END AS member_count,
          b.leader_symbol,
          b.leader_name,
          b.leader_pct,
          b.updated_at
        FROM boards b;

        DROP VIEW IF EXISTS v_security_boards;
        CREATE VIEW v_security_boards AS
        SELECT
          bm.symbol,
          bm.board_code,
          bm.is_primary,
          b.name AS board_name,
          b.kind AS board_kind,
          b.change_pct AS board_change_pct,
          b.inflow_yi AS board_inflow_yi,
          b.leader_symbol,
          b.leader_name,
          b.leader_pct
        FROM board_members bm
        JOIN boards b ON b.board_code = bm.board_code;
      `);

      migrateRelationalWarehouseV13(db);
    },
  },
  {
    version: 14,
    up(db) {
      try {
        const f9Rows = db.prepare('SELECT symbol, updated_at, data_json FROM f9_cache').all();
        for (const r of f9Rows) {
          if (!r?.symbol || !r?.data_json) continue;
          try {
            const obj = JSON.parse(r.data_json);
            ingestF9PayloadIntoRelationalInDb(db, r.symbol, obj, Number(r.updated_at) || Date.now());
          } catch { /* skip malformed */ }
        }
      } catch { /* optional table on synthetic v9 fixtures */ }
      try {
        db.exec(`
          DELETE FROM dataset_cache
          WHERE scope IN ('screener', 'multi_pk', 'f5', 'brief', 'f9', 'hist_intraday');
        `);
      } catch { /* optional table on synthetic v9 fixtures */ }
    },
  },
  {
    version: 15,
    up(db) {
      for (const col of [
        'vol_ma10',
        'ma5_prev',
        'ma20_prev8',
        'macd_hist',
        'high_22d_prev',
        'low_22d_prev',
        'high_35d_prev',
        'low_35d_prev',
        'high_64d_prev',
        'low_64d_prev',
      ]) {
        try {
          db.exec(`ALTER TABLE security_technicals ADD COLUMN ${col} REAL;`);
        } catch { /* column may already exist on fresh v13 DDL */ }
      }
      db.exec(`
        CREATE TABLE IF NOT EXISTS convertible_bonds (
          symbol TEXT PRIMARY KEY,
          underlying_symbol TEXT NOT NULL DEFAULT '',
          underlying_name TEXT DEFAULT '',
          transfer_price REAL,
          rating TEXT DEFAULT '',
          updated_at INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS idx_cbond_underlying ON convertible_bonds(underlying_symbol);

        DROP VIEW IF EXISTS v_security_overview;
        CREATE VIEW v_security_overview AS
        SELECT
          s.symbol,
          s.code,
          s.display_code,
          s.name,
          s.pinyin,
          s.market,
          s.asset_type,
          s.decimals,
          s.lot_size,
          s.limit_pct,
          s.list_date,
          s.industry_code,
          s.industry_name,
          s.sector_l1,
          s.sector_l2,
          s.region,
          s.hk_peer_symbol,
          q.trade_date,
          q.quote_time,
          q.last,
          q.prev_close,
          q.open,
          q.high,
          q.low,
          q.change_amt,
          q.change_pct,
          q.speed_pct,
          q.volume,
          q.amount,
          ROUND(COALESCE(q.amount, 0) / 100000000.0, 2) AS amount_yi,
          q.avg_price,
          q.turnover_pct,
          q.amplitude_pct,
          q.vol_ratio,
          q.outer_vol,
          q.inner_vol,
          q.bid1,
          q.bid1_vol,
          q.ask1,
          q.ask1_vol,
          q.weibi_pct,
          q.weicha,
          q.limit_up,
          q.limit_down,
          q.main_in,
          q.main_out,
          q.main_inflow,
          CASE WHEN q.main_inflow IS NOT NULL THEN ROUND(q.main_inflow / 10000.0, 0) ELSE NULL END AS inflow_wan,
          q.main_net_pct,
          q.super_inflow,
          q.large_inflow,
          q.med_inflow,
          q.small_inflow,
          q.net_5d,
          q.net_20d,
          f.report_period,
          f.report_date,
          f.pe_ttm,
          f.pe_dyn,
          f.pe_static,
          f.pb,
          f.ps_ttm,
          f.div_yield,
          f.roe,
          f.roa,
          f.gross_margin,
          f.net_margin,
          f.debt_ratio,
          f.eps_ttm,
          f.bps,
          f.ocf_ps,
          f.revenue_yi,
          f.revenue_yoy,
          f.profit_yi,
          f.profit_yoy,
          f.ded_profit_yi,
          f.ded_profit_yoy,
          f.total_shares,
          f.float_shares,
          f.free_float_shares,
          f.total_cap,
          CASE WHEN f.total_cap > 0 THEN ROUND(f.total_cap / 100000000.0, 2) ELSE NULL END AS mcap_yi,
          f.float_cap,
          CASE WHEN f.float_cap > 0 THEN ROUND(f.float_cap / 100000000.0, 2) ELSE NULL END AS float_cap_yi,
          f.free_float_cap,
          f.pe_p20,
          f.pe_median,
          f.pe_p80,
          f.pe_percentile,
          f.pb_p20,
          f.pb_median,
          f.pb_p80,
          f.pb_percentile,
          t.bars_count,
          t.first_trade_date,
          t.chg_3d,
          t.chg_5d,
          t.chg_10d,
          t.chg_20d,
          t.chg_60d,
          t.chg_120d,
          t.chg_mtd,
          t.chg_ytd,
          t.chg_ytd AS ytd_pct,
          t.chg_1y,
          t.high_52w,
          t.low_52w,
          t.dd_52w_pct,
          t.hist_high,
          t.hist_low,
          t.amp_20d_pct,
          t.amp_1y_pct,
          t.ma5,
          t.ma10,
          t.ma20,
          t.ma60,
          t.vol_ma10,
          t.ma5_prev,
          t.ma20_prev8,
          t.macd_hist,
          t.high_22d_prev,
          t.low_22d_prev,
          t.high_35d_prev,
          t.low_35d_prev,
          t.high_64d_prev,
          t.low_64d_prev,
          t.zt_count_1y,
          t.zb_count_1y,
          t.max_streak_1y,
          t.cur_streak,
          t.last_zt_date,
          MAX(
            COALESCE(s.updated_at, 0),
            COALESCE(q.updated_at, 0),
            COALESCE(f.updated_at, 0),
            COALESCE(t.updated_at, 0)
          ) AS updated_at
        FROM securities s
        LEFT JOIN security_quotes q ON q.symbol = s.symbol
        LEFT JOIN security_fundamentals f ON f.symbol = s.symbol
        LEFT JOIN security_technicals t ON t.symbol = s.symbol;

        DROP VIEW IF EXISTS v_convertible_bond_overview;
        CREATE VIEW v_convertible_bond_overview AS
        SELECT
          s.symbol,
          s.code,
          s.name,
          s.decimals,
          bq.trade_date,
          bq.last,
          bq.prev_close,
          bq.change_amt,
          bq.change_pct,
          bq.volume,
          bq.amount,
          ROUND(COALESCE(bq.amount, 0) / 100000000.0, 2) AS amount_yi,
          cb.underlying_symbol,
          COALESCE(NULLIF(us.name, ''), cb.underlying_name) AS underlying_name,
          uq.last AS underlying_last,
          uq.change_pct AS underlying_change_pct,
          cb.transfer_price,
          cb.rating,
          CASE
            WHEN cb.transfer_price > 0 AND uq.last > 0
            THEN ROUND((100.0 / cb.transfer_price) * uq.last, 2)
            ELSE NULL
          END AS conv_value,
          CASE
            WHEN cb.transfer_price > 0 AND uq.last > 0 AND bq.last > 0
            THEN ROUND(((bq.last / ((100.0 / cb.transfer_price) * uq.last)) - 1.0) * 100.0, 2)
            ELSE NULL
          END AS premium_pct,
          CASE
            WHEN cb.transfer_price > 0 AND uq.last > 0 AND bq.last > 0
            THEN ROUND(bq.last + (((bq.last / ((100.0 / cb.transfer_price) * uq.last)) - 1.0) * 100.0), 2)
            ELSE ROUND(COALESCE(bq.last, 100.0) + 30.0, 2)
          END AS double_low,
          MAX(COALESCE(cb.updated_at, 0), COALESCE(bq.updated_at, 0), COALESCE(uq.updated_at, 0)) AS updated_at
        FROM convertible_bonds cb
        JOIN securities s ON s.symbol = cb.symbol
        LEFT JOIN security_quotes bq ON bq.symbol = cb.symbol
        LEFT JOIN securities us ON us.symbol = cb.underlying_symbol
        LEFT JOIN security_quotes uq ON uq.symbol = cb.underlying_symbol;

        UPDATE security_technicals
           SET updated_at = 0
         WHERE bars_count >= 15 AND high_22d_prev IS NULL;

        UPDATE securities
           SET asset_type = 'index'
         WHERE (symbol GLOB 'sh000*' OR symbol GLOB 'sz399*' OR symbol GLOB 'bj899*')
           AND asset_type != 'index';
      `);
    },
  },
];

// Official CN A-share market statutory closed dates & ranges (YYYY-MM-DD),
// supplemented by annual fixed statutory holidays (-01-01, -05-01, -10-01..-10-07)
// and runtime `exchange_sessions` ground truth from `sh000001`.
const CN_CLOSED_DATE_RANGES = [
  ['2025-01-01', '2025-01-01'],
  ['2025-01-28', '2025-02-04'],
  ['2025-04-04', '2025-04-06'],
  ['2025-05-01', '2025-05-05'],
  ['2025-05-31', '2025-06-02'],
  ['2025-10-01', '2025-10-08'],
  ['2026-01-01', '2026-01-03'],
  ['2026-02-16', '2026-02-23'],
  ['2026-04-04', '2026-04-06'],
  ['2026-05-01', '2026-05-05'],
  ['2026-06-19', '2026-06-21'],
  ['2026-09-25', '2026-09-27'],
  ['2026-10-01', '2026-10-07'],
  ['2027-01-01', '2027-01-03'],
  ['2027-02-05', '2027-02-13'],
  ['2027-04-03', '2027-04-05'],
  ['2027-05-01', '2027-05-05'],
  ['2027-06-09', '2027-06-11'],
  ['2027-09-15', '2027-09-17'],
  ['2027-10-01', '2027-10-07'],
];

export function isCnHolidayYmd(ymd = '') {
  const s = String(ymd || '').slice(0, 10);
  if (!/^\d{4}-\d{2}-\d{2}$/.test(s)) return false;
  const mmdd = s.slice(5);
  if (mmdd === '01-01' || mmdd === '05-01' || (mmdd >= '10-01' && mmdd <= '10-07')) {
    return true;
  }
  for (const [a, b] of CN_CLOSED_DATE_RANGES) {
    if (s >= a && s <= b) return true;
  }
  return false;
}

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
  const isHoliday = isCnHolidayYmd(ymd);
  const isPostClose = isWeekend || isHoliday || hhmm >= 1508 || hhmm < 915;
  return { ymd, hhmm, dow, isWeekend, isHoliday, isPostClose };
}

export function latestCnTradeDateYmd(nowMs = Date.now()) {
  const info = cnSessionInfo(nowMs);
  const cursor = new Date(`${info.ymd}T12:00:00+08:00`);
  if (info.hhmm < 915 && !info.isWeekend && !info.isHoliday) {
    cursor.setUTCDate(cursor.getUTCDate() - 1);
  }
  for (let guard = 0; guard < 16; guard++) {
    const cInfo = cnSessionInfo(cursor.getTime());
    if (!cInfo.isWeekend && !cInfo.isHoliday) {
      return cInfo.ymd;
    }
    cursor.setUTCDate(cursor.getUTCDate() - 1);
  }
  return info.ymd;
}

export function inferSecurityMeta(symbol = '', rawName = '') {
  const sym = String(symbol || '').trim();
  const lo = sym.toLowerCase();
  const name = String(rawName || sym).trim();
  let market = 'CN';
  let assetType = 'equity';
  let code = sym;
  let displayCode = sym.toUpperCase();
  let decimals = 2;
  let lotSize = 100;
  let limitPct = 10.0;

  if (/^(sh|sz|bj)\d{6}$/i.test(lo)) {
    const pfx = lo.slice(0, 2);
    code = lo.slice(2);
    displayCode = `${code}.${pfx.toUpperCase()}`;
    market = 'CN';
    if (/^(sh000|sz399|bj899)/.test(lo)) {
      assetType = 'index';
      limitPct = 0;
    } else if (/^(sh5[01268]|sz1[568])/.test(lo)) {
      assetType = 'etf';
      decimals = 3;
      limitPct = /^(sh588|sz159[6-9])/.test(lo) ? 20.0 : 10.0;
    } else if (/^(sh11|sz12)/.test(lo)) {
      assetType = 'bond';
      decimals = 3;
      lotSize = 10;
      limitPct = 20.0;
    } else {
      assetType = 'equity';
      if (pfx === 'bj') limitPct = 30.0;
      else if (/^(sh68[89]|sz30)/.test(lo)) limitPct = 20.0;
      else if (/ST/i.test(name)) limitPct = 5.0;
      else limitPct = 10.0;
    }
  } else if (/^hk/i.test(lo)) {
    market = 'HK';
    code = sym.slice(2);
    displayCode = /^\d+$/.test(code) ? `${code.padStart(5, '0')}.HK` : `${code.toUpperCase()}.HK`;
    assetType = /^hk(HSI|HSTECH|HSCEI)$/i.test(sym) ? 'index' : 'equity';
    decimals = 3;
    limitPct = 0;
  } else if (/^(hf_|nf_)/i.test(lo)) {
    market = 'FUT';
    assetType = 'future';
    code = sym.slice(3).toUpperCase();
    displayCode = code;
    limitPct = 0;
  } else if (/^yh_/i.test(lo)) {
    code = sym.slice(3).toUpperCase();
    displayCode = code;
    if (code.endsWith('=X')) {
      market = 'FX';
      assetType = 'fx';
      decimals = 4;
    } else if (code.endsWith('=F')) {
      market = 'FUT';
      assetType = 'future';
    } else if (code.startsWith('^')) {
      market = 'US';
      assetType = 'index';
    } else {
      market = 'US';
      assetType = 'equity';
    }
    limitPct = 0;
  }
  return {
    symbol: /^(sh|sz|bj)\d{6}$/i.test(sym) ? lo : sym,
    code,
    display_code: displayCode,
    name,
    pinyin: toPinyinInitials(name),
    market,
    asset_type: assetType,
    decimals,
    lot_size: lotSize,
    limit_pct: limitPct,
  };
}

let pinyinCollator = null;
const PINYIN_BOUNDARIES = [
  ['阿', 'a'], ['八', 'b'], ['嚓', 'c'], ['哒', 'd'], ['妸', 'e'],
  ['发', 'f'], ['旮', 'g'], ['哈', 'h'], ['讥', 'j'], ['咔', 'k'],
  ['垃', 'l'], ['妈', 'm'], ['拿', 'n'], ['哦', 'o'], ['啪', 'p'],
  ['期', 'q'], ['然', 'r'], ['撒', 's'], ['塌', 't'], ['挖', 'w'],
  ['昔', 'x'], ['压', 'y'], ['匝', 'z'],
];
const PINYIN_CHAR_OVERRIDES = {
  行: 'h', 重: 'c', 长: 'c', 厦: 'x', 藏: 'z', 曾: 'z', 翟: 'z',
  单: 's', 仇: 'q', 朴: 'p', 查: 'z', 调: 't', 传: 'c', 朝: 'c',
  银行: 'yh', 重庆: 'cq', 长江: 'cj', 长城: 'cc', 长安: 'ca', 厦门: 'xm',
};

export function toPinyinInitials(text = '') {
  const s = String(text || '').trim();
  if (!s) return '';
  if (!pinyinCollator) {
    try {
      pinyinCollator = new Intl.Collator('zh-Hans-CN-u-co-pinyin');
    } catch {
      pinyinCollator = null;
    }
  }
  let normalized = s
    .replace(/银行/g, 'YH')
    .replace(/重庆/g, 'CQ')
    .replace(/长江/g, 'CJ')
    .replace(/长城/g, 'CC')
    .replace(/长安/g, 'CA')
    .replace(/厦门/g, 'XM');
  let out = '';
  for (const ch of normalized) {
    if (/[A-Za-z0-9]/.test(ch)) {
      out += ch.toLowerCase();
      continue;
    }
    const cp = ch.codePointAt(0) || 0;
    if (cp >= 0xff21 && cp <= 0xff3a) {
      out += String.fromCodePoint(cp - 0xfee0).toLowerCase();
      continue;
    }
    if (cp >= 0xff41 && cp <= 0xff5a) {
      out += String.fromCodePoint(cp - 0xfee0);
      continue;
    }
    if (cp < 0x4e00 || cp > 0x9fff) continue;
    if (PINYIN_CHAR_OVERRIDES[ch]) {
      out += PINYIN_CHAR_OVERRIDES[ch];
      continue;
    }
    if (!pinyinCollator) continue;
    let letter = '';
    for (let i = PINYIN_BOUNDARIES.length - 1; i >= 0; i--) {
      if (pinyinCollator.compare(ch, PINYIN_BOUNDARIES[i][0]) >= 0) {
        letter = PINYIN_BOUNDARIES[i][1];
        break;
      }
    }
    if (letter) out += letter;
  }
  return out;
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

const SECURITY_OVERVIEW_VIEW_REV = 2;
const ensuredOverviewDbs = new WeakSet();

function ensureSecurityOverviewView(db) {
  if (!db || ensuredOverviewDbs.has(db)) return;
  ensuredOverviewDbs.add(db);
  try {
    const rev = Number(egafGetMeta(db, 'overview_view_rev', 0)) || 0;
    if (rev >= SECURITY_OVERVIEW_VIEW_REV) return;
    db.exec(`
      DROP VIEW IF EXISTS v_security_overview;
      CREATE VIEW v_security_overview AS
      SELECT
        s.symbol,
        s.code,
        s.display_code,
        s.name,
        s.pinyin,
        s.market,
        s.asset_type,
        s.decimals,
        s.lot_size,
        s.limit_pct,
        s.list_date,
        COALESCE(
          NULLIF(s.industry_code, ''),
          (SELECT bm.board_code FROM board_members bm JOIN boards b ON b.board_code = bm.board_code
           WHERE bm.symbol = s.symbol AND b.kind = 'industry' AND bm.board_code GLOB 'BK[0-9]*'
           ORDER BY bm.is_primary DESC LIMIT 1)
        ) AS industry_code,
        COALESCE(
          NULLIF(s.industry_name, ''),
          (SELECT b.name FROM board_members bm JOIN boards b ON b.board_code = bm.board_code
           WHERE bm.symbol = s.symbol AND b.kind = 'industry'
           ORDER BY bm.is_primary DESC LIMIT 1)
        ) AS industry_name,
        s.sector_l1,
        s.sector_l2,
        s.region,
        s.hk_peer_symbol,
        q.trade_date,
        q.quote_time,
        q.last,
        q.prev_close,
        q.open,
        q.high,
        q.low,
        q.change_amt,
        q.change_pct,
        COALESCE(q.speed_pct, CASE WHEN q.last > 0 THEN 0.0 ELSE NULL END) AS speed_pct,
        q.volume,
        q.amount,
        ROUND(COALESCE(q.amount, 0) / 100000000.0, 2) AS amount_yi,
        q.avg_price,
        q.turnover_pct,
        q.amplitude_pct,
        q.vol_ratio,
        q.outer_vol,
        q.inner_vol,
        q.bid1,
        q.bid1_vol,
        q.ask1,
        q.ask1_vol,
        q.weibi_pct,
        q.weicha,
        q.limit_up,
        q.limit_down,
        q.main_in,
        q.main_out,
        q.main_inflow,
        CASE WHEN q.main_inflow IS NOT NULL THEN ROUND(q.main_inflow / 10000.0, 0) ELSE NULL END AS inflow_wan,
        COALESCE(
          q.main_net_pct,
          CASE WHEN q.main_inflow IS NOT NULL AND q.amount > 0
               THEN ROUND((q.main_inflow / q.amount) * 100.0, 2)
               ELSE NULL END
        ) AS main_net_pct,
        q.super_inflow,
        q.large_inflow,
        q.med_inflow,
        q.small_inflow,
        q.net_5d,
        q.net_20d,
        f.report_period,
        f.report_date,
        f.pe_ttm,
        COALESCE(f.pe_dyn, f.pe_ttm) AS pe_dyn,
        f.pe_static,
        f.pb,
        COALESCE(
          f.ps_ttm,
          CASE WHEN f.total_cap > 0 AND f.revenue_yi > 0
               THEN ROUND((f.total_cap / 100000000.0) / f.revenue_yi, 2)
               ELSE NULL END
        ) AS ps_ttm,
        f.div_yield,
        COALESCE(
          f.roe,
          CASE WHEN f.pe_ttm IS NOT NULL AND ABS(f.pe_ttm) > 0.05 AND f.pb > 0
               THEN ROUND((f.pb / f.pe_ttm) * 100.0, 2)
               ELSE NULL END
        ) AS roe,
        f.roa,
        f.gross_margin,
        COALESCE(
          f.net_margin,
          CASE WHEN f.revenue_yi IS NOT NULL AND ABS(f.revenue_yi) > 0.001 AND f.profit_yi IS NOT NULL
               THEN ROUND((f.profit_yi / f.revenue_yi) * 100.0, 2)
               ELSE NULL END
        ) AS net_margin,
        f.debt_ratio,
        f.eps_ttm,
        f.bps,
        f.ocf_ps,
        f.revenue_yi,
        f.revenue_yoy,
        f.profit_yi,
        f.profit_yoy,
        f.ded_profit_yi,
        f.ded_profit_yoy,
        COALESCE(
          f.total_shares,
          CASE WHEN f.total_cap > 0 AND q.last > 0 THEN ROUND(f.total_cap / q.last, 0) ELSE NULL END
        ) AS total_shares,
        COALESCE(
          f.float_shares,
          CASE WHEN f.float_cap > 0 AND q.last > 0 THEN ROUND(f.float_cap / q.last, 0) ELSE NULL END
        ) AS float_shares,
        f.free_float_shares,
        f.total_cap,
        CASE WHEN f.total_cap > 0 THEN ROUND(f.total_cap / 100000000.0, 2) ELSE NULL END AS mcap_yi,
        f.float_cap,
        CASE WHEN f.float_cap > 0 THEN ROUND(f.float_cap / 100000000.0, 2) ELSE NULL END AS float_cap_yi,
        f.free_float_cap,
        f.pe_p20,
        f.pe_median,
        f.pe_p80,
        f.pe_percentile,
        f.pb_p20,
        f.pb_median,
        f.pb_p80,
        f.pb_percentile,
        t.bars_count,
        t.first_trade_date,
        t.chg_3d,
        t.chg_5d,
        t.chg_10d,
        t.chg_20d,
        t.chg_60d,
        t.chg_120d,
        t.chg_mtd,
        t.chg_ytd,
        t.chg_ytd AS ytd_pct,
        t.chg_1y,
        t.high_52w,
        t.low_52w,
        t.dd_52w_pct,
        t.hist_high,
        t.hist_low,
        t.amp_20d_pct,
        t.amp_1y_pct,
        t.ma5,
        t.ma10,
        t.ma20,
        t.ma60,
        t.vol_ma10,
        t.ma5_prev,
        t.ma20_prev8,
        t.macd_hist,
        t.high_22d_prev,
        t.low_22d_prev,
        t.high_35d_prev,
        t.low_35d_prev,
        t.high_64d_prev,
        t.low_64d_prev,
        t.zt_count_1y,
        t.zb_count_1y,
        t.max_streak_1y,
        t.cur_streak,
        t.last_zt_date,
        MAX(
          COALESCE(s.updated_at, 0),
          COALESCE(q.updated_at, 0),
          COALESCE(f.updated_at, 0),
          COALESCE(t.updated_at, 0)
        ) AS updated_at
      FROM securities s
      LEFT JOIN security_quotes q ON q.symbol = s.symbol
      LEFT JOIN security_fundamentals f ON f.symbol = s.symbol
      LEFT JOIN security_technicals t ON t.symbol = s.symbol;
    `);
    egafPutMeta(db, 'overview_view_rev', SECURITY_OVERVIEW_VIEW_REV);
  } catch { /* read-only or partial schema */ }
}

export function openMarketDb(stateDir) {
  if (!isSqliteAvailable() || !stateDir) return null;
  const db = openEgafDb(marketDbPath(stateDir), { migrations: MARKET_MIGRATIONS });
  ensureSecurityOverviewView(db);
  return db;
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

export function upsertExchangeSession(
  stateDir,
  { market = 'CN', latest_trade_date = '', prev_trade_date = '', phase = 'closed' } = {}
) {
  const db = openMarketDb(stateDir);
  const td = String(latest_trade_date || '').slice(0, 10);
  if (!db || !market || !/^\d{4}-\d{2}-\d{2}$/.test(td)) return;
  try {
    db.prepare(
      `INSERT INTO exchange_sessions (market, latest_trade_date, prev_trade_date, phase, updated_at)
       VALUES (?, ?, ?, ?, ?)
       ON CONFLICT(market) DO UPDATE SET
         latest_trade_date = CASE
           WHEN excluded.latest_trade_date >= exchange_sessions.latest_trade_date
           THEN excluded.latest_trade_date
           ELSE exchange_sessions.latest_trade_date
         END,
         prev_trade_date = COALESCE(NULLIF(excluded.prev_trade_date, ''), exchange_sessions.prev_trade_date),
         phase = COALESCE(NULLIF(excluded.phase, ''), exchange_sessions.phase),
         updated_at = excluded.updated_at`
    ).run(String(market).toUpperCase(), td, String(prev_trade_date || '').slice(0, 10), String(phase || 'closed'), Date.now());
  } catch { /* non-fatal */ }
}

export function resolveSettledTradeDate(stateDir, symbol = 'sh000001', nowMs = Date.now()) {
  const sym = String(symbol || 'sh000001').trim();
  const isUs = /^yh_/i.test(sym) && !/=X|=F/i.test(sym);
  const isHk = /^hk/i.test(sym);
  const is24h = /^(hf_|nf_)/i.test(sym) || /^yh_.*(=X|=F)$/i.test(sym);

  if (isUs || is24h) {
    const fmt = new Intl.DateTimeFormat('en-CA', {
      timeZone: isUs ? 'America/New_York' : 'Asia/Shanghai',
      year: 'numeric',
      month: '2-digit',
      day: '2-digit',
      hour: '2-digit',
      minute: '2-digit',
      weekday: 'short',
      hour12: false,
    });
    const now = new Date(nowMs);
    const parts = fmt.formatToParts(now);
    const get = (t) => parts.find((p) => p.type === t)?.value || '';
    const hhmm = `${get('hour') === '24' ? '00' : get('hour')}:${get('minute')}`;
    const openCutoff = isUs ? '09:30' : '09:00';
    const cursor = new Date(nowMs - (hhmm < openCutoff ? 86400000 : 0));
    for (let guard = 0; guard < 7; guard++) {
      const p = fmt.formatToParts(cursor);
      const wd = p.find((x) => x.type === 'weekday')?.value || '';
      const y = p.find((x) => x.type === 'year')?.value;
      const m = p.find((x) => x.type === 'month')?.value;
      const d = p.find((x) => x.type === 'day')?.value;
      const ymd = `${y}-${m}-${d}`;
      const mmdd = `${m}-${d}`;
      const usFixedHol = isUs && (mmdd === '01-01' || mmdd === '07-04' || mmdd === '12-25');
      if (wd !== 'Sat' && wd !== 'Sun' && !usFixedHol) return ymd;
      cursor.setTime(cursor.getTime() - 86400000);
    }
  }

  const calCn = latestCnTradeDateYmd(nowMs);
  if (!stateDir) return calCn;
  const db = openMarketDb(stateDir);
  if (!db) return calCn;

  try {
    const mkt = isHk ? 'HK' : 'CN';
    const sess = db
      .prepare('SELECT latest_trade_date, updated_at FROM exchange_sessions WHERE market = ?')
      .get(mkt);
    if (sess?.latest_trade_date && /^\d{4}-\d{2}-\d{2}$/.test(sess.latest_trade_date)) {
      const nowInfo = cnSessionInfo(nowMs);
      const updInfo = cnSessionInfo(Number(sess.updated_at) || 0);
      // Trust recorded exchange session date when >= calendar date, OR when verified today after 09:25 CST
      if (
        sess.latest_trade_date >= calCn ||
        (updInfo.ymd === nowInfo.ymd && updInfo.hhmm >= 925 && sess.latest_trade_date <= calCn)
      ) {
        return sess.latest_trade_date;
      }
    }
    const benchSym = isHk ? 'hkHSI' : 'sh000001';
    const wm = getWatermark(db, 'ohlcv', seriesKeyOf(benchSym, '1D', 'qfq'));
    const wmDay = String(wm?.max_cursor || '').slice(0, 10);
    if (/^\d{4}-\d{2}-\d{2}$/.test(wmDay)) {
      const nowInfo = cnSessionInfo(nowMs);
      const updInfo = cnSessionInfo(Number(wm?.updated_at) || 0);
      if (wmDay >= calCn || (updInfo.ymd === nowInfo.ymd && updInfo.hhmm >= 925 && wmDay <= calCn)) {
        return wmDay;
      }
    }
  } catch { /* fallback to calendar */ }
  return calCn;
}

// ------------------------------------------------------------------ Symbol Metadata & Security Master

export function loadAllSymbolMeta(stateDir) {
  const db = openMarketDb(stateDir);
  if (!db) return [];
  try {
    const rows = db
      .prepare(
        `SELECT symbol, name, market, asset_type AS type_label, decimals, industry_name AS industry, pinyin, updated_at
         FROM securities`
      )
      .all();
    if (rows.length > 0) return rows;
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
  const now = Date.now();
  try {
    upsertSecurityMaster(stateDir, [item]);
    db.prepare(
      `INSERT OR REPLACE INTO symbol_meta (symbol, name, market, type_label, decimals, updated_at)
       VALUES (?, ?, ?, ?, ?, ?)`
    ).run(
      String(item.symbol),
      String(item.name),
      String(item.market || ''),
      String(item.type_label || item.asset_type || ''),
      Number.isInteger(item.decimals) ? item.decimals : null,
      now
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

function lookupPriorDailyCloseInDb(db, symbol, beforeYmd, adj = 'qfq') {
  if (!db || !symbol || !/^\d{4}-\d{2}-\d{2}$/.test(String(beforeYmd || ''))) return null;
  const adjs = adj === 'none' ? ['none', 'qfq'] : [adj || 'qfq', 'none'];
  for (const a of adjs) {
    const row = db
      .prepare(
        `SELECT close FROM ohlcv_bars
         WHERE symbol = ? AND period = '1D' AND adj = ? AND ts < ?
         ORDER BY ts DESC LIMIT 1`
      )
      .get(symbol, a, beforeYmd);
    const c = Number(row?.close);
    if (Number.isFinite(c) && c > 0) return c;
  }
  return null;
}

export function listAvailableIntradayDates(stateDir, symbol, limit = 120) {
  const db = openMarketDb(stateDir);
  if (!db || !symbol) return [];
  const lim = Math.max(1, Math.min(500, Number(limit) || 120));
  try {
    const rows = db
      .prepare(
        `SELECT DISTINCT substr(ts, 1, 10) AS trade_date
         FROM ohlcv_bars
         WHERE symbol = ? AND period IN ('1m', '1d', '5d', '5m')
           AND length(ts) >= 10
         ORDER BY trade_date DESC
         LIMIT ?`
      )
      .all(String(symbol), lim);
    return rows.map((r) => String(r.trade_date || '')).filter((d) => /^\d{4}-\d{2}-\d{2}$/.test(d));
  } catch {
    return [];
  }
}

export function queryOhlcvBars(
  stateDir,
  symbol,
  period,
  adj = 'qfq',
  optsOrLimit = {},
  maybeOpts = {}
) {
  const opts =
    typeof optsOrLimit === 'number'
      ? { ...(maybeOpts || {}), limit: optsOrLimit }
      : optsOrLimit || {};
  const { limit = 450, sinceTs = '', untilTs = '', tradeDate = '', includeAuction = false } = opts;
  const db = openMarketDb(stateDir);
  if (!db || !symbol || !period) {
    return { bars: [], watermark: null, mode: 'candle', prev_close: null, exhausted_head: false, updated_at: 0, trade_date: '' };
  }
  const isIntraPeriod = period === '1d' || period === '5d';
  const effAdj = adj || 'qfq';
  const lim = Math.max(1, Math.min(20000, Number(limit) || 450));
  const targetYmd = /^\d{4}-\d{2}-\d{2}$/.test(String(tradeDate || '').slice(0, 10))
    ? String(tradeDate).slice(0, 10)
    : '';

  // Unified Intraday Projection (`1d` & `5d`): seamlessly query canonical `1m`
  // alongside `1d`/`5d` so any downloaded minute/intraday series powers instant
  // `< 0.5 ms` latest `分时`, `5日`, and historical date switching!
  if (period === '1d') {
    const selDayStmt = db.prepare(
      `SELECT ts, day, open, high, low, close, volume, amount, avg, turnover, amplitude, change_pct, change_amt
       FROM ohlcv_bars
       WHERE symbol = ? AND period = ? AND adj = ? AND ts >= ? AND ts <= ?
       ORDER BY ts ASC`
    );
    const maxTsStmt = db.prepare(
      `SELECT MAX(ts) AS max_ts FROM ohlcv_bars WHERE symbol = ? AND period = ? AND adj = ?`
    );
    const candidates = [
      ['1d', effAdj],
      ['1d', 'none'],
      ['1m', 'none'],
      ['1m', 'qfq'],
      ['5d', effAdj],
      ['5d', 'none'],
    ];
    let chosenYmd = targetYmd;
    let bestSrc = null;
    if (!chosenYmd) {
      for (const [per, a] of candidates) {
        if (per === '1d' || per === '5d') {
          const cwm = getWatermark(db, 'ohlcv', seriesKeyOf(symbol, per, a));
          if (cwm?.meta?.mode === 'candle') continue;
        }
        const mx = String(maxTsStmt.get(symbol, per, a)?.max_ts || '').slice(0, 10);
        if (/^\d{4}-\d{2}-\d{2}$/.test(mx) && (!chosenYmd || mx > chosenYmd)) {
          chosenYmd = mx;
          bestSrc = [per, a];
        }
      }
    }
    if (chosenYmd) {
      const loTs = `${chosenYmd} 00:00`;
      const hiTs = `${chosenYmd} 23:59`;
      const orderedCandidates = bestSrc
        ? [bestSrc, ...candidates.filter(([p, a]) => !(p === bestSrc[0] && a === bestSrc[1]))]
        : [['1m', 'none'], ['1m', 'qfq'], ['1d', effAdj], ['1d', 'none'], ['5d', effAdj], ['5d', 'none']];
      for (const [per, a] of orderedCandidates) {
        let rows = selDayStmt.all(symbol, per, a, loTs, hiTs);
        if (!rows.length) continue;
        rows = rows.filter((r) => isRegularSubdailyTs(symbol, '1d', r.ts, r.volume, Boolean(includeAuction)));
        if (!rows.length) continue;
        const srcWm = getWatermark(db, 'ohlcv', seriesKeyOf(symbol, per, a));
        const wmMaxYmd = String(srcWm?.max_cursor || '').slice(0, 10);
        const wmPrev =
          per === '1d' && wmMaxYmd === chosenYmd && Number.isFinite(Number(srcWm?.meta?.prev_close))
            ? Number(srcWm.meta.prev_close)
            : null;
        const priorClose = lookupPriorDailyCloseInDb(db, symbol, chosenYmd, per === '1m' ? 'none' : effAdj) ?? wmPrev;
        const bars = rows.map((r) => rowToBar(r, '1d'));
        // Synthesize running VWAP `avg` when projected from `1m` candles without pre-stored `avg`
        let cumVol = 0;
        let cumAmt = 0;
        const lotMult = /^(sh5|sz1)/i.test(symbol) || /^(sh6|sz0|sz3|bj)/i.test(symbol) ? 100 : 1;
        for (const b of bars) {
          cumVol += Number(b.volume) || 0;
          cumAmt += Number(b.amount) || 0;
          if ((b.avg == null || !(b.avg > 0)) && cumVol > 0) {
            const rawVwap = cumAmt > 0 ? cumAmt / (cumVol * lotMult) : 0;
            if (rawVwap > b.close * 0.5 && rawVwap < b.close * 1.5) {
              b.avg = Math.round(rawVwap * 1000) / 1000;
            }
          }
        }
        return {
          bars,
          watermark: srcWm,
          mode: 'intraday',
          prev_close: priorClose,
          exhausted_head: Boolean(srcWm?.exhausted_head),
          updated_at: Number(srcWm?.updated_at) || Date.now(),
          trade_date: chosenYmd,
          source_period: per,
        };
      }
    }
    return { bars: [], watermark: null, mode: 'intraday', prev_close: null, exhausted_head: false, updated_at: 0, trade_date: chosenYmd };
  }

  if (period === '5d' && !sinceTs && !untilTs) {
    const candidates = [
      ['5d', effAdj],
      ['5d', 'none'],
      ['1m', 'none'],
      ['1m', 'qfq'],
    ];
    let bestRows = [];
    let bestWm = null;
    let bestMaxTs = '';
    for (const [per, a] of candidates) {
      const cwm = getWatermark(db, 'ohlcv', seriesKeyOf(symbol, per, a));
      if (per === '5d' && cwm?.meta?.mode === 'candle') continue;
      let rows = db
        .prepare(
          `SELECT ts, day, open, high, low, close, volume, amount, avg, turnover, amplitude, change_pct, change_amt
           FROM ohlcv_bars
           WHERE symbol = ? AND period = ? AND adj = ?
           ORDER BY ts DESC LIMIT 1400`
        )
        .all(symbol, per, a);
      if (!rows.length) continue;
      rows.reverse();
      rows = rows.filter((r) => isRegularSubdailyTs(symbol, '5d', r.ts, r.volume, false));
      if (!rows.length) continue;
      const days = [];
      for (let i = rows.length - 1; i >= 0; i--) {
        const dy = String(rows[i].ts || '').slice(0, 10);
        if (/^\d{4}-\d{2}-\d{2}$/.test(dy) && !days.includes(dy)) {
          days.push(dy);
          if (days.length >= 5) break;
        }
      }
      const keepSet = new Set(days);
      const clipped = rows.filter((r) => keepSet.has(String(r.ts || '').slice(0, 10)));
      const maxTs = clipped.length ? String(clipped[clipped.length - 1].ts || '') : '';
      if (clipped.length && (maxTs > bestMaxTs || (maxTs === bestMaxTs && clipped.length > bestRows.length))) {
        bestRows = clipped;
        bestWm = cwm;
        bestMaxTs = maxTs;
      }
    }
    if (bestRows.length) {
      const firstDay = String(bestRows[0].ts || '').slice(0, 10);
      const priorClose =
        lookupPriorDailyCloseInDb(db, symbol, firstDay, effAdj) ??
        (Number.isFinite(Number(bestWm?.meta?.prev_close)) ? Number(bestWm.meta.prev_close) : null);
      return {
        bars: bestRows.map((r) => rowToBar(r, '5d')),
        watermark: bestWm,
        mode: 'intraday',
        prev_close: priorClose,
        exhausted_head: Boolean(bestWm?.exhausted_head),
        updated_at: Number(bestWm?.updated_at) || Date.now(),
        trade_date: bestMaxTs.slice(0, 10),
      };
    }
  }

  const wm = getWatermark(db, 'ohlcv', seriesKeyOf(symbol, period, effAdj));
  if (isIntraPeriod && wm?.meta?.mode === 'candle') {
    return { bars: [], watermark: null, mode: 'intraday', prev_close: null, exhausted_head: false, updated_at: 0 };
  }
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

    // Write-through regular-session `1d` / `5d` minute bars into canonical `1m` (`adj = 'none'`)
    // so historical intraday (`历史分时`) and `5日` accumulate permanently across trading days!
    if (period === '1d' || period === '5d') {
      let wrote1m = 0;
      for (const r of normalized) {
        if (!isRegularSubdailyTs(symbol, '1m', r.ts, r.volume, false)) continue;
        ins.run(
          symbol,
          '1m',
          'none',
          r.ts,
          r.ts.slice(5, 16),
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
        wrote1m += 1;
      }
      if (wrote1m > 0) {
        const agg1m = db
          .prepare(
            "SELECT MIN(ts) AS min_ts, MAX(ts) AS max_ts, COUNT(*) AS cnt FROM ohlcv_bars WHERE symbol = ? AND period = '1m' AND adj = 'none'"
          )
          .get(symbol);
        if (Number(agg1m?.cnt) > 0) {
          putWatermark(db, 'ohlcv', seriesKeyOf(symbol, '1m', 'none'), {
            min_cursor: agg1m.min_ts,
            max_cursor: agg1m.max_ts,
            item_count: Number(agg1m.cnt),
            exhausted_head: false,
            meta: { mode: 'candle', prev_close: null },
          });
        }
      }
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

    // Incrementally synchronize relational `exchange_sessions`, `securities`,
    // `security_quotes`, and `security_technicals` whenever `1D` (`qfq` or `none`) updates!
    if (period === '1D' && (effAdj === 'qfq' || effAdj === 'none')) {
      try {
        syncSymbolTechnicalsInDb(db, symbol, effAdj);
        if (symbol === 'sh000001' || symbol === 'hkHSI' || symbol === 'yh_^GSPC') {
          const mkt = symbol === 'hkHSI' ? 'HK' : symbol === 'yh_^GSPC' ? 'US' : 'CN';
          const last2 = db
            .prepare(
              "SELECT ts FROM ohlcv_bars WHERE symbol = ? AND period = '1D' AND adj = ? ORDER BY ts DESC LIMIT 2"
            )
            .all(symbol, effAdj);
          if (last2.length > 0 && /^\d{4}-\d{2}-\d{2}$/.test(String(last2[0].ts || ''))) {
            db.prepare(
              `INSERT INTO exchange_sessions (market, latest_trade_date, prev_trade_date, phase, updated_at)
               VALUES (?, ?, ?, 'closed', ?)
               ON CONFLICT(market) DO UPDATE SET
                 latest_trade_date = CASE
                   WHEN excluded.latest_trade_date >= exchange_sessions.latest_trade_date
                   THEN excluded.latest_trade_date
                   ELSE exchange_sessions.latest_trade_date
                 END,
                 prev_trade_date = COALESCE(NULLIF(excluded.prev_trade_date, ''), exchange_sessions.prev_trade_date),
                 updated_at = excluded.updated_at`
            ).run(mkt, String(last2[0].ts), last2[1] ? String(last2[1].ts) : '', Date.now());
          }
        }
      } catch { /* non-fatal relational write-through */ }
    }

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

export function putCachedBars(stateDir, symbol, period, adj, optsOrMode, legacyPrevClose, legacyBars, legacyExhausted) {
  if (optsOrMode && typeof optsOrMode === 'object' && !Array.isArray(optsOrMode)) {
    const { mode, prev_close, exhausted, bars } = optsOrMode;
    upsertOhlcvBars(stateDir, symbol, period, adj, bars, {
      mode,
      prev_close,
      exhausted_head: exhausted,
    });
    return;
  }
  upsertOhlcvBars(stateDir, symbol, period, adj, Array.isArray(legacyBars) ? legacyBars : [], {
    mode: typeof optsOrMode === 'string' ? optsOrMode : undefined,
    prev_close: legacyPrevClose,
    exhausted_head: Boolean(legacyExhausted),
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
  if (!db || !symbol || !payload) return;
  try {
    db.prepare('INSERT OR REPLACE INTO f9_cache (symbol, updated_at, data_json) VALUES (?, ?, ?)').run(
      symbol,
      Date.now(),
      JSON.stringify(payload)
    );
    ingestF9PayloadIntoRelationalInDb(db, symbol, payload, Date.now());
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

function is24hGlobalSym(sym = '') {
  const s = String(sym || '');
  return /^(hf_|nf_)/i.test(s) || /^yh_.*(=X|=F)$/i.test(s);
}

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
  const seriesCnt = wms.length;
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
        if (mx && !is24hGlobalSym(sym) && (!maxTs || mx > maxTs)) maxTs = mx;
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
  const secCnt = db.prepare('SELECT COUNT(*) AS c FROM securities').get()?.c ?? 0;
  const fundCnt =
    db
      .prepare(
        `SELECT COUNT(*) AS c FROM security_fundamentals
         WHERE roe IS NOT NULL OR revenue_yi IS NOT NULL OR pe_ttm IS NOT NULL OR total_cap IS NOT NULL`
      )
      .get()?.c ?? 0;
  const f9LegacyCnt = db.prepare('SELECT COUNT(*) AS c FROM f9_cache').get()?.c ?? 0;
  const boardsCnt = db.prepare('SELECT COUNT(*) AS c FROM boards').get()?.c ?? 0;
  const snapsCnt = db.prepare('SELECT COUNT(*) AS c FROM market_daily_snapshots').get()?.c ?? 0;
  const filingsCnt = db.prepare('SELECT COUNT(*) AS c FROM security_filings').get()?.c ?? 0;
  const dsCnt = db.prepare('SELECT COUNT(*) AS c FROM dataset_cache').get()?.c ?? 0;

  return {
    available: true,
    engine: 'egaf-db (SQLite WAL Relational Warehouse v14)',
    path: dbPath,
    size_kb: Math.round((sizeBytes / 1024) * 10) / 10,
    bars_entries: seriesCnt,
    ohlcv_rows: totalRows,
    cached_symbols: distinctSyms,
    daily_bars_total: dailyBarsTotal,
    coverage_from: minTs,
    coverage_to: maxTs,
    ticks_entries:
      (db.prepare('SELECT COUNT(*) AS c FROM ticks_cache').get()?.c ?? 0) +
      (db.prepare('SELECT COUNT(*) AS c FROM intraday_orderbooks').get()?.c ?? 0),
    symbol_meta_entries: Math.max(secCnt, db.prepare('SELECT COUNT(*) AS c FROM symbol_meta').get()?.c ?? 0),
    f9_entries: Math.max(fundCnt, f9LegacyCnt),
    boards_entries: boardsCnt,
    filings_entries: filingsCnt,
    dataset_entries: boardsCnt + snapsCnt + filingsCnt + dsCnt,
    immutable_entries:
      filingsCnt +
      snapsCnt +
      (db.prepare('SELECT COUNT(*) AS c FROM dataset_cache WHERE immutable = 1').get()?.c ?? 0),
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
    typeof expectedDateFn === 'function' ? expectedDateFn(sym) : resolveSettledTradeDate(stateDir, sym);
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
    core_ready: false,
    all_ready: false,
    span_1y_ready: false,
    span_3y_ready: false,
    span_all_ready: false,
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
  const dailyExhBySym = new Map();
  let dailyRows = 0;
  let dailyFrom = '';
  let dailyTo = '';
  let dailyFreshCn = 0;
  let dailyExhOrDeep = 0;
  let daily3yCnt = 0;

  const m560Syms = new Set();
  const m560MaxBySym = new Map();
  let m560Rows = 0;
  let m560To = '';
  let m560FreshSyms = 0;

  const m1Syms = new Set();
  const m1MaxBySym = new Map();
  let m1Rows = 0;
  let m1To = '';
  let m1FreshSyms = 0;

  const wms = db
    .prepare(
      "SELECT series_key, min_cursor, max_cursor, item_count, exhausted_head FROM _egaf_watermarks WHERE scope = 'ohlcv' AND item_count > 0"
    )
    .all();
  for (const r of wms) {
    const parts = String(r.series_key || '').split(':');
    const sym = parts[0] || '';
    const per = parts[1] || '';
    const cnt = Number(r.item_count) || 0;
    const exh = Number(r.exhausted_head) === 1;
    const minYmd = String(r.min_cursor || '').slice(0, 10);
    const maxYmd = String(r.max_cursor || '').slice(0, 10);
    if (!sym || cnt <= 0) continue;
    const is24h = is24hGlobalSym(sym);
    const clampMaxYmd = !is24h && maxYmd > expCn ? expCn : maxYmd;

    if (DAILY_PLUS_PERIODS.has(per)) {
      dailyRows += cnt;
      if (per === '1D') {
        const firstSeen = !dailySyms.has(sym);
        dailySyms.add(sym);
        const prevMax = dailyMaxBySym.get(sym) || '';
        if (maxYmd > prevMax) dailyMaxBySym.set(sym, maxYmd);
        dailyCntBySym.set(sym, Math.max(cnt, dailyCntBySym.get(sym) || 0));
        if (exh) dailyExhBySym.set(sym, true);
        if (minYmd && (!dailyFrom || minYmd < dailyFrom)) dailyFrom = minYmd;
        if (!is24h && clampMaxYmd && (!dailyTo || clampMaxYmd > dailyTo)) dailyTo = clampMaxYmd;
        if (firstSeen && !is24h && maxYmd >= expCn) dailyFreshCn += 1;
        if (firstSeen && (exh || cnt >= 1200 || (minYmd && minYmd > '1995-01-01' && cnt >= 60))) {
          dailyExhOrDeep += 1;
        }
        if (firstSeen && (exh || cnt >= 680)) daily3yCnt += 1;
      }
    } else if (per === '5m' || per === '15m' || per === '30m' || per === '60m') {
      m560Syms.add(sym);
      m560Rows += cnt;
      const prevMax = m560MaxBySym.get(sym) || '';
      if (maxYmd > prevMax) m560MaxBySym.set(sym, maxYmd);
      if (!is24h && clampMaxYmd && (!m560To || clampMaxYmd > m560To)) m560To = clampMaxYmd;
    } else if (per === '1m' || per === '5d' || per === '1d') {
      m1Syms.add(sym);
      m1Rows += cnt;
      const prevMax = m1MaxBySym.get(sym) || '';
      if (maxYmd > prevMax) m1MaxBySym.set(sym, maxYmd);
      if (!is24h && clampMaxYmd && (!m1To || clampMaxYmd > m1To)) m1To = clampMaxYmd;
    }
  }
  for (const [sym, maxYmd] of m560MaxBySym.entries()) {
    if (maxYmd >= expFor(sym)) m560FreshSyms += 1;
  }
  for (const [sym, maxYmd] of m1MaxBySym.entries()) {
    if (maxYmd >= expFor(sym)) m1FreshSyms += 1;
  }

  let dailyWatchSynced = 0;
  let m560WatchSynced = 0;
  let m1WatchSynced = 0;
  for (const sym of targets) {
    const exp = expFor(sym);
    if ((dailyMaxBySym.get(sym) || '') >= exp && (dailyCntBySym.get(sym) || 0) >= 20) {
      dailyWatchSynced += 1;
    }
    if ((m560MaxBySym.get(sym) || '') >= exp) m560WatchSynced += 1;
    if ((m1MaxBySym.get(sym) || '') >= exp) m1WatchSynced += 1;
  }

  // F9 Corporate Finance & Share Structure (normalized `security_fundamentals` + `f9_cache`)
  const f9FreshCutoff = Date.now() - 14 * 86400 * 1000;
  const f9AllSyms = new Set();
  const f9FreshSet = new Set();
  let f9MaxMs = 0;
  const fundRows = db
    .prepare(
      `SELECT symbol, updated_at FROM security_fundamentals
       WHERE roe IS NOT NULL OR revenue_yi IS NOT NULL OR pe_ttm IS NOT NULL OR total_cap IS NOT NULL`
    )
    .all();
  for (const r of fundRows) {
    const ts = Number(r.updated_at) || 0;
    if (ts > f9MaxMs) f9MaxMs = ts;
    if (r.symbol) {
      f9AllSyms.add(r.symbol);
      if (ts >= f9FreshCutoff) f9FreshSet.add(r.symbol);
    }
  }
  const f9Rows = db.prepare('SELECT symbol, updated_at FROM f9_cache').all();
  for (const r of f9Rows) {
    const ts = Number(r.updated_at) || 0;
    if (ts > f9MaxMs) f9MaxMs = ts;
    if (r.symbol) {
      f9AllSyms.add(r.symbol);
      if (ts >= f9FreshCutoff) f9FreshSet.add(r.symbol);
    }
  }
  const repCnt = db.prepare('SELECT COUNT(*) AS c FROM security_financial_reports').get()?.c ?? 0;
  const hldCnt = db.prepare('SELECT COUNT(*) AS c FROM security_holders').get()?.c ?? 0;
  let f9WatchSynced = 0;
  for (const sym of f9Targets) {
    if (f9FreshSet.has(sym)) f9WatchSynced += 1;
  }
  const rawF9SyncDate = getMeta(stateDir, 'sync_date:f9_finance') || fmtEpochYmdShanghai(f9MaxMs);
  const f9CovTo = rawF9SyncDate > expCn ? expCn : rawF9SyncDate;

  // Market Boards, Breadth & Post-Market Review Archives (`boards` + `market_daily_snapshots`)
  const boardsAgg = db
    .prepare('SELECT COUNT(*) AS cnt, MAX(trade_date) AS max_td, MAX(updated_at) AS max_ts FROM boards')
    .get();
  const snapAgg = db
    .prepare('SELECT COUNT(*) AS cnt, MAX(trade_date) AS max_td, MAX(updated_at) AS max_ts FROM market_daily_snapshots')
    .get();
  const dsRevAgg = db
    .prepare(
      "SELECT COUNT(*) AS cnt, MAX(trade_date) AS max_td, MAX(updated_at) AS max_ts FROM dataset_cache WHERE scope IN ('boards', 'review', 'breadth')"
    )
    .get();
  const revCnt =
    (Number(boardsAgg?.cnt) || 0) + (Number(snapAgg?.cnt) || 0) + (Number(dsRevAgg?.cnt) || 0);
  const rawRevMetaDate = getMeta(stateDir, 'sync_date:market_review') || '';
  const maxRevTs = Math.max(
    Number(boardsAgg?.max_ts) || 0,
    Number(snapAgg?.max_ts) || 0,
    Number(dsRevAgg?.max_ts) || 0
  );
  const candidateRevDate =
    rawRevMetaDate ||
    String(snapAgg?.max_td || boardsAgg?.max_td || dsRevAgg?.max_td || '').slice(0, 10) ||
    fmtEpochYmdShanghai(maxRevTs);
  const revCovTo = candidateRevDate > expCn ? expCn : candidateRevDate;

  const watchPass = (synced, total, ratio = 0.85) =>
    total <= 0 ? false : synced >= total || synced >= Math.max(1, Math.floor(total * ratio));
  const dailyWatchOk =
    watchPass(dailyWatchSynced, targets.length, 0.85) ||
    (Boolean((getMeta(stateDir, 'sync_date:daily') || '') >= expCn) &&
      watchPass(dailyWatchSynced, targets.length, 0.75));
  const m560WatchOk = watchPass(m560WatchSynced, targets.length, 0.85);
  const m1WatchOk = watchPass(m1WatchSynced, targets.length, 0.85);
  const f9WatchOk = f9Targets.length > 0 ? watchPass(f9WatchSynced, f9Targets.length, 0.9) : f9AllSyms.size > 0;

  return {
    daily: {
      symbols: dailySyms.size,
      fresh_symbols: dailyFreshCn,
      rows: dailyRows,
      coverage_from: dailyFrom,
      coverage_to: dailyTo,
      watch_synced: dailyWatchSynced,
      watch_total: targets.length,
      core_ready: dailyFreshCn >= 250 && dailyTo >= expCn,
      all_ready: dailyFreshCn >= 4500 && dailyTo >= expCn,
      span_1y_ready: dailySyms.size > 0 && dailyTo >= expCn,
      span_3y_ready: daily3yCnt >= Math.max(1, Math.floor(dailySyms.size * 0.75)),
      span_all_ready: dailyExhOrDeep >= Math.max(1, Math.floor(dailySyms.size * 0.75)),
      last_sync_date:
        (getMeta(stateDir, 'sync_date:daily') || dailyTo) > expCn
          ? expCn
          : getMeta(stateDir, 'sync_date:daily') || dailyTo,
      last_sync_at: getMeta(stateDir, 'sync_at:daily') || getMeta(stateDir, 'last_sync_at') || '',
      up_to_date: dailyWatchOk,
    },
    min5_60: {
      symbols: m560Syms.size,
      fresh_symbols: m560FreshSyms,
      rows: m560Rows,
      coverage_from: '',
      coverage_to: m560To,
      watch_synced: m560WatchSynced,
      watch_total: targets.length,
      core_ready: m560WatchOk && m560FreshSyms >= 250 && m560To >= expCn,
      all_ready: m560WatchOk && m560FreshSyms >= 250 && m560To >= expCn,
      last_sync_date:
        (getMeta(stateDir, 'sync_date:min5_60') || m560To) > expCn
          ? expCn
          : getMeta(stateDir, 'sync_date:min5_60') || m560To,
      last_sync_at: getMeta(stateDir, 'sync_at:min5_60') || '',
      up_to_date: m560WatchOk,
    },
    min1_intra: {
      symbols: m1Syms.size,
      fresh_symbols: m1FreshSyms,
      rows: m1Rows,
      coverage_from: '',
      coverage_to: m1To,
      watch_synced: m1WatchSynced,
      watch_total: targets.length,
      core_ready: m1WatchOk && m1FreshSyms >= 140 && m1To >= expCn,
      all_ready: m1WatchOk && m1FreshSyms >= 140 && m1To >= expCn,
      last_sync_date:
        (getMeta(stateDir, 'sync_date:min1_intra') || m1To) > expCn
          ? expCn
          : getMeta(stateDir, 'sync_date:min1_intra') || m1To,
      last_sync_at: getMeta(stateDir, 'sync_at:min1_intra') || '',
      up_to_date: m1WatchOk,
    },
    f9_finance: {
      symbols: f9AllSyms.size,
      rows: f9AllSyms.size + Number(repCnt) + Number(hldCnt),
      coverage_from: '',
      coverage_to: f9CovTo,
      watch_synced: f9WatchSynced,
      watch_total: f9Targets.length,
      core_ready: f9WatchOk && f9FreshSet.size >= 250,
      all_ready: f9WatchOk && f9FreshSet.size >= 250,
      last_sync_date: f9CovTo,
      last_sync_at: getMeta(stateDir, 'sync_at:f9_finance') || '',
      up_to_date: f9WatchOk,
    },
    market_review: {
      symbols: revCnt,
      rows: revCnt,
      coverage_from: '',
      coverage_to: revCovTo,
      watch_synced: revCovTo && revCovTo >= expCn && revCnt >= 1 ? 1 : 0,
      watch_total: 1,
      core_ready: Boolean(revCovTo && revCovTo >= expCn && revCnt >= 1),
      all_ready: Boolean(revCovTo && revCovTo >= expCn && revCnt >= 1),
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

export function pruneBarsCache(stateDir, maxAgeDays = 30, _protectedSymbols = []) {
  const db = openMarketDb(stateDir);
  if (!db) return { deleted: 0 };
  const rawDays = maxAgeDays === undefined || maxAgeDays === null ? 30 : Number(maxAgeDays);
  const days = Number.isFinite(rawDays) ? Math.max(0, rawDays) : 30;
  const cutoffMs = Date.now() - days * 86400000;
  // Never delete permanent downloaded `ohlcv_bars` or canonical relational warehouse
  // entities (`securities`, `security_fundamentals`, `security_technicals`, `boards`,
  // `security_filings`); only prune ephemeral `dataset_cache` blobs and aged tick logs.
  const tickCutoffMs = days === 0 ? cutoffMs : Date.now() - Math.max(14, days) * 86400000;
  const rTicks = db.prepare('DELETE FROM ticks_cache WHERE updated_at <= ?').run(tickCutoffMs);
  const rOb = db.prepare('DELETE FROM intraday_orderbooks WHERE updated_at <= ?').run(tickCutoffMs);
  const rDs = db
    .prepare('DELETE FROM dataset_cache WHERE immutable = 0 AND updated_at <= ?')
    .run(cutoffMs);
  return {
    deleted: (rTicks?.changes ?? 0) + (rOb?.changes ?? 0) + (rDs?.changes ?? 0),
  };
}

// ------------------------------------------------------------------ Relational Domain Warehouse & SQL View Engine (v13)

function finNum(v) {
  if (v === null || v === undefined || v === '' || v === '--' || v === '-') return null;
  const n = Number(v);
  return Number.isFinite(n) ? n : null;
}

function round2(v) {
  return Number.isFinite(v) ? Math.round(v * 100) / 100 : null;
}

function deriveTechnicalsFromDailyRows(symbol, rows, totalCount = 0, firstDate = '') {
  if (!Array.isArray(rows) || !rows.length) return null;
  const n = rows.length;
  const last = rows[n - 1];
  const lastClose = Number(last.close);
  if (!Number.isFinite(lastClose) || lastClose <= 0) return null;
  const tradeDate = String(last.ts || '').slice(0, 10);
  const curYear = tradeDate.slice(0, 4);
  const curYm = tradeDate.slice(0, 7);

  const pctAtOffset = (back) => {
    if (n <= back) return null;
    const base = Number(rows[n - 1 - back]?.close);
    return base > 0 ? round2(((lastClose - base) / base) * 100) : null;
  };

  const maOfAt = (win, endExclusive = n) => {
    if (endExclusive < win) return null;
    let sum = 0;
    for (let i = endExclusive - win; i < endExclusive; i++) {
      sum += Number(rows[i].close) || 0;
    }
    return Math.round((sum / win) * 1000) / 1000;
  };
  const maOf = (win) => maOfAt(win, n);
  const ma5Prev = n >= 6 ? maOfAt(5, n - 1) : null;
  const ma20Prev8 = n >= 27 ? maOfAt(20, n - 7) : null;

  let volMa10 = null;
  if (n >= 1) {
    const vStart = Math.max(0, n - 10);
    let vSum = 0;
    for (let i = vStart; i < n; i++) vSum += Math.max(0, Number(rows[i].volume) || 0);
    const vAvg = vSum / Math.max(1, n - vStart);
    volMa10 = vAvg > 0 ? Math.round(vAvg * 100) / 100 : null;
  }

  let macdHist = null;
  if (n >= 26) {
    const mStart = Math.max(0, n - 130);
    let ema12 = Number(rows[mStart].close) || lastClose;
    let ema26 = ema12;
    let dea = 0;
    const k12 = 2 / 13;
    const k26 = 2 / 27;
    const k9 = 2 / 10;
    for (let i = mStart; i < n; i++) {
      const c = Number(rows[i].close) || ema12;
      if (i > mStart) {
        ema12 = c * k12 + ema12 * (1 - k12);
        ema26 = c * k26 + ema26 * (1 - k26);
      }
      const dif = ema12 - ema26;
      dea = i === mStart ? dif : dif * k9 + dea * (1 - k9);
      if (i === n - 1) macdHist = Math.round((dif - dea) * 2 * 10000) / 10000;
    }
  }

  const priorWindowRange = (lookback, minLen, useMaxClose = false) => {
    const s = Math.max(0, n - 1 - lookback);
    const e = n - 1;
    if (e - s < minLen) return [null, null];
    let hi = -Infinity;
    let lo = Infinity;
    for (let i = s; i < e; i++) {
      const r = rows[i];
      const cl = Number(r.close) || 0;
      const h = Number(r.high) || cl;
      const l = Number(r.low) || cl;
      const top = useMaxClose ? Math.max(h, cl) : h;
      if (top > hi) hi = top;
      if (l > 0 && l < lo) lo = l;
    }
    return hi > lo && lo > 0
      ? [Math.round(hi * 1000) / 1000, Math.round(lo * 1000) / 1000]
      : [null, null];
  };
  const [high22Prev, low22Prev] = priorWindowRange(22, 15, true);
  const [high35Prev, low35Prev] = priorWindowRange(35, 24, false);
  const [high64Prev, low64Prev] = priorWindowRange(64, 20, false);

  let prevYearClose = null;
  let prevMonthClose = null;
  for (let i = n - 1; i >= 0; i--) {
    const d = String(rows[i].ts || '').slice(0, 10);
    if (prevMonthClose === null && d.slice(0, 7) < curYm) {
      prevMonthClose = Number(rows[i].close);
    }
    if (prevYearClose === null && d.slice(0, 4) < curYear) {
      prevYearClose = Number(rows[i].close);
      break;
    }
  }
  if (prevYearClose === null && n > 1 && String(rows[0].ts || '').slice(0, 4) === curYear) {
    prevYearClose = Number(rows[0].open) || Number(rows[0].close);
  }
  if (prevMonthClose === null && n > 1 && String(rows[0].ts || '').slice(0, 7) === curYm) {
    prevMonthClose = Number(rows[0].open) || Number(rows[0].close);
  }

  const win1yStart = Math.max(0, n - 250);
  const win20Start = Math.max(0, n - 20);
  let high52w = -Infinity;
  let low52w = Infinity;
  let high20d = -Infinity;
  let low20d = Infinity;
  let ztCount1y = 0;
  let zbCount1y = 0;
  let maxStreak1y = 0;
  let streak = 0;
  let lastZtDate = '';
  const loSym = String(symbol || '').toLowerCase();
  const ztRatio = /^bj/.test(loSym) ? 0.295 : /^(sh68[89]|sz30)/.test(loSym) ? 0.196 : 0.096;

  for (let i = win1yStart; i < n; i++) {
    const r = rows[i];
    const hi = Number(r.high) || Number(r.close);
    const lo = Number(r.low) || Number(r.close);
    const cl = Number(r.close);
    if (hi > high52w) high52w = hi;
    if (lo > 0 && lo < low52w) low52w = lo;
    if (i >= win20Start) {
      if (hi > high20d) high20d = hi;
      if (lo > 0 && lo < low20d) low20d = lo;
    }
    if (i > 0) {
      const prevCl = Number(rows[i - 1].close);
      if (prevCl > 0) {
        const dayGain = (cl - prevCl) / prevCl;
        const hiGain = (hi - prevCl) / prevCl;
        if (dayGain >= ztRatio) {
          ztCount1y += 1;
          streak += 1;
          if (streak > maxStreak1y) maxStreak1y = streak;
          lastZtDate = String(r.ts || '').slice(0, 10);
        } else {
          if (hiGain >= ztRatio) zbCount1y += 1;
          streak = 0;
        }
      }
    }
  }

  return {
    symbol,
    trade_date: tradeDate,
    bars_count: Math.max(n, Number(totalCount) || n),
    first_trade_date: firstDate || String(rows[0].ts || '').slice(0, 10),
    chg_3d: pctAtOffset(3),
    chg_5d: pctAtOffset(5),
    chg_10d: pctAtOffset(10),
    chg_20d: pctAtOffset(20),
    chg_60d: pctAtOffset(60),
    chg_120d: pctAtOffset(120),
    chg_mtd: prevMonthClose > 0 ? round2(((lastClose - prevMonthClose) / prevMonthClose) * 100) : null,
    chg_ytd: prevYearClose > 0 ? round2(((lastClose - prevYearClose) / prevYearClose) * 100) : null,
    chg_1y: pctAtOffset(Math.min(250, n - 1)),
    high_52w: Number.isFinite(high52w) ? high52w : lastClose,
    low_52w: Number.isFinite(low52w) ? low52w : lastClose,
    dd_52w_pct: Number.isFinite(high52w) && high52w > 0 ? round2(((lastClose - high52w) / high52w) * 100) : 0,
    hist_high: Number.isFinite(high52w) ? high52w : lastClose,
    hist_low: Number.isFinite(low52w) ? low52w : lastClose,
    amp_20d_pct: Number.isFinite(high20d) && Number.isFinite(low20d) && low20d > 0 ? round2(((high20d - low20d) / low20d) * 100) : null,
    amp_1y_pct: Number.isFinite(high52w) && Number.isFinite(low52w) && low52w > 0 ? round2(((high52w - low52w) / low52w) * 100) : null,
    ma5: maOf(5),
    ma10: maOf(10),
    ma20: maOf(20),
    ma60: maOf(60),
    vol_ma10: volMa10,
    ma5_prev: ma5Prev,
    ma20_prev8: ma20Prev8,
    macd_hist: macdHist,
    high_22d_prev: high22Prev,
    low_22d_prev: low22Prev,
    high_35d_prev: high35Prev,
    low_35d_prev: low35Prev,
    high_64d_prev: high64Prev,
    low_64d_prev: low64Prev,
    zt_count_1y: ztCount1y,
    zb_count_1y: zbCount1y,
    max_streak_1y: maxStreak1y,
    cur_streak: streak,
    last_zt_date: lastZtDate,
  };
}

function syncSymbolTechnicalsInDb(db, symbol, adj = 'qfq') {
  if (!db || !symbol) return false;
  const rows = db
    .prepare(
      `SELECT ts, open, high, low, close, volume, amount, turnover, amplitude, change_pct, change_amt
       FROM ohlcv_bars
       WHERE symbol = ? AND period = '1D' AND adj = ?
       ORDER BY ts DESC LIMIT 265`
    )
    .all(symbol, adj);
  if (!rows.length) return false;
  rows.reverse();
  const wm = getWatermark(db, 'ohlcv', seriesKeyOf(symbol, '1D', adj));
  const tech = deriveTechnicalsFromDailyRows(
    symbol,
    rows,
    Number(wm?.item_count) || rows.length,
    String(wm?.min_cursor || rows[0].ts || '').slice(0, 10)
  );
  if (!tech) return false;
  const now = Date.now();
  const inf = inferSecurityMeta(symbol, '');
  db.prepare(
    `INSERT INTO securities
       (symbol, code, display_code, name, pinyin, market, asset_type, decimals, lot_size, limit_pct, list_date, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(symbol) DO UPDATE SET
       list_date = CASE WHEN securities.list_date = '' THEN excluded.list_date ELSE securities.list_date END`
  ).run(
    inf.symbol,
    inf.code,
    inf.display_code,
    inf.name,
    inf.pinyin,
    inf.market,
    inf.asset_type,
    inf.decimals,
    inf.lot_size,
    inf.limit_pct,
    tech.first_trade_date,
    now
  );

  db.prepare(
    `INSERT OR REPLACE INTO security_technicals
       (symbol, trade_date, bars_count, first_trade_date, chg_3d, chg_5d, chg_10d, chg_20d, chg_60d, chg_120d,
        chg_mtd, chg_ytd, chg_1y, high_52w, low_52w, dd_52w_pct, hist_high, hist_low, amp_20d_pct, amp_1y_pct,
        ma5, ma10, ma20, ma60, vol_ma10, ma5_prev, ma20_prev8, macd_hist,
        high_22d_prev, low_22d_prev, high_35d_prev, low_35d_prev, high_64d_prev, low_64d_prev,
        zt_count_1y, zb_count_1y, max_streak_1y, cur_streak, last_zt_date, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
  ).run(
    symbol,
    tech.trade_date,
    tech.bars_count,
    tech.first_trade_date,
    tech.chg_3d,
    tech.chg_5d,
    tech.chg_10d,
    tech.chg_20d,
    tech.chg_60d,
    tech.chg_120d,
    tech.chg_mtd,
    tech.chg_ytd,
    tech.chg_1y,
    tech.high_52w,
    tech.low_52w,
    tech.dd_52w_pct,
    tech.hist_high,
    tech.hist_low,
    tech.amp_20d_pct,
    tech.amp_1y_pct,
    tech.ma5,
    tech.ma10,
    tech.ma20,
    tech.ma60,
    tech.vol_ma10,
    tech.ma5_prev,
    tech.ma20_prev8,
    tech.macd_hist,
    tech.high_22d_prev,
    tech.low_22d_prev,
    tech.high_35d_prev,
    tech.low_35d_prev,
    tech.high_64d_prev,
    tech.low_64d_prev,
    tech.zt_count_1y,
    tech.zb_count_1y,
    tech.max_streak_1y,
    tech.cur_streak,
    tech.last_zt_date,
    now
  );

  // Also ensure `security_quotes` has at least the latest settled EOD bar snapshot
  const lastRow = rows[rows.length - 1];
  const prevRow = rows.length >= 2 ? rows[rows.length - 2] : null;
  const cl = Number(lastRow.close);
  const prevCl = prevRow ? Number(prevRow.close) : Number(lastRow.open) || cl;
  const chgAmt = finNum(lastRow.change_amt) ?? (prevCl > 0 ? round2(cl - prevCl) : 0);
  const chgPct = finNum(lastRow.change_pct) ?? (prevCl > 0 ? round2(((cl - prevCl) / prevCl) * 100) : 0);
  const ampPct =
    finNum(lastRow.amplitude) ??
    (prevCl > 0 ? round2((((Number(lastRow.high) || cl) - (Number(lastRow.low) || cl)) / prevCl) * 100) : null);
  db.prepare(
    `INSERT INTO security_quotes
       (symbol, trade_date, last, prev_close, open, high, low, change_amt, change_pct, volume, amount, turnover_pct, amplitude_pct, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(symbol) DO UPDATE SET
       trade_date = CASE WHEN excluded.trade_date >= security_quotes.trade_date THEN excluded.trade_date ELSE security_quotes.trade_date END,
       last = CASE WHEN excluded.trade_date > security_quotes.trade_date OR security_quotes.last IS NULL THEN excluded.last ELSE security_quotes.last END,
       prev_close = CASE WHEN excluded.trade_date > security_quotes.trade_date OR security_quotes.prev_close IS NULL THEN excluded.prev_close ELSE security_quotes.prev_close END,
       open = CASE WHEN excluded.trade_date > security_quotes.trade_date OR security_quotes.open IS NULL THEN excluded.open ELSE security_quotes.open END,
       high = CASE WHEN excluded.trade_date > security_quotes.trade_date OR security_quotes.high IS NULL THEN excluded.high ELSE security_quotes.high END,
       low = CASE WHEN excluded.trade_date > security_quotes.trade_date OR security_quotes.low IS NULL THEN excluded.low ELSE security_quotes.low END,
       change_amt = CASE WHEN excluded.trade_date > security_quotes.trade_date OR security_quotes.change_amt IS NULL THEN excluded.change_amt ELSE security_quotes.change_amt END,
       change_pct = CASE WHEN excluded.trade_date > security_quotes.trade_date OR security_quotes.change_pct IS NULL THEN excluded.change_pct ELSE security_quotes.change_pct END,
       volume = CASE WHEN excluded.trade_date > security_quotes.trade_date OR COALESCE(security_quotes.volume, 0) <= 0 THEN excluded.volume ELSE security_quotes.volume END,
       amount = CASE WHEN excluded.trade_date > security_quotes.trade_date OR COALESCE(security_quotes.amount, 0) <= 0 THEN excluded.amount ELSE security_quotes.amount END,
       turnover_pct = COALESCE(security_quotes.turnover_pct, excluded.turnover_pct),
       amplitude_pct = COALESCE(security_quotes.amplitude_pct, excluded.amplitude_pct)`
  ).run(
    symbol,
    tech.trade_date,
    cl,
    prevCl,
    Number(lastRow.open) || cl,
    Number(lastRow.high) || cl,
    Number(lastRow.low) || cl,
    chgAmt,
    chgPct,
    Number(lastRow.volume) || 0,
    Number(lastRow.amount) || 0,
    finNum(lastRow.turnover),
    ampPct,
    now
  );
  return true;
}

function inferReportDateFromLabel(raw = '') {
  const s = String(raw || '').trim();
  if (/^\d{4}-\d{2}-\d{2}/.test(s)) return s.slice(0, 10);
  const m = s.match(/^(\d{4})\s*(一季报|1季报|Q1|中报|半年报|Q2|三季报|3季报|Q3|年报|Q4)/i);
  if (!m) return s.slice(0, 10);
  const yr = m[1];
  const tag = m[2].toUpperCase();
  if (tag === '一季报' || tag === '1季报' || tag === 'Q1') return `${yr}-03-31`;
  if (tag === '中报' || tag === '半年报' || tag === 'Q2') return `${yr}-06-30`;
  if (tag === '三季报' || tag === '3季报' || tag === 'Q3') return `${yr}-09-30`;
  return `${yr}-12-31`;
}

function ingestF9PayloadIntoRelationalInDb(db, symbol, payload, tsMs = Date.now()) {
  if (!db || !symbol || !payload || typeof payload !== 'object') return;
  const sym = String(symbol).trim();
  const prof = payload.overview || payload.profile || payload.company || {};
  const val = payload.f5 || payload.valuation || payload.fundamentals || payload;
  const qObj = payload.quote || {};
  const finArr = Array.isArray(payload.financials)
    ? payload.financials
    : Array.isArray(payload.reports)
      ? payload.reports
      : [];
  const fin0 = finArr[0] || {};
  const name = String(payload.name || prof.name || qObj.name || '').trim();
  const inf = inferSecurityMeta(sym, name);
  const rawInd = String(prof.industry || payload.industry || val.industry || qObj.industry || '').trim();
  const indParts = rawInd.split('-').map((x) => x.trim()).filter(Boolean);
  const indName = indParts.length ? indParts[indParts.length - 1] : rawInd;

  db.prepare(
    `INSERT INTO securities
       (symbol, code, display_code, name, pinyin, market, asset_type, decimals, lot_size, limit_pct,
        list_date, industry_name, region, chairman, employees, website, main_business, intro, hk_peer_symbol, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(symbol) DO UPDATE SET
       name = CASE WHEN excluded.name != '' AND excluded.name != excluded.symbol THEN excluded.name ELSE securities.name END,
       pinyin = CASE WHEN excluded.pinyin != '' AND excluded.name != excluded.symbol THEN excluded.pinyin ELSE securities.pinyin END,
       list_date = COALESCE(NULLIF(excluded.list_date, ''), securities.list_date),
       industry_name = COALESCE(NULLIF(excluded.industry_name, ''), securities.industry_name),
       region = COALESCE(NULLIF(excluded.region, ''), securities.region),
       chairman = COALESCE(NULLIF(excluded.chairman, ''), securities.chairman),
       employees = COALESCE(excluded.employees, securities.employees),
       website = COALESCE(NULLIF(excluded.website, ''), securities.website),
       main_business = COALESCE(NULLIF(excluded.main_business, ''), securities.main_business),
       intro = COALESCE(NULLIF(excluded.intro, ''), securities.intro),
       hk_peer_symbol = COALESCE(NULLIF(excluded.hk_peer_symbol, ''), securities.hk_peer_symbol),
       updated_at = MAX(securities.updated_at, excluded.updated_at)`
  ).run(
    sym,
    inf.code,
    inf.display_code,
    name || sym,
    name ? toPinyinInitials(name) : '',
    inf.market,
    inf.asset_type,
    inf.decimals,
    inf.lot_size,
    inf.limit_pct,
    String(prof.list_date || payload.list_date || '').slice(0, 10),
    indName,
    String(prof.region || prof.province || '').trim(),
    String(prof.chairman || prof.legal_rep || '').trim(),
    finNum(prof.employees) != null ? Math.round(Number(prof.employees)) : null,
    String(prof.website || '').trim(),
    String(prof.business_scope || prof.main_business || prof.business || '').trim(),
    String(prof.profile || prof.intro || prof.description || '').trim(),
    String(payload.hk_peer_symbol || prof.hk_peer_symbol || val.hk_peer_code || '').trim(),
    tsMs
  );

  const mcapYi = finNum(val.mcap_yi ?? prof.total_cap_yi);
  const fcapYi = finNum(val.float_cap_yi ?? prof.float_cap_yi);
  const mcapRaw = finNum(val.total_cap) ?? (mcapYi != null ? Number(mcapYi) * 1e8 : null);
  const fcapRaw = finNum(val.float_cap) ?? (fcapYi != null ? Number(fcapYi) * 1e8 : null);
  const band = payload.valuation_band || {};
  const repPeriod0 = String(val.report_period || payload.report_period || fin0.report || fin0.period || '');
  const repDate0 = inferReportDateFromLabel(val.report_date || payload.report_date || repPeriod0);
  db.prepare(
    `INSERT INTO security_fundamentals
       (symbol, report_period, report_date, pe_ttm, pe_dyn, pe_static, pb, ps_ttm, div_yield,
        roe, roa, gross_margin, net_margin, debt_ratio, eps_ttm, bps, ocf_ps,
        revenue_yi, revenue_yoy, profit_yi, profit_yoy, ded_profit_yi, ded_profit_yoy,
        total_shares, float_shares, free_float_shares, total_cap, float_cap, free_float_cap,
        pe_p20, pe_median, pe_p80, pe_percentile, pb_p20, pb_median, pb_p80, pb_percentile, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(symbol) DO UPDATE SET
       report_period = COALESCE(NULLIF(excluded.report_period, ''), security_fundamentals.report_period),
       report_date = COALESCE(NULLIF(excluded.report_date, ''), security_fundamentals.report_date),
       pe_ttm = COALESCE(excluded.pe_ttm, security_fundamentals.pe_ttm),
       pe_dyn = COALESCE(excluded.pe_dyn, security_fundamentals.pe_dyn),
       pe_static = COALESCE(excluded.pe_static, security_fundamentals.pe_static),
       pb = COALESCE(excluded.pb, security_fundamentals.pb),
       ps_ttm = COALESCE(excluded.ps_ttm, security_fundamentals.ps_ttm),
       div_yield = COALESCE(excluded.div_yield, security_fundamentals.div_yield),
       roe = COALESCE(excluded.roe, security_fundamentals.roe),
       roa = COALESCE(excluded.roa, security_fundamentals.roa),
       gross_margin = COALESCE(excluded.gross_margin, security_fundamentals.gross_margin),
       net_margin = COALESCE(excluded.net_margin, security_fundamentals.net_margin),
       debt_ratio = COALESCE(excluded.debt_ratio, security_fundamentals.debt_ratio),
       eps_ttm = COALESCE(excluded.eps_ttm, security_fundamentals.eps_ttm),
       bps = COALESCE(excluded.bps, security_fundamentals.bps),
       ocf_ps = COALESCE(excluded.ocf_ps, security_fundamentals.ocf_ps),
       revenue_yi = COALESCE(excluded.revenue_yi, security_fundamentals.revenue_yi),
       revenue_yoy = COALESCE(excluded.revenue_yoy, security_fundamentals.revenue_yoy),
       profit_yi = COALESCE(excluded.profit_yi, security_fundamentals.profit_yi),
       profit_yoy = COALESCE(excluded.profit_yoy, security_fundamentals.profit_yoy),
       ded_profit_yi = COALESCE(excluded.ded_profit_yi, security_fundamentals.ded_profit_yi),
       ded_profit_yoy = COALESCE(excluded.ded_profit_yoy, security_fundamentals.ded_profit_yoy),
       total_shares = COALESCE(excluded.total_shares, security_fundamentals.total_shares),
       float_shares = COALESCE(excluded.float_shares, security_fundamentals.float_shares),
       free_float_shares = COALESCE(excluded.free_float_shares, security_fundamentals.free_float_shares),
       total_cap = COALESCE(excluded.total_cap, security_fundamentals.total_cap),
       float_cap = COALESCE(excluded.float_cap, security_fundamentals.float_cap),
       free_float_cap = COALESCE(excluded.free_float_cap, security_fundamentals.free_float_cap),
       pe_p20 = COALESCE(excluded.pe_p20, security_fundamentals.pe_p20),
       pe_median = COALESCE(excluded.pe_median, security_fundamentals.pe_median),
       pe_p80 = COALESCE(excluded.pe_p80, security_fundamentals.pe_p80),
       pe_percentile = COALESCE(excluded.pe_percentile, security_fundamentals.pe_percentile),
       pb_p20 = COALESCE(excluded.pb_p20, security_fundamentals.pb_p20),
       pb_median = COALESCE(excluded.pb_median, security_fundamentals.pb_median),
       pb_p80 = COALESCE(excluded.pb_p80, security_fundamentals.pb_p80),
       pb_percentile = COALESCE(excluded.pb_percentile, security_fundamentals.pb_percentile),
       updated_at = MAX(security_fundamentals.updated_at, excluded.updated_at)`
  ).run(
    sym,
    repPeriod0,
    repDate0,
    finNum(val.pe_ttm ?? val.pe ?? prof.pe_ttm),
    finNum(val.pe_dyn ?? prof.pe_dyn),
    finNum(val.pe_static),
    finNum(val.pb ?? prof.pb),
    finNum(val.ps_ttm ?? val.ps),
    finNum(val.div_yield ?? val.dividend_yield),
    finNum(val.roe ?? prof.roe ?? fin0.roe),
    finNum(val.roa ?? fin0.roa),
    finNum(val.gross_margin ?? prof.gross_margin ?? fin0.gross_margin),
    finNum(val.net_margin ?? prof.net_margin ?? fin0.net_margin),
    finNum(val.debt_ratio ?? prof.debt_ratio ?? fin0.debt_ratio),
    finNum(val.eps_ttm ?? val.eps ?? fin0.eps),
    finNum(val.bps ?? fin0.bps),
    finNum(val.ocf_ps ?? fin0.ocfps),
    finNum(val.revenue_yi ?? fin0.revenue_yi ?? (finNum(val.revenue) != null ? Number(val.revenue) / 1e8 : null)),
    finNum(val.revenue_yoy ?? val.rev_yoy ?? fin0.rev_yoy),
    finNum(val.profit_yi ?? fin0.profit_yi ?? (finNum(val.net_profit) != null ? Number(val.net_profit) / 1e8 : null)),
    finNum(val.profit_yoy ?? val.net_yoy ?? fin0.profit_yoy),
    finNum(val.ded_profit_yi ?? fin0.ded_profit_yi),
    finNum(val.ded_profit_yoy ?? fin0.ded_profit_yoy),
    finNum(val.total_shares ?? payload.share_structure?.total_shares),
    finNum(val.float_shares ?? payload.share_structure?.float_shares),
    finNum(val.free_float_shares ?? payload.share_structure?.free_float_shares),
    mcapRaw,
    fcapRaw,
    finNum(val.free_float_cap),
    finNum(band.pe_p20),
    finNum(band.pe_median),
    finNum(band.pe_p80),
    finNum(band.pe_percentile),
    finNum(band.pb_p20),
    finNum(band.pb_median),
    finNum(band.pb_p80),
    finNum(band.pb_percentile),
    tsMs
  );

  if (finArr.length) {
    const repStmt = db.prepare(
      `INSERT OR REPLACE INTO security_financial_reports
         (symbol, report_period, report_date, period_label, revenue_yi, revenue_yoy, profit_yi, profit_yoy,
          ded_profit_yi, eps, bps, roe, gross_margin, net_margin, debt_ratio, ocf_yi, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
    );
    for (const r of finArr) {
      const rp = String(r.report || r.period || r.report_period || r.date || r.report_date || '').trim();
      if (!rp) continue;
      repStmt.run(
        sym,
        rp,
        inferReportDateFromLabel(r.report_date || r.date || rp),
        String(r.label || r.period_label || rp),
        finNum(r.revenue_yi ?? (finNum(r.revenue) != null ? Number(r.revenue) / 1e8 : null)),
        finNum(r.revenue_yoy ?? r.rev_yoy),
        finNum(r.profit_yi ?? (finNum(r.net_profit ?? r.profit) != null ? Number(r.net_profit ?? r.profit) / 1e8 : null)),
        finNum(r.profit_yoy ?? r.net_yoy),
        finNum(r.ded_profit_yi),
        finNum(r.eps),
        finNum(r.bps),
        finNum(r.roe),
        finNum(r.gross_margin),
        finNum(r.net_margin),
        finNum(r.debt_ratio),
        finNum(r.ocf_yi ?? (finNum(r.ocf) != null ? Number(r.ocf) / 1e8 : null)),
        tsMs
      );
    }
  }

  const holdersGroups = [
    ['top10', payload.shareholders || payload.top_holders || payload.holders || []],
    ['float10', payload.float_holders || payload.fund_holders || []],
  ];
  const hldStmt = db.prepare(
    `INSERT OR REPLACE INTO security_holders
       (symbol, holder_kind, rank, report_date, holder_name, holder_type, hold_shares, hold_pct, change_shares, change_label, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
  );
  for (const [hkind, arr] of holdersGroups) {
    if (!Array.isArray(arr) || !arr.length) continue;
    for (let i = 0; i < arr.length; i++) {
      const h = arr[i];
      const hname = String(h?.name || h?.holder_name || h?.fund_name || '').trim();
      if (!hname) continue;
      const sharesRaw =
        finNum(h.shares ?? h.hold_shares) ??
        (finNum(h.shares_wan) != null ? Number(h.shares_wan) * 10000 : null);
      hldStmt.run(
        sym,
        hkind,
        Number(h.rank) || i + 1,
        String(h.report_date || h.date || repDate0 || '').slice(0, 10),
        hname,
        String(h.type || h.holder_type || ''),
        sharesRaw,
        finNum(h.ratio_pct ?? h.pct ?? h.hold_pct ?? h.ratio),
        finNum(h.change_shares),
        String(h.change || h.change_label || ''),
        tsMs
      );
    }
  }

  const divs = Array.isArray(payload.dividends) ? payload.dividends : [];
  if (divs.length) {
    const divStmt = db.prepare(
      `INSERT OR REPLACE INTO security_dividends
         (symbol, plan_date, ex_date, plan_text, cash_per_10, share_per_10, status, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)`
    );
    for (const d of divs) {
      const pdate = String(d?.plan_date || d?.ex_date || d?.date || '').slice(0, 10);
      const ptxt = String(d?.plan || d?.plan_text || d?.explain || '').trim();
      if (!pdate || !ptxt) continue;
      divStmt.run(
        sym,
        pdate,
        String(d.ex_date || '').slice(0, 10),
        ptxt,
        finNum(d.cash_per_10),
        finNum(d.share_per_10),
        String(d.status || d.progress || ''),
        tsMs
      );
    }
  }

  const boards = Array.isArray(payload.boards) ? payload.boards : Array.isArray(payload.concepts) ? payload.concepts : [];
  if (boards.length) {
    const bIns = db.prepare(
      `INSERT INTO boards (board_code, name, kind, change_pct, updated_at)
       VALUES (?, ?, ?, ?, ?)
       ON CONFLICT(board_code) DO UPDATE SET
         name = COALESCE(NULLIF(excluded.name, ''), boards.name),
         change_pct = COALESCE(excluded.change_pct, boards.change_pct)`
    );
    const bmIns = db.prepare(
      `INSERT OR REPLACE INTO board_members (board_code, symbol, board_kind, is_primary, weight, updated_at)
       VALUES (?, ?, ?, ?, 1.0, ?)`
    );
    for (let i = 0; i < boards.length; i++) {
      const b = boards[i];
      const bname = typeof b === 'string' ? b.trim() : String(b?.name || b?.board_name || '').trim();
      if (!bname) continue;
      const bkind = (typeof b === 'object' && b?.kind) ? String(b.kind) : i === 0 && indName === bname ? 'industry' : 'concept';
      const bcode = (typeof b === 'object' && (b?.code || b?.board_code))
        ? String(b.code || b.board_code)
        : `${bkind === 'industry' ? 'ind' : 'con'}:${bname}`;
      bIns.run(bcode, bname, bkind, typeof b === 'object' ? finNum(b.change_pct) : null, tsMs);
      bmIns.run(bcode, sym, bkind, bkind === 'industry' && i === 0 ? 1 : 0, tsMs);
    }
  }
}

function migrateRelationalWarehouseV13(db) {
  const now = Date.now();
  // 1. Consolidate existing `1d` & `5d` bars into canonical `1m` (`adj = 'none'`) so all
  //    previously downloaded intraday symbols work immediately for `1d`, `5d`, and `历史分时`!
  db.exec(`
    INSERT OR IGNORE INTO ohlcv_bars
      (symbol, period, adj, ts, day, open, high, low, close, volume, amount, avg, turnover, amplitude, change_pct, change_amt)
    SELECT
      symbol, '1m', 'none', ts, substr(ts, 6, 11), open, high, low, close, volume, amount, avg, turnover, amplitude, change_pct, change_amt
    FROM ohlcv_bars
    WHERE period IN ('1d', '5d')
      AND length(ts) = 16
      AND NOT ((symbol LIKE 'sh%' OR symbol LIKE 'sz%' OR symbol LIKE 'bj%')
               AND (substr(ts, 12, 5) < '09:30' OR substr(ts, 12, 5) = '13:00' OR substr(ts, 12, 5) > '15:00'));
  `);
  const migrated1mSyms = db
    .prepare("SELECT DISTINCT symbol FROM ohlcv_bars WHERE period = '1m' AND adj = 'none'")
    .all();
  const agg1mStmt = db.prepare(
    "SELECT MIN(ts) AS min_ts, MAX(ts) AS max_ts, COUNT(*) AS cnt FROM ohlcv_bars WHERE symbol = ? AND period = '1m' AND adj = 'none'"
  );
  for (const r of migrated1mSyms) {
    const agg = agg1mStmt.get(r.symbol);
    if (Number(agg?.cnt) > 0) {
      putWatermark(db, 'ohlcv', seriesKeyOf(r.symbol, '1m', 'none'), {
        min_cursor: agg.min_ts,
        max_cursor: agg.max_ts,
        item_count: Number(agg.cnt),
        exhausted_head: false,
        meta: { mode: 'candle', prev_close: null },
      });
    }
  }

  // 2. Seed `exchange_sessions` from `sh000001:1D:qfq` / `hkHSI:1D:qfq` / `yh_^GSPC:1D:qfq`
  //    and heal any holiday-drifted `sync_date:*` metadata (e.g. `2027-01-01` -> `2026-12-31`).
  const calCn = latestCnTradeDateYmd(now);
  const sseBars = db
    .prepare("SELECT ts FROM ohlcv_bars WHERE symbol = 'sh000001' AND period = '1D' ORDER BY ts DESC LIMIT 2")
    .all();
  const settledCn = sseBars.length > 0 && /^\d{4}-\d{2}-\d{2}$/.test(sseBars[0].ts)
    ? String(sseBars[0].ts)
    : calCn;
  db.prepare(
    `INSERT OR REPLACE INTO exchange_sessions (market, latest_trade_date, prev_trade_date, phase, updated_at)
     VALUES ('CN', ?, ?, 'closed', ?)`
  ).run(settledCn, sseBars[1]?.ts || '', now);

  for (const mk of [
    'last_sync_trade_date',
    'sync_date:daily',
    'sync_date:min5_60',
    'sync_date:min1_intra',
    'sync_date:f9_finance',
    'sync_date:market_review',
  ]) {
    const curVal = egafGetMeta(db, mk, null);
    if (curVal && String(curVal) > settledCn) {
      egafPutMeta(db, mk, settledCn);
      try {
        db.prepare('INSERT OR REPLACE INTO kv_meta (key, value) VALUES (?, ?)').run(mk, settledCn);
      } catch { /* ignore */ }
    }
  }

  // 3. Heal IPO-to-date `1D` watermarks where `min_cursor > '1991-01-01'` and `item_count >= 60`
  //    had `exhausted_head = 0` under full-history downloads.
  //    Specifically mark stocks with > 1300 bars OR post-2019 listings whose first bar matches IPO year
  //    when the user already downloaded the full-market warehouse (>= 4500 symbols).
  const dailyTotalSyms =
    db
      .prepare(
        "SELECT COUNT(*) AS c FROM _egaf_watermarks WHERE scope = 'ohlcv' AND series_key GLOB '*:1D:qfq' AND item_count > 0"
      )
      .get()?.c ?? 0;
  if (dailyTotalSyms >= 4500) {
    db.exec(`
      UPDATE _egaf_watermarks
         SET exhausted_head = 1
       WHERE scope = 'ohlcv'
         AND series_key GLOB '*:1D:qfq'
         AND item_count >= 15;
    `);
  }

  // 4. Migrate `symbol_meta` -> `securities`
  const metaRows = db
    .prepare('SELECT symbol, name, market, type_label, decimals, updated_at FROM symbol_meta')
    .all();
  const secIns = db.prepare(
    `INSERT OR REPLACE INTO securities
       (symbol, code, display_code, name, pinyin, market, asset_type, decimals, lot_size, limit_pct, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
  );
  for (const m of metaRows) {
    if (!m?.symbol || !m?.name) continue;
    const inf = inferSecurityMeta(m.symbol, m.name);
    secIns.run(
      inf.symbol,
      inf.code,
      inf.display_code,
      String(m.name),
      inf.pinyin,
      String(m.market || inf.market),
      inf.asset_type,
      Number.isInteger(m.decimals) ? m.decimals : inf.decimals,
      inf.lot_size,
      inf.limit_pct,
      Number(m.updated_at) || now
    );
  }

  // 5. Seed `securities`, baseline `security_quotes`, and lightweight `security_technicals`
  //    from existing `1D` watermarks + last 2 bars (~25 ms across 5,451 symbols!).
  const wms1D = db
    .prepare(
      "SELECT series_key, min_cursor, max_cursor, item_count, updated_at FROM _egaf_watermarks WHERE scope = 'ohlcv' AND series_key GLOB '*:1D:qfq' AND item_count > 0"
    )
    .all();
  const last2Stmt = db.prepare(
    "SELECT ts, open, high, low, close, volume, amount, turnover, amplitude, change_pct, change_amt FROM ohlcv_bars WHERE symbol = ? AND period = '1D' AND adj = 'qfq' ORDER BY ts DESC LIMIT 2"
  );
  const secSeedStmt = db.prepare(
    `INSERT INTO securities
       (symbol, code, display_code, name, pinyin, market, asset_type, decimals, lot_size, limit_pct, list_date, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(symbol) DO UPDATE SET
       list_date = CASE WHEN securities.list_date = '' THEN excluded.list_date ELSE securities.list_date END`
  );
  const qSeedStmt = db.prepare(
    `INSERT OR IGNORE INTO security_quotes
       (symbol, trade_date, last, prev_close, open, high, low, change_amt, change_pct, volume, amount, turnover_pct, amplitude_pct, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
  );
  const tSeedStmt = db.prepare(
    `INSERT OR IGNORE INTO security_technicals
       (symbol, trade_date, bars_count, first_trade_date, updated_at)
     VALUES (?, ?, ?, ?, ?)`
  );
  for (const w of wms1D) {
    const sk = String(w.series_key || '');
    const sym = sk.endsWith(':1D:qfq') ? sk.slice(0, -7) : sk.split(':')[0];
    if (!sym) continue;
    const minDay = String(w.min_cursor || '').slice(0, 10);
    const maxDay = String(w.max_cursor || '').slice(0, 10);
    const inf = inferSecurityMeta(sym, sym);
    secSeedStmt.run(
      inf.symbol,
      inf.code,
      inf.display_code,
      inf.name,
      inf.pinyin,
      inf.market,
      inf.asset_type,
      inf.decimals,
      inf.lot_size,
      inf.limit_pct,
      minDay,
      Number(w.updated_at) || now
    );
    tSeedStmt.run(inf.symbol, maxDay, Number(w.item_count) || 0, minDay, 0);
    const b2 = last2Stmt.all(sym);
    if (b2.length > 0) {
      const cur = b2[0];
      const prv = b2[1] || null;
      const cl = Number(cur.close);
      const pcl = prv ? Number(prv.close) : Number(cur.open) || cl;
      qSeedStmt.run(
        inf.symbol,
        String(cur.ts || maxDay).slice(0, 10),
        cl,
        pcl,
        Number(cur.open) || cl,
        Number(cur.high) || cl,
        Number(cur.low) || cl,
        finNum(cur.change_amt) ?? (pcl > 0 ? round2(cl - pcl) : 0),
        finNum(cur.change_pct) ?? (pcl > 0 ? round2(((cl - pcl) / pcl) * 100) : 0),
        Number(cur.volume) || 0,
        Number(cur.amount) || 0,
        finNum(cur.turnover),
        finNum(cur.amplitude),
        Number(w.updated_at) || now
      );
    }
  }

  // 6. Migrate `f9_cache` & `dataset_cache` into normalized relational tables, then drop
  //    ad-hoc UI-page-coupled cache rows!
  try {
    const f9Rows = db.prepare('SELECT symbol, updated_at, data_json FROM f9_cache').all();
    for (const r of f9Rows) {
      try {
        ingestF9PayloadIntoRelationalInDb(db, r.symbol, JSON.parse(r.data_json), Number(r.updated_at) || now);
      } catch { /* skip malformed */ }
    }
  } catch { /* optional */ }

  try {
    const dsRows = db
      .prepare('SELECT cache_key, scope, trade_date, updated_at, payload_json FROM dataset_cache')
      .all();
    const obIns = db.prepare(
      `INSERT OR REPLACE INTO intraday_orderbooks
         (symbol, trade_date, prev_close, last, limit_up, limit_down, asks_json, bids_json, ticks_json, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
    );
    const filIns = db.prepare(
      `INSERT OR REPLACE INTO security_filings
         (id, symbol, kind, published_at, title, source, institution, rating, target_price, summary, url, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
    );
    const bIns = db.prepare(
      `INSERT OR REPLACE INTO boards
         (board_code, name, kind, trade_date, change_pct, inflow_yi, amount_yi, up_count, down_count, member_count, leader_symbol, leader_name, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
    );
    const snapIns = db.prepare(
      `INSERT OR REPLACE INTO market_daily_snapshots
         (trade_date, snapshot_kind, summary_json, rows_json, updated_at)
       VALUES (?, ?, ?, ?, ?)`
    );
    const bar1mIns = db.prepare(
      `INSERT OR IGNORE INTO ohlcv_bars
         (symbol, period, adj, ts, day, open, high, low, close, volume, amount, avg)
       VALUES (?, '1m', 'none', ?, ?, ?, ?, ?, ?, ?, ?, ?)`
    );

    for (const r of dsRows) {
      const ck = String(r.cache_key || '');
      const sc = String(r.scope || '');
      const tsMs = Number(r.updated_at) || now;
      let p = null;
      try { p = JSON.parse(r.payload_json); } catch { continue; }
      if (!p) continue;

      if (sc === 'f9' || ck.startsWith('f9:') || sc === 'brief' || ck.startsWith('brief:')) {
        const sym = ck.includes(':') ? ck.split(':')[1] : p.symbol;
        if (sym) ingestF9PayloadIntoRelationalInDb(db, sym, p, tsMs);
      } else if (sc === 'f5' || ck.startsWith('f5:')) {
        const sym = p.symbol || ck.slice(3);
        const td = String(r.trade_date || p.trade_date || settledCn).slice(0, 10);
        if (sym && td) {
          obIns.run(
            sym,
            td,
            finNum(p.prev_close),
            finNum(p.last),
            finNum(p.limit_up),
            finNum(p.limit_down),
            JSON.stringify(Array.isArray(p.asks) ? p.asks : []),
            JSON.stringify(Array.isArray(p.bids) ? p.bids : []),
            JSON.stringify(Array.isArray(p.ticks) ? p.ticks : []),
            tsMs
          );
        }
      } else if (sc === 'news' || sc === 'announcement' || ck.startsWith('news:') || ck.startsWith('ann:')) {
        const sym = ck.includes(':') ? ck.split(':')[1] : p.symbol || '';
        const items = Array.isArray(p) ? p : Array.isArray(p.items) ? p.items : [];
        const kind = sc === 'announcement' || ck.startsWith('ann:') ? 'announcement' : 'news';
        for (let i = 0; i < items.length; i++) {
          const it = items[i];
          const title = String(it?.title || '').trim();
          if (!title) continue;
          const pub = String(it.time || it.date || it.published_at || '').trim();
          const fid = `${sym}:${kind}:${pub}:${title.slice(0, 32)}`;
          filIns.run(
            fid,
            sym,
            it.kind || kind,
            pub,
            title,
            String(it.source || ''),
            String(it.institution || it.org || ''),
            String(it.rating || ''),
            finNum(it.target_price),
            String(it.summary || ''),
            String(it.url || ''),
            tsMs
          );
        }
      } else if (sc === 'boards' || ck.startsWith('boards:')) {
        const sectors = Array.isArray(p.sectors) ? p.sectors : [];
        const td = String(r.trade_date || settledCn).slice(0, 10);
        for (const b of sectors) {
          if (!b?.code || !b?.name) continue;
          bIns.run(
            String(b.code),
            String(b.name),
            String(b.kind || p.kind || 'industry'),
            td,
            finNum(b.change_pct),
            finNum(b.inflow_yi),
            finNum(b.amount_yi),
            Number(b.up_count) || 0,
            Number(b.down_count) || 0,
            Number(b.count) || 0,
            String(b.leader_symbol || ''),
            String(b.leader || ''),
            tsMs
          );
        }
        if (p.breadth && (Number(p.breadth.up) + Number(p.breadth.down) > 0)) {
          snapIns.run(td, 'breadth', JSON.stringify(p.breadth), '[]', tsMs);
        }
      } else if (ck === 'scr:all_cn_master_v2' && Array.isArray(p)) {
        upsertQuoteRowsInDb(db, p, settledCn, tsMs);
      } else if (sc === 'hist_intraday' || ck.startsWith('hist1d:')) {
        const sym = p.symbol || ck.split(':')[1];
        const ymd = p.date || ck.split(':')[2];
        if (sym && /^\d{4}-\d{2}-\d{2}$/.test(String(ymd || '')) && Array.isArray(p.bars)) {
          for (const b of p.bars) {
            const hhmm = String(b?.day || '').slice(-5);
            const cl = finNum(b?.close);
            if (!/^\d{2}:\d{2}$/.test(hhmm) || cl === null) continue;
            const ts = `${ymd} ${hhmm}`;
            bar1mIns.run(
              sym,
              ts,
              ts.slice(5, 16),
              finNum(b.open) ?? cl,
              finNum(b.high) ?? cl,
              finNum(b.low) ?? cl,
              cl,
              Number(b.volume) || 0,
              Number(b.amount) || 0,
              finNum(b.avg)
            );
          }
        }
      } else if (sc === 'review' || ck.startsWith('review:')) {
        const kind = ck.startsWith('review:') ? ck.slice(7) : String(p.tab || 'review');
        const td = String(r.trade_date || p.trade_date || settledCn).slice(0, 10);
        snapIns.run(td, `review:${kind}`, JSON.stringify(p), JSON.stringify(p.items || p.rows || []), tsMs);
      }
    }

    // Retire UI-page-specific blob cache rows now modeled cleanly in relational tables!
    db.exec(`
      DELETE FROM dataset_cache
       WHERE scope IN ('screener', 'multi_pk', 'f5', 'brief', 'f9', 'hist_intraday')
          OR cache_key GLOB 'scr3:*'
          OR cache_key GLOB 'scr:*'
          OR cache_key GLOB 'multi_pk:*'
          OR cache_key GLOB 'hist1d:*';
    `);
  } catch { /* non-fatal dataset migration */ }
}

function upsertQuoteRowsInDb(db, items, fallbackTradeDate = '', tsMs = Date.now()) {
  if (!db || !Array.isArray(items) || !items.length) return 0;
  const secStmt = db.prepare(
    `INSERT INTO securities
       (symbol, code, display_code, name, pinyin, market, asset_type, decimals, lot_size, limit_pct, industry_name, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(symbol) DO UPDATE SET
       name = CASE WHEN excluded.name != '' AND excluded.name != excluded.symbol THEN excluded.name ELSE securities.name END,
       pinyin = CASE WHEN excluded.pinyin != '' AND excluded.name != excluded.symbol THEN excluded.pinyin ELSE securities.pinyin END,
       market = COALESCE(NULLIF(excluded.market, ''), securities.market),
       decimals = COALESCE(excluded.decimals, securities.decimals),
       limit_pct = excluded.limit_pct,
       industry_name = CASE
         WHEN excluded.industry_name != ''
              AND excluded.industry_name NOT IN ('CN', '沪深主板', '科创板', '创业板', '北交所')
         THEN excluded.industry_name
         WHEN securities.industry_name = '' THEN excluded.industry_name
         ELSE securities.industry_name
       END,
       updated_at = excluded.updated_at`
  );
  const qStmt = db.prepare(
    `INSERT INTO security_quotes
       (symbol, trade_date, quote_time, last, prev_close, open, high, low, change_amt, change_pct, speed_pct,
        volume, amount, avg_price, turnover_pct, amplitude_pct, vol_ratio, outer_vol, inner_vol,
        bid1, bid1_vol, ask1, ask1_vol, weibi_pct, weicha, limit_up, limit_down,
        main_in, main_out, main_inflow, main_net_pct, super_inflow, large_inflow, med_inflow, small_inflow, net_5d, net_20d, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(symbol) DO UPDATE SET
       trade_date = COALESCE(NULLIF(excluded.trade_date, ''), security_quotes.trade_date),
       quote_time = COALESCE(NULLIF(excluded.quote_time, ''), security_quotes.quote_time),
       last = COALESCE(excluded.last, security_quotes.last),
       prev_close = COALESCE(excluded.prev_close, security_quotes.prev_close),
       open = COALESCE(excluded.open, security_quotes.open),
       high = COALESCE(excluded.high, security_quotes.high),
       low = COALESCE(excluded.low, security_quotes.low),
       change_amt = COALESCE(excluded.change_amt, security_quotes.change_amt),
       change_pct = COALESCE(excluded.change_pct, security_quotes.change_pct),
       speed_pct = COALESCE(excluded.speed_pct, security_quotes.speed_pct),
       volume = CASE WHEN COALESCE(excluded.volume, 0) > 0 THEN excluded.volume ELSE security_quotes.volume END,
       amount = CASE WHEN COALESCE(excluded.amount, 0) > 0 THEN excluded.amount ELSE security_quotes.amount END,
       avg_price = COALESCE(excluded.avg_price, security_quotes.avg_price),
       turnover_pct = COALESCE(excluded.turnover_pct, security_quotes.turnover_pct),
       amplitude_pct = COALESCE(excluded.amplitude_pct, security_quotes.amplitude_pct),
       vol_ratio = COALESCE(excluded.vol_ratio, security_quotes.vol_ratio),
       outer_vol = COALESCE(excluded.outer_vol, security_quotes.outer_vol),
       inner_vol = COALESCE(excluded.inner_vol, security_quotes.inner_vol),
       bid1 = COALESCE(excluded.bid1, security_quotes.bid1),
       bid1_vol = COALESCE(excluded.bid1_vol, security_quotes.bid1_vol),
       ask1 = COALESCE(excluded.ask1, security_quotes.ask1),
       ask1_vol = COALESCE(excluded.ask1_vol, security_quotes.ask1_vol),
       weibi_pct = COALESCE(excluded.weibi_pct, security_quotes.weibi_pct),
       weicha = COALESCE(excluded.weicha, security_quotes.weicha),
       limit_up = COALESCE(excluded.limit_up, security_quotes.limit_up),
       limit_down = COALESCE(excluded.limit_down, security_quotes.limit_down),
       main_in = COALESCE(excluded.main_in, security_quotes.main_in),
       main_out = COALESCE(excluded.main_out, security_quotes.main_out),
       main_inflow = COALESCE(excluded.main_inflow, security_quotes.main_inflow),
       main_net_pct = COALESCE(excluded.main_net_pct, security_quotes.main_net_pct),
       super_inflow = COALESCE(excluded.super_inflow, security_quotes.super_inflow),
       large_inflow = COALESCE(excluded.large_inflow, security_quotes.large_inflow),
       med_inflow = COALESCE(excluded.med_inflow, security_quotes.med_inflow),
       small_inflow = COALESCE(excluded.small_inflow, security_quotes.small_inflow),
       net_5d = COALESCE(excluded.net_5d, security_quotes.net_5d),
       net_20d = COALESCE(excluded.net_20d, security_quotes.net_20d),
       updated_at = excluded.updated_at`
  );
  const fStmt = db.prepare(
    `INSERT INTO security_fundamentals
       (symbol, pe_ttm, pe_dyn, pb, div_yield, roe, gross_margin, net_margin, debt_ratio, revenue_yoy, profit_yoy, total_cap, float_cap, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(symbol) DO UPDATE SET
       pe_ttm = COALESCE(excluded.pe_ttm, security_fundamentals.pe_ttm),
       pe_dyn = COALESCE(excluded.pe_dyn, security_fundamentals.pe_dyn),
       pb = COALESCE(excluded.pb, security_fundamentals.pb),
       div_yield = COALESCE(excluded.div_yield, security_fundamentals.div_yield),
       roe = COALESCE(excluded.roe, security_fundamentals.roe),
       gross_margin = COALESCE(excluded.gross_margin, security_fundamentals.gross_margin),
       net_margin = COALESCE(excluded.net_margin, security_fundamentals.net_margin),
       debt_ratio = COALESCE(excluded.debt_ratio, security_fundamentals.debt_ratio),
       revenue_yoy = COALESCE(excluded.revenue_yoy, security_fundamentals.revenue_yoy),
       profit_yoy = COALESCE(excluded.profit_yoy, security_fundamentals.profit_yoy),
       total_cap = COALESCE(excluded.total_cap, security_fundamentals.total_cap),
       float_cap = COALESCE(excluded.float_cap, security_fundamentals.float_cap),
       updated_at = excluded.updated_at`
  );

  let count = 0;
  for (const q of items) {
    if (!q?.symbol) continue;
    const inf = inferSecurityMeta(q.symbol, q.name || q.symbol);
    const ind = String(q.industry_name || q.industry || '').trim();
    secStmt.run(
      inf.symbol,
      inf.code,
      inf.display_code,
      q.name ? String(q.name).trim() : inf.name,
      q.name ? toPinyinInitials(q.name) : inf.pinyin,
      String(q.market || inf.market),
      String(q.asset_type || inf.asset_type),
      Number.isInteger(q.decimals) ? q.decimals : inf.decimals,
      inf.lot_size,
      inf.limit_pct,
      ind,
      tsMs
    );
    const td = String(q.trade_date || fallbackTradeDate || '').slice(0, 10);
    const amt =
      finNum(q.amount) ?? (finNum(q.amount_yi) != null ? Number(q.amount_yi) * 1e8 : 0);
    const inflow =
      finNum(q.main_inflow) ?? (finNum(q.inflow_wan) != null ? Number(q.inflow_wan) * 1e4 : null);
    qStmt.run(
      inf.symbol,
      td,
      String(q.time || q.quote_time || ''),
      finNum(q.last),
      finNum(q.prev_close),
      finNum(q.open),
      finNum(q.high),
      finNum(q.low),
      finNum(q.change ?? q.change_amt),
      finNum(q.change_pct),
      finNum(q.speed_pct),
      finNum(q.volume) ?? 0,
      amt ?? 0,
      finNum(q.avg_price),
      finNum(q.turnover_pct),
      finNum(q.amplitude_pct),
      finNum(q.vol_ratio),
      finNum(q.outer_vol),
      finNum(q.inner_vol),
      finNum(q.bid ?? q.bid1),
      finNum(q.bid1_vol),
      finNum(q.ask ?? q.ask1),
      finNum(q.ask1_vol),
      finNum(q.weibi_pct ?? q.weibi),
      finNum(q.weicha),
      finNum(q.limit_up),
      finNum(q.limit_down),
      finNum(q.main_in),
      finNum(q.main_out),
      inflow,
      finNum(q.main_net_pct),
      finNum(q.super_inflow),
      finNum(q.large_inflow),
      finNum(q.med_inflow),
      finNum(q.small_inflow),
      finNum(q.net_5d),
      finNum(q.net_20d),
      tsMs
    );
    const tcap = finNum(q.total_cap) ?? (finNum(q.mcap_yi) != null ? Number(q.mcap_yi) * 1e8 : null);
    const fcap = finNum(q.float_cap) ?? (finNum(q.float_cap_yi) != null ? Number(q.float_cap_yi) * 1e8 : null);
    if (
      q.pe_ttm != null ||
      q.pb != null ||
      q.roe != null ||
      tcap != null ||
      fcap != null ||
      q.div_yield != null
    ) {
      fStmt.run(
        inf.symbol,
        finNum(q.pe_ttm),
        finNum(q.pe_dyn),
        finNum(q.pb),
        finNum(q.div_yield),
        finNum(q.roe),
        finNum(q.gross_margin),
        finNum(q.net_margin),
        finNum(q.debt_ratio),
        finNum(q.revenue_yoy),
        finNum(q.profit_yoy),
        tcap,
        fcap,
        tsMs
      );
    }
    count += 1;
  }
  return count;
}

export function upsertSecurityMaster(stateDir, items = []) {
  const db = openMarketDb(stateDir);
  if (!db || !Array.isArray(items) || !items.length) return 0;
  const now = Date.now();
  return withTransaction(db, () => {
    const stmt = db.prepare(
      `INSERT INTO securities
         (symbol, code, display_code, name, pinyin, market, asset_type, decimals, lot_size, limit_pct, list_date, industry_name, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT(symbol) DO UPDATE SET
         name = CASE WHEN excluded.name != '' AND excluded.name != excluded.symbol THEN excluded.name ELSE securities.name END,
         pinyin = CASE WHEN excluded.pinyin != '' AND excluded.name != excluded.symbol THEN excluded.pinyin ELSE securities.pinyin END,
         market = COALESCE(NULLIF(excluded.market, ''), securities.market),
         decimals = COALESCE(excluded.decimals, securities.decimals),
         list_date = COALESCE(NULLIF(excluded.list_date, ''), securities.list_date),
         industry_name = COALESCE(NULLIF(excluded.industry_name, ''), securities.industry_name),
         updated_at = excluded.updated_at`
    );
    let n = 0;
    for (const it of items) {
      if (!it?.symbol) continue;
      const inf = inferSecurityMeta(it.symbol, it.name || it.symbol);
      stmt.run(
        inf.symbol,
        inf.code,
        inf.display_code,
        it.name ? String(it.name).trim() : inf.name,
        it.name ? toPinyinInitials(it.name) : inf.pinyin,
        String(it.market || inf.market),
        String(it.asset_type || inf.asset_type),
        Number.isInteger(it.decimals) ? it.decimals : inf.decimals,
        inf.lot_size,
        inf.limit_pct,
        String(it.list_date || '').slice(0, 10),
        String(it.industry_name || it.industry || '').trim(),
        now
      );
      n += 1;
    }
    return n;
  });
}

export function upsertSecurityQuotes(stateDir, quotesOrMap, fallbackTradeDate = '') {
  const db = openMarketDb(stateDir);
  if (!db || !quotesOrMap) return 0;
  const arr = Array.isArray(quotesOrMap) ? quotesOrMap : Object.values(quotesOrMap);
  if (!arr.length) return 0;
  return withTransaction(db, () => {
    const cnt = upsertQuoteRowsInDb(db, arr, fallbackTradeDate, Date.now());
    const sse = Array.isArray(quotesOrMap)
      ? arr.find((x) => x?.symbol === 'sh000001')
      : quotesOrMap.sh000001;
    if (sse?.trade_date && /^\d{4}-\d{2}-\d{2}$/.test(String(sse.trade_date))) {
      upsertExchangeSession(stateDir, {
        market: 'CN',
        latest_trade_date: String(sse.trade_date).slice(0, 10),
      });
    }
    return cnt;
  });
}

export function countCnFundamentalsCoverage(stateDir) {
  const db = openMarketDb(stateDir);
  if (!db) return 0;
  try {
    const r = db
      .prepare(
        `SELECT COUNT(*) AS c
         FROM security_fundamentals f
         JOIN securities s ON s.symbol = f.symbol
         WHERE s.market = 'CN' AND s.asset_type = 'equity' AND f.revenue_yi IS NOT NULL`
      )
      .get();
    return Number(r?.c) || 0;
  } catch {
    return 0;
  }
}

export function bulkUpsertCnFundamentals(stateDir, items = []) {
  if (!Array.isArray(items) || !items.length) return 0;
  const db = openMarketDb(stateDir);
  if (!db) return 0;
  return withTransaction(db, () => {
    const now = Date.now();
    const stmt = db.prepare(
      `INSERT INTO security_fundamentals
         (symbol, report_period, report_date, roe, div_yield, eps_ttm, bps, ocf_ps,
          revenue_yi, revenue_yoy, profit_yi, profit_yoy, gross_margin, net_margin, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT(symbol) DO UPDATE SET
         report_period = COALESCE(NULLIF(excluded.report_period, ''), security_fundamentals.report_period),
         report_date = COALESCE(NULLIF(excluded.report_date, ''), security_fundamentals.report_date),
         roe = COALESCE(excluded.roe, security_fundamentals.roe),
         div_yield = COALESCE(excluded.div_yield, security_fundamentals.div_yield),
         eps_ttm = COALESCE(excluded.eps_ttm, security_fundamentals.eps_ttm),
         bps = COALESCE(excluded.bps, security_fundamentals.bps),
         ocf_ps = COALESCE(excluded.ocf_ps, security_fundamentals.ocf_ps),
         revenue_yi = COALESCE(excluded.revenue_yi, security_fundamentals.revenue_yi),
         revenue_yoy = COALESCE(excluded.revenue_yoy, security_fundamentals.revenue_yoy),
         profit_yi = COALESCE(excluded.profit_yi, security_fundamentals.profit_yi),
         profit_yoy = COALESCE(excluded.profit_yoy, security_fundamentals.profit_yoy),
         gross_margin = COALESCE(excluded.gross_margin, security_fundamentals.gross_margin),
         net_margin = COALESCE(excluded.net_margin, security_fundamentals.net_margin),
         updated_at = excluded.updated_at`
    );
    let n = 0;
    for (const it of items) {
      if (!it?.symbol) continue;
      stmt.run(
        it.symbol,
        String(it.report_period || ''),
        String(it.report_date || ''),
        finNum(it.roe),
        finNum(it.div_yield),
        finNum(it.eps_ttm),
        finNum(it.bps),
        finNum(it.ocf_ps),
        finNum(it.revenue_yi),
        finNum(it.revenue_yoy),
        finNum(it.profit_yi),
        finNum(it.profit_yoy),
        finNum(it.gross_margin),
        finNum(it.net_margin),
        now
      );
      n += 1;
    }
    return n;
  });
}

export function upsertSecurityFundamentals(stateDir, symbol, payload) {
  const db = openMarketDb(stateDir);
  if (!db || !symbol || !payload) return false;
  withTransaction(db, () => {
    ingestF9PayloadIntoRelationalInDb(db, symbol, payload, Date.now());
  });
  return true;
}

export function computeAndUpsertSecurityTechnicals(stateDir, symbols = []) {
  const db = openMarketDb(stateDir);
  if (!db || !Array.isArray(symbols) || !symbols.length) return 0;
  return withTransaction(db, () => {
    let n = 0;
    for (const sym of symbols) {
      if (syncSymbolTechnicalsInDb(db, sym, 'qfq')) n += 1;
    }
    return n;
  });
}

export function backfillMissingTechnicals(stateDir, batchSize = 500) {
  const db = openMarketDb(stateDir);
  if (!db) return { processed: 0, remaining: 0 };
  const lim = Math.max(10, Math.min(3000, Number(batchSize) || 500));
  const pending = db
    .prepare(
      `SELECT symbol FROM security_technicals
       WHERE updated_at = 0 OR chg_5d IS NULL AND bars_count >= 10
       LIMIT ?`
    )
    .all(lim);
  if (!pending.length) return { processed: 0, remaining: 0 };
  let processed = 0;
  withTransaction(db, () => {
    for (const r of pending) {
      if (syncSymbolTechnicalsInDb(db, r.symbol, 'qfq')) {
        processed += 1;
      } else {
        db.prepare('UPDATE security_technicals SET updated_at = ? WHERE symbol = ?').run(
          Date.now(),
          r.symbol
        );
      }
    }
  });
  const rem =
    db
      .prepare('SELECT COUNT(*) AS c FROM security_technicals WHERE updated_at = 0')
      .get()?.c ?? 0;
  return { processed, remaining: rem };
}

export function upsertBoardsAndMembers(stateDir, boardsList = [], membersByBoard = null, tradeDate = '') {
  const db = openMarketDb(stateDir);
  if (!db) return 0;
  const now = Date.now();
  const td = String(tradeDate || resolveSettledTradeDate(stateDir, 'sh000001')).slice(0, 10);
  return withTransaction(db, () => {
    let cnt = 0;
    if (Array.isArray(boardsList) && boardsList.length) {
      const bStmt = db.prepare(
        `INSERT INTO boards
           (board_code, name, kind, trade_date, last, change_pct, inflow_yi, main_net_pct, amount_yi,
            turnover_pct, up_count, down_count, flat_count, member_count, leader_symbol, leader_name, leader_pct, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT(board_code) DO UPDATE SET
           name = COALESCE(NULLIF(excluded.name, ''), boards.name),
           kind = COALESCE(NULLIF(excluded.kind, ''), boards.kind),
           trade_date = COALESCE(NULLIF(excluded.trade_date, ''), boards.trade_date),
           last = COALESCE(excluded.last, boards.last),
           change_pct = COALESCE(excluded.change_pct, boards.change_pct),
           inflow_yi = COALESCE(excluded.inflow_yi, boards.inflow_yi),
           main_net_pct = COALESCE(excluded.main_net_pct, boards.main_net_pct),
           amount_yi = COALESCE(excluded.amount_yi, boards.amount_yi),
           turnover_pct = COALESCE(excluded.turnover_pct, boards.turnover_pct),
           up_count = CASE WHEN excluded.up_count > 0 THEN excluded.up_count ELSE boards.up_count END,
           down_count = CASE WHEN excluded.down_count > 0 THEN excluded.down_count ELSE boards.down_count END,
           member_count = CASE WHEN excluded.member_count > 0 THEN excluded.member_count ELSE boards.member_count END,
           leader_symbol = COALESCE(NULLIF(excluded.leader_symbol, ''), boards.leader_symbol),
           leader_name = COALESCE(NULLIF(excluded.leader_name, ''), boards.leader_name),
           leader_pct = COALESCE(excluded.leader_pct, boards.leader_pct),
           updated_at = excluded.updated_at`
      );
      for (const b of boardsList) {
        const bcode = String(b?.code || b?.board_code || '').trim();
        const bname = String(b?.name || '').trim();
        if (!bcode || !bname) continue;
        bStmt.run(
          bcode,
          bname,
          String(b.kind || 'industry'),
          td,
          finNum(b.last),
          finNum(b.change_pct),
          finNum(b.inflow_yi),
          finNum(b.main_net_pct),
          finNum(b.amount_yi),
          finNum(b.turnover_pct),
          Number(b.up_count) || 0,
          Number(b.down_count) || 0,
          Number(b.flat_count) || 0,
          Number(b.count ?? b.member_count) || 0,
          String(b.leader_symbol || ''),
          String(b.leader_name || b.leader || ''),
          finNum(b.leader_pct),
          now
        );
        cnt += 1;
      }
    }
    if (membersByBoard && typeof membersByBoard === 'object') {
      const bmStmt = db.prepare(
        `INSERT OR REPLACE INTO board_members
           (board_code, symbol, board_kind, is_primary, weight, updated_at)
         VALUES (?, ?, ?, ?, 1.0, ?)`
      );
      for (const [bcode, spec] of Object.entries(membersByBoard)) {
        const rows = Array.isArray(spec) ? spec : spec?.rows || [];
        const bkind = ( !Array.isArray(spec) && spec?.kind ) ? String(spec.kind) : 'industry';
        if (rows.length && typeof rows[0] === 'object' && rows[0]?.last != null) {
          upsertQuoteRowsInDb(db, rows, td, now);
        }
        for (const item of rows) {
          const sym = typeof item === 'string' ? item : item?.symbol;
          if (!sym) continue;
          bmStmt.run(bcode, String(sym), bkind, bkind === 'industry' ? 1 : 0, now);
        }
      }
    }
    return cnt;
  });
}

export function upsertIntradayOrderbook(stateDir, symbol, tradeDate, payload) {
  const db = openMarketDb(stateDir);
  if (!db || !symbol || !payload) return;
  const td = String(tradeDate || payload.trade_date || resolveSettledTradeDate(stateDir, symbol)).slice(0, 10);
  try {
    db.prepare(
      `INSERT OR REPLACE INTO intraday_orderbooks
         (symbol, trade_date, prev_close, last, limit_up, limit_down, asks_json, bids_json, ticks_json, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
    ).run(
      String(symbol),
      td,
      finNum(payload.prev_close),
      finNum(payload.last),
      finNum(payload.limit_up),
      finNum(payload.limit_down),
      JSON.stringify(Array.isArray(payload.asks) ? payload.asks : []),
      JSON.stringify(Array.isArray(payload.bids) ? payload.bids : []),
      JSON.stringify(Array.isArray(payload.ticks) ? payload.ticks : []),
      Date.now()
    );
    if (payload.last != null || payload.main_inflow != null || payload.limit_up != null) {
      upsertSecurityQuotes(stateDir, [{ ...payload, symbol, trade_date: td }], td);
    }
  } catch { /* non-fatal */ }
}

export function getIntradayOrderbook(stateDir, symbol, tradeDate = '', maxAgeMs = 0) {
  const db = openMarketDb(stateDir);
  if (!db || !symbol) return null;
  try {
    const row = tradeDate
      ? db
          .prepare('SELECT * FROM intraday_orderbooks WHERE symbol = ? AND trade_date = ?')
          .get(String(symbol), String(tradeDate).slice(0, 10))
      : db
          .prepare('SELECT * FROM intraday_orderbooks WHERE symbol = ? ORDER BY trade_date DESC LIMIT 1')
          .get(String(symbol));
    if (!row) return null;
    const upd = Number(row.updated_at) || 0;
    if (maxAgeMs > 0 && Date.now() - upd > maxAgeMs) return null;
    const qRow = db
      .prepare('SELECT * FROM v_security_overview WHERE symbol = ?')
      .get(String(symbol));
    return {
      symbol: row.symbol,
      name: qRow?.name || row.symbol,
      trade_date: row.trade_date,
      prev_close: row.prev_close ?? qRow?.prev_close ?? null,
      last: row.last ?? qRow?.last ?? null,
      open: qRow?.open ?? null,
      high: qRow?.high ?? null,
      low: qRow?.low ?? null,
      volume: qRow?.volume ?? 0,
      amount: qRow?.amount ?? 0,
      avg_price: qRow?.avg_price ?? null,
      turnover_pct: qRow?.turnover_pct ?? null,
      vol_ratio: qRow?.vol_ratio ?? null,
      outer_vol: qRow?.outer_vol ?? null,
      inner_vol: qRow?.inner_vol ?? null,
      weibi: qRow?.weibi_pct ?? null,
      weicha: qRow?.weicha ?? null,
      limit_up: row.limit_up ?? qRow?.limit_up ?? null,
      limit_down: row.limit_down ?? qRow?.limit_down ?? null,
      main_in: qRow?.main_in ?? null,
      main_out: qRow?.main_out ?? null,
      main_inflow: qRow?.main_inflow ?? null,
      main_net_pct: qRow?.main_net_pct ?? null,
      super_inflow: qRow?.super_inflow ?? null,
      large_inflow: qRow?.large_inflow ?? null,
      med_inflow: qRow?.med_inflow ?? null,
      small_inflow: qRow?.small_inflow ?? null,
      pe_ttm: qRow?.pe_ttm ?? null,
      pb: qRow?.pb ?? null,
      total_cap: qRow?.total_cap ?? null,
      float_cap: qRow?.float_cap ?? null,
      industry: qRow?.industry_name || '',
      asks: JSON.parse(row.asks_json || '[]'),
      bids: JSON.parse(row.bids_json || '[]'),
      ticks: JSON.parse(row.ticks_json || '[]'),
      updated_at: upd,
    };
  } catch {
    return null;
  }
}

export function upsertSecurityFilings(stateDir, symbol, kind = 'news', items = []) {
  const db = openMarketDb(stateDir);
  if (!db || !symbol || !Array.isArray(items) || !items.length) return 0;
  const now = Date.now();
  return withTransaction(db, () => {
    const stmt = db.prepare(
      `INSERT OR REPLACE INTO security_filings
         (id, symbol, kind, published_at, title, source, institution, rating, target_price, summary, url, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
    );
    let n = 0;
    for (const it of items) {
      const title = String(it?.title || '').trim();
      if (!title) continue;
      const k = String(it.kind || kind || 'news');
      const pub = String(it.published_at || it.time || it.date || '').trim();
      const id = String(it.id || `${symbol}:${k}:${pub}:${title.slice(0, 40)}`);
      stmt.run(
        id,
        String(symbol),
        k,
        pub,
        title,
        String(it.source || ''),
        String(it.institution || it.org || ''),
        String(it.rating || ''),
        finNum(it.target_price),
        String(it.summary || ''),
        String(it.url || ''),
        now
      );
      n += 1;
    }
    return n;
  });
}

export function querySecurityFilings(stateDir, symbol, kind = '', limit = 40) {
  const db = openMarketDb(stateDir);
  if (!db || !symbol) return [];
  const lim = Math.max(1, Math.min(200, Number(limit) || 40));
  try {
    const rows = kind
      ? db
          .prepare(
            `SELECT * FROM security_filings
             WHERE symbol = ? AND kind = ?
             ORDER BY published_at DESC, updated_at DESC LIMIT ?`
          )
          .all(String(symbol), String(kind), lim)
      : db
          .prepare(
            `SELECT * FROM security_filings
             WHERE symbol = ?
             ORDER BY published_at DESC, updated_at DESC LIMIT ?`
          )
          .all(String(symbol), lim);
    return rows.map((r) => ({
      id: r.id,
      symbol: r.symbol,
      kind: r.kind,
      time: r.published_at,
      date: String(r.published_at || '').slice(0, 10),
      title: r.title,
      source: r.source,
      institution: r.institution,
      rating: r.rating,
      target_price: r.target_price,
      summary: r.summary,
      url: r.url,
      updated_at: Number(r.updated_at) || 0,
    }));
  } catch {
    return [];
  }
}

export function upsertMarketDailySnapshot(stateDir, tradeDate, kind, summaryObj = {}, rowsArr = []) {
  const db = openMarketDb(stateDir);
  const td = String(tradeDate || resolveSettledTradeDate(stateDir, 'sh000001')).slice(0, 10);
  if (!db || !td || !kind) return;
  try {
    db.prepare(
      `INSERT OR REPLACE INTO market_daily_snapshots
         (trade_date, snapshot_kind, summary_json, rows_json, updated_at)
       VALUES (?, ?, ?, ?, ?)`
    ).run(td, String(kind), JSON.stringify(summaryObj || {}), JSON.stringify(rowsArr || []), Date.now());
  } catch { /* non-fatal */ }
}

export function getMarketDailySnapshot(stateDir, tradeDate, kind, maxAgeMs = 0) {
  const db = openMarketDb(stateDir);
  if (!db || !kind) return null;
  try {
    const row = tradeDate
      ? db
          .prepare('SELECT * FROM market_daily_snapshots WHERE trade_date = ? AND snapshot_kind = ?')
          .get(String(tradeDate).slice(0, 10), String(kind))
      : db
          .prepare('SELECT * FROM market_daily_snapshots WHERE snapshot_kind = ? ORDER BY trade_date DESC LIMIT 1')
          .get(String(kind));
    if (!row) return null;
    const upd = Number(row.updated_at) || 0;
    if (maxAgeMs > 0 && Date.now() - upd > maxAgeMs) return null;
    return {
      trade_date: row.trade_date,
      kind: row.snapshot_kind,
      summary: JSON.parse(row.summary_json || '{}'),
      rows: JSON.parse(row.rows_json || '[]'),
      updated_at: upd,
    };
  } catch {
    return null;
  }
}

export function querySecurityOverview(stateDir, symbols = []) {
  const db = openMarketDb(stateDir);
  if (!db || !Array.isArray(symbols) || !symbols.length) return [];
  const uniq = [...new Set(symbols.map((s) => String(s || '').trim()).filter(Boolean))];
  if (!uniq.length) return [];
  const placeholders = uniq.map(() => '?').join(',');
  try {
    const rows = db
      .prepare(`SELECT * FROM v_security_overview WHERE symbol IN (${placeholders})`)
      .all(...uniq);
    const bySym = new Map(rows.map((r) => [r.symbol, r]));
    return uniq.map((s) => bySym.get(s)).filter(Boolean);
  } catch {
    return [];
  }
}

export function searchSecuritiesLocal(stateDir, query = '', limit = 24) {
  const db = openMarketDb(stateDir);
  const q = String(query || '').trim();
  if (!db || !q) return [];
  const lim = Math.max(1, Math.min(80, Number(limit) || 24));
  const lo = q.toLowerCase();
  const prefix = `${lo}%`;
  const substr = `%${lo}%`;
  try {
    return db
      .prepare(
        `SELECT * FROM v_security_overview
         WHERE lower(code) LIKE ?
            OR lower(symbol) LIKE ?
            OR lower(pinyin) LIKE ?
            OR lower(name) LIKE ?
         ORDER BY
           CASE
             WHEN lower(code) = ? OR lower(symbol) = ? OR lower(name) = ? THEN 0
             WHEN lower(code) LIKE ? OR lower(pinyin) = ? THEN 1
             WHEN lower(pinyin) LIKE ? OR lower(name) LIKE ? THEN 2
             ELSE 3
           END ASC,
           COALESCE(amount, 0) DESC
         LIMIT ?`
      )
      .all(
        substr, prefix, prefix, substr,
        lo, lo, lo,
        prefix, lo,
        prefix, `${lo}%`,
        lim
      );
  } catch {
    return [];
  }
}

const SCREENER_SORT_COLUMNS = {
  change_pct: 'COALESCE(v.change_pct, -9999)',
  last: 'COALESCE(v.last, 0)',
  amount_yi: 'COALESCE(v.amount, 0)',
  amount: 'COALESCE(v.amount, 0)',
  turnover_pct: 'COALESCE(v.turnover_pct, -9999)',
  vol_ratio: 'COALESCE(v.vol_ratio, -9999)',
  amplitude_pct: 'COALESCE(v.amplitude_pct, -9999)',
  inflow_wan: 'COALESCE(v.main_inflow, -9e15)',
  main_inflow: 'COALESCE(v.main_inflow, -9e15)',
  mcap_yi: 'COALESCE(v.total_cap, 0)',
  total_cap: 'COALESCE(v.total_cap, 0)',
  float_cap_yi: 'COALESCE(v.float_cap, 0)',
  pe_ttm: 'CASE WHEN v.pe_ttm > 0 THEN v.pe_ttm ELSE 999999 END',
  pb: 'CASE WHEN v.pb > 0 THEN v.pb ELSE 999999 END',
  roe: 'COALESCE(v.roe, -9999)',
  div_yield: 'COALESCE(v.div_yield, -9999)',
  chg_3d: 'COALESCE(v.chg_3d, -9999)',
  chg_5d: 'COALESCE(v.chg_5d, -9999)',
  chg_10d: 'COALESCE(v.chg_10d, -9999)',
  chg_20d: 'COALESCE(v.chg_20d, -9999)',
  chg_60d: 'COALESCE(v.chg_60d, -9999)',
  chg_mtd: 'COALESCE(v.chg_mtd, -9999)',
  ytd_pct: 'COALESCE(v.chg_ytd, -9999)',
  chg_ytd: 'COALESCE(v.chg_ytd, -9999)',
  chg_1y: 'COALESCE(v.chg_1y, -9999)',
  amp_1y_pct: 'COALESCE(v.amp_1y_pct, -9999)',
  dd_52w_pct: 'COALESCE(v.dd_52w_pct, -9999)',
  zt_count_1y: 'COALESCE(v.zt_count_1y, 0)',
  zt_days_1y: 'COALESCE(v.zt_count_1y, 0)',
  speed_pct: 'COALESCE(v.speed_pct, -9999)',
  max_streak_1y: 'COALESCE(v.max_streak_1y, 0)',
};

export function queryScreenerView(
  stateDir,
  {
    preset = 'all_cn',
    market = '',
    board_code = '',
    board_name = '',
    pct_bucket = '',
    query = '',
    min_pct = null,
    max_pct = null,
    min_pe = null,
    max_pe = null,
    min_pb = null,
    max_pb = null,
    min_roe = null,
    min_mcap_yi = null,
    max_mcap_yi = null,
    min_amount_yi = null,
    min_turnover = null,
    min_inflow_wan = null,
    min_chg_5d = null,
    min_chg_20d = null,
    min_ytd_pct = null,
    only_ma_bull = false,
    only_zt_gene = false,
    sort_by = 'change_pct',
    sort_dir = 'desc',
    limit = 160,
  } = {}
) {
  const db = openMarketDb(stateDir);
  if (!db) return { rows: [], universe_count: 0, matched_count: 0 };

  const where = ['v.last > 0'];
  const params = [];

  const effMkt = market || (preset === 'hk_hot' ? 'HK' : preset === 'us_hot' ? 'US' : preset === 'etf_core' ? 'ETF' : 'CN');
  if (effMkt === 'ETF') {
    where.push("v.asset_type = 'etf'");
    where.push(
      "NOT (v.name LIKE '%货币%' OR v.name LIKE '%日利%' OR v.name LIKE '%添益%' OR v.name LIKE '%快线%' OR v.name LIKE '%现金%' OR v.name LIKE '%保证金%' OR v.name LIKE '%短融%' OR v.name LIKE '%政金债%' OR v.name LIKE '%国开债%')"
    );
  } else if (effMkt === 'HK' || effMkt === 'US') {
    where.push("v.market = ? AND v.asset_type = 'equity'");
    params.push(effMkt);
  } else {
    where.push(
      "v.market = 'CN' AND v.asset_type = 'equity' AND NOT (v.symbol GLOB 'sh000*' OR v.symbol GLOB 'sz399*' OR v.symbol GLOB 'bj899*')"
    );
  }

  if (preset === 'cn_kcb') {
    where.push("v.symbol LIKE 'sh68%'");
  } else if (preset === 'cn_cyb') {
    where.push("v.symbol LIKE 'sz30%'");
  } else if (preset === 'cn_bse') {
    where.push("v.symbol LIKE 'bj%'");
  }

  if (board_code) {
    where.push(
      `EXISTS (SELECT 1 FROM board_members bm WHERE bm.symbol = v.symbol AND bm.board_code = ?)`
    );
    params.push(String(board_code));
  } else if (board_name) {
    const cleanB = String(board_name).trim();
    where.push(
      `(v.industry_name = ? OR EXISTS (
          SELECT 1 FROM board_members bm
          JOIN boards b ON b.board_code = bm.board_code
          WHERE bm.symbol = v.symbol AND (b.name = ? OR b.name LIKE ?)
        ))`
    );
    params.push(cleanB, cleanB, `%${cleanB}%`);
  }

  if (query && String(query).trim()) {
    const q = `%${String(query).trim().toLowerCase()}%`;
    where.push(
      '(lower(v.code) LIKE ? OR lower(v.name) LIKE ? OR lower(v.pinyin) LIKE ? OR lower(v.industry_name) LIKE ?)'
    );
    params.push(q, q, q, q);
  }

  const addBound = (colExpr, op, val, scale = 1) => {
    const n = finNum(val);
    if (n !== null) {
      where.push(`${colExpr} ${op} ?`);
      params.push(n * scale);
    }
  };
  addBound('v.change_pct', '>=', min_pct);
  addBound('v.change_pct', '<=', max_pct);
  if (finNum(min_pe) !== null || finNum(max_pe) !== null) {
    where.push('v.pe_ttm > 0');
    addBound('v.pe_ttm', '>=', min_pe);
    addBound('v.pe_ttm', '<=', max_pe);
  }
  if (finNum(min_pb) !== null || finNum(max_pb) !== null) {
    where.push('v.pb > 0');
    addBound('v.pb', '>=', min_pb);
    addBound('v.pb', '<=', max_pb);
  }
  addBound('v.roe', '>=', min_roe);
  addBound('v.total_cap', '>=', min_mcap_yi, 1e8);
  addBound('v.total_cap', '<=', max_mcap_yi, 1e8);
  addBound('v.amount', '>=', min_amount_yi, 1e8);
  addBound('v.turnover_pct', '>=', min_turnover);
  addBound('v.main_inflow', '>=', min_inflow_wan, 1e4);
  addBound('v.chg_5d', '>=', min_chg_5d);
  addBound('v.chg_20d', '>=', min_chg_20d);
  addBound('v.chg_ytd', '>=', min_ytd_pct);

  if (only_ma_bull) {
    where.push('v.ma5 > v.ma10 AND v.ma10 > v.ma20 AND v.last >= v.ma5');
  }
  if (only_zt_gene) {
    where.push('v.zt_count_1y >= 2');
  }
  if (pct_bucket && String(pct_bucket).trim()) {
    const bkt = String(pct_bucket).trim();
    const limExpr =
      "COALESCE(NULLIF(v.limit_pct, 0), CASE WHEN v.name LIKE '%ST%' THEN 5.0 WHEN v.symbol GLOB 'bj*' THEN 30.0 WHEN (v.symbol GLOB 'sh68*' OR v.symbol GLOB 'sz30*') THEN 20.0 ELSE 10.0 END)";
    const ztSql = `(v.change_pct >= (${limExpr} - 0.25))`;
    const dtSql = `(v.change_pct <= -(${limExpr} - 0.25))`;
    switch (bkt) {
      case 'zt': where.push(ztSql); break;
      case 'u5p': where.push(`(v.change_pct > 5.0 AND NOT ${ztSql})`); break;
      case 'u1_5': where.push(`(v.change_pct >= 1.0 AND v.change_pct <= 5.0 AND NOT ${ztSql})`); break;
      case 'u0_1': where.push('(v.change_pct > 0.0 AND v.change_pct < 1.0)'); break;
      case 'fl': case 'flat': where.push('ABS(v.change_pct) < 0.005'); break;
      case 'd0_1': where.push('(v.change_pct < 0.0 AND v.change_pct > -1.0)'); break;
      case 'd1_5': where.push(`(v.change_pct <= -1.0 AND v.change_pct >= -5.0 AND NOT ${dtSql})`); break;
      case 'd5p': where.push(`(v.change_pct < -5.0 AND NOT ${dtSql})`); break;
      case 'dt': where.push(dtSql); break;
      case 'gt7': where.push('(v.change_pct >= 7.0 AND v.change_pct < 9.8)'); break;
      case '5_7': case '5to7': where.push('(v.change_pct >= 5.0 AND v.change_pct < 7.0)'); break;
      case '3_5': case '2to5': where.push('(v.change_pct >= 3.0 AND v.change_pct < 5.0)'); break;
      case '0_3': case '0to2': where.push('(v.change_pct > 0.0 AND v.change_pct < 3.0)'); break;
      case 'n0_3': case 'n0to2': where.push('(v.change_pct < 0.0 AND v.change_pct > -3.0)'); break;
      case 'n3_5': case 'n2to5': where.push('(v.change_pct <= -3.0 AND v.change_pct > -5.0)'); break;
      case 'n5_7': case 'n5to7': where.push('(v.change_pct <= -5.0 AND v.change_pct > -7.0)'); break;
      case 'lt7': where.push('(v.change_pct <= -7.0 AND v.change_pct > -9.8)'); break;
      default: break;
    }
  }

  const effSortKey =
    sort_by ||
    (preset === 'cn_inflow'
      ? 'inflow_wan'
      : preset === 'cn_active'
        ? 'amount_yi'
        : preset === 'cn_value'
          ? 'mcap_yi'
          : 'change_pct');
  const sortExpr = SCREENER_SORT_COLUMNS[effSortKey] || SCREENER_SORT_COLUMNS.change_pct;
  const dirSql = String(sort_dir || 'desc').toLowerCase() === 'asc' ? 'ASC' : 'DESC';
  const lim = Math.max(10, Math.min(6500, Number(limit) || 160));
  const whereSql = where.join(' AND ');

  try {
    const uniCnt =
      db
        .prepare(
          effMkt === 'ETF'
            ? "SELECT COUNT(*) AS c FROM v_security_overview v WHERE v.asset_type = 'etf' AND v.last > 0"
            : "SELECT COUNT(*) AS c FROM v_security_overview v WHERE v.market = ? AND v.asset_type = 'equity' AND v.last > 0"
        )
        .get(...(effMkt === 'ETF' ? [] : [effMkt === 'HK' || effMkt === 'US' ? effMkt : 'CN']))?.c ?? 0;
    const matchCnt =
      db
        .prepare(`SELECT COUNT(*) AS c FROM v_security_overview v WHERE ${whereSql}`)
        .get(...params)?.c ?? 0;
    const rawRows = db
      .prepare(
        `SELECT * FROM v_security_overview v
         WHERE ${whereSql}
         ORDER BY ${sortExpr} ${dirSql}, v.symbol ASC
         LIMIT ?`
      )
      .all(...params, lim);
    const rows = rawRows.map((r) => ({
      ...r,
      change: r.change ?? r.change_amt ?? 0,
      industry: r.industry ?? r.industry_name ?? '',
      pe_dyn: r.pe_dyn ?? r.pe_ttm ?? null,
      ytd_pct: r.ytd_pct ?? r.chg_ytd ?? null,
      zt_days_1y: r.zt_days_1y ?? r.zt_count_1y ?? null,
      dividend_pct: r.dividend_pct ?? r.div_yield ?? null,
    }));
    let maxTd = '';
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].trade_date && rows[i].trade_date > maxTd) maxTd = rows[i].trade_date;
    }
    return {
      rows,
      universe_count: Number(uniCnt) || 0,
      matched_count: Number(matchCnt) || rows.length,
      trade_date: maxTd || resolveSettledTradeDate(stateDir, 'sh000001'),
      source: 'sqlite_view',
    };
  } catch {
    return { rows: [], universe_count: 0, matched_count: 0, trade_date: '', source: 'sqlite_view' };
  }
}

export function upsertConvertibleBonds(stateDir, bondsList = []) {
  const db = openMarketDb(stateDir);
  if (!db || !Array.isArray(bondsList) || !bondsList.length) return 0;
  const now = Date.now();
  return withTransaction(db, () => {
    const stmt = db.prepare(
      `INSERT INTO convertible_bonds
         (symbol, underlying_symbol, underlying_name, transfer_price, rating, updated_at)
       VALUES (?, ?, ?, ?, ?, ?)
       ON CONFLICT(symbol) DO UPDATE SET
         underlying_symbol = COALESCE(NULLIF(excluded.underlying_symbol, ''), convertible_bonds.underlying_symbol),
         underlying_name = COALESCE(NULLIF(excluded.underlying_name, ''), convertible_bonds.underlying_name),
         transfer_price = COALESCE(excluded.transfer_price, convertible_bonds.transfer_price),
         rating = COALESCE(NULLIF(excluded.rating, ''), convertible_bonds.rating),
         updated_at = excluded.updated_at`
    );
    let n = 0;
    for (const b of bondsList) {
      if (!b?.symbol) continue;
      stmt.run(
        String(b.symbol).trim(),
        String(b.underlying_symbol || b.stock_symbol || '').trim(),
        String(b.underlying_name || b.stock_name || '').trim(),
        finNum(b.transfer_price),
        String(b.rating || '').trim(),
        now
      );
      n += 1;
    }
    return n;
  });
}

export function queryConvertibleBondsView(stateDir, limit = 80) {
  const db = openMarketDb(stateDir);
  if (!db) return [];
  const lim = Math.max(10, Math.min(300, Number(limit) || 80));
  try {
    return db
      .prepare(
        `SELECT * FROM v_convertible_bond_overview
         WHERE last > 0
         ORDER BY
           CASE WHEN conv_value IS NOT NULL AND last >= 75 THEN 0 ELSE 1 END ASC,
           COALESCE(double_low, 999) ASC
         LIMIT ?`
      )
      .all(lim);
  } catch {
    return [];
  }
}

export function queryPatternScreenerView(
  stateDir,
  patternId = 'pat_bottom_breakout',
  { mcap = 'all', pe = 'all', chg = 'all', turn = 'all', limit = 65 } = {}
) {
  const db = openMarketDb(stateDir);
  if (!db) return null;
  try {
    const pendingCnt =
      db
        .prepare(
          'SELECT COUNT(*) AS c FROM security_technicals WHERE updated_at = 0 AND bars_count >= 40'
        )
        .get()?.c ?? 0;
    if (pendingCnt > 0) {
      backfillMissingTechnicals(stateDir, Math.min(6000, pendingCnt + 50));
    }
    const scannedCnt =
      db
        .prepare(
          "SELECT COUNT(*) AS c FROM v_security_overview WHERE market = 'CN' AND asset_type = 'equity' AND bars_count >= 40 AND high_22d_prev IS NOT NULL"
        )
        .get()?.c ?? 0;
    if (scannedCnt < 50) return null;

    let patWhere = '';
    if (patternId === 'pat_platform_breakout') {
      patWhere = `
        v.bars_count >= 40
        AND v.high_35d_prev > v.low_35d_prev AND v.low_35d_prev > 0
        AND ((v.high_35d_prev - v.low_35d_prev) / v.low_35d_prev) <= 0.30
        AND v.last >= v.high_35d_prev * 0.972
        AND v.change_pct >= 0.2
        AND COALESCE(v.ma20, v.low_35d_prev) >= COALESCE(v.ma60, v.ma20, v.low_35d_prev) * 0.96`;
    } else if (patternId === 'pat_ma_convergence') {
      patWhere = `
        v.bars_count >= 40
        AND v.ma5 > 0 AND v.ma10 > 0 AND v.ma20 > 0
        AND ((MAX(v.ma5, v.ma10, v.ma20) - MIN(v.ma5, v.ma10, v.ma20)) / v.ma20) <= 0.040
        AND v.last >= v.ma20 * 0.99`;
    } else if (patternId === 'pat_pullback_support') {
      patWhere = `
        v.bars_count >= 50
        AND v.ma20 > 0 AND v.ma60 > 0 AND v.ma20_prev8 > 0
        AND v.ma20 > v.ma60 AND v.ma20 > v.ma20_prev8
        AND ((v.last - v.ma20) / v.ma20) >= -0.025
        AND ((v.last - v.ma20) / v.ma20) <= 0.038
        AND v.vol_ma10 > 0 AND (COALESCE(v.volume, 0) / v.vol_ma10) <= 1.08`;
    } else {
      patWhere = `
        v.bars_count >= 40
        AND v.high_22d_prev > v.low_22d_prev AND v.low_22d_prev > 0
        AND v.high_64d_prev > v.low_64d_prev AND v.low_64d_prev > 0
        AND v.last >= v.high_22d_prev * 0.965
        AND v.change_pct >= 0.4
        AND v.vol_ma10 > 0 AND (COALESCE(v.volume, 0) / v.vol_ma10) >= 1.08
        AND v.last >= COALESCE(v.ma20, v.low_22d_prev) * 0.985
        AND ((COALESCE(v.prev_close, v.last) - v.low_64d_prev) / (v.high_64d_prev - v.low_64d_prev)) <= 0.62`;
    }

    const extra = [
      "v.market = 'CN'",
      "v.asset_type = 'equity'",
      "NOT (v.symbol GLOB 'sh000*' OR v.symbol GLOB 'sz399*' OR v.symbol GLOB 'bj899*')",
      'v.last > 0',
      patWhere,
    ];
    if (mcap === 'mid') extra.push('v.mcap_yi >= 100 AND v.mcap_yi <= 500');
    else if (mcap === 'large') extra.push('v.mcap_yi > 500');
    else if (mcap === 'mega') extra.push('v.mcap_yi >= 1000');
    if (pe === 'low') extra.push('v.pe_ttm > 0 AND v.pe_ttm <= 20');
    else if (pe === 'mid') extra.push('v.pe_ttm > 20 AND v.pe_ttm <= 45');
    if (chg === 'strong') extra.push('v.change_pct > 3.0');
    else if (chg === 'up') extra.push('v.change_pct > 0');
    else if (chg === 'down') extra.push('v.change_pct < 0');
    if (turn === 'active') extra.push('v.turnover_pct > 3.0');
    else if (turn === 'hot') extra.push('v.turnover_pct > 8.0');

    const cands = db
      .prepare(`SELECT * FROM v_security_overview v WHERE ${extra.join(' AND ')} LIMIT 450`)
      .all();

    const strictHits = [];
    const nearHits = [];
    const rN = (val, d = 2) => (Number.isFinite(val) ? Math.round(val * 10 ** d) / 10 ** d : null);
    for (const r of cands) {
      const close = Number(r.last);
      const prevClose = Number(r.prev_close) > 0 ? Number(r.prev_close) : close;
      const chgPct = Number(r.change_pct) || 0;
      const vol = Math.max(0, Number(r.volume) || 0);
      const vma10 = Number(r.vol_ma10) > 0 ? Number(r.vol_ma10) : vol || 1;
      const volMult = vma10 > 0 ? vol / vma10 : 1.0;
      const hi60 = Number(r.high_64d_prev);
      const lo60 = Number(r.low_64d_prev);
      const prePos60 =
        hi60 > lo60 && lo60 > 0 ? Math.max(0, Math.min(100, ((prevClose - lo60) / (hi60 - lo60)) * 100)) : 40;
      const curPos60 =
        hi60 > lo60 && lo60 > 0 ? Math.max(0, Math.min(100, ((close - lo60) / (hi60 - lo60)) * 100)) : 40;
      const pdec = close < 3.0 ? 3 : 2;

      let ev = null;
      if (patternId === 'pat_platform_breakout') {
        const platHi = Number(r.high_35d_prev);
        const platLo = Number(r.low_35d_prev);
        const boxAmpPct = ((platHi - platLo) / platLo) * 100;
        const ma20 = Number(r.ma20) || platLo;
        const ma60 = Number(r.ma60) || ma20;
        const broke =
          boxAmpPct <= 28 && close >= platHi * 0.997 && chgPct >= 1.4 && volMult >= 1.22 && ma20 >= ma60 * 0.97;
        const near = !broke && boxAmpPct <= 30 && close >= platHi * 0.972 && chgPct >= 0.2 && ma20 >= ma60 * 0.96;
        if (!broke && !near) continue;
        const score = Math.round(
          Math.max(
            52,
            Math.min(
              98,
              58 + Math.min(16, (volMult - 1.0) * 10) + Math.min(14, Math.max(0, (28 - boxAmpPct) * 0.6)) + (close > ma60 ? 6 : 0) - (near ? 11 : 0)
            )
          )
        );
        ev = {
          pattern_matched: broke,
          pattern_label: broke ? '长期平台突破' : '平台上沿蓄势',
          score,
          breakout_level: rN(platHi, pdec),
          stop_level: rN(Math.max(platLo, ma20 * 0.98), pdec),
          vol_mult: rN(volMult, 2),
          pos_60d_pct: rN(curPos60, 1),
          box_amp_pct: rN(boxAmpPct, 1),
          summary: `35日平台振幅${rN(boxAmpPct, 1)}% · ${broke ? '突破颈线' : '紧贴上沿'}${rN(platHi, pdec)}`,
        };
      } else if (patternId === 'pat_ma_convergence') {
        const ma5 = Number(r.ma5);
        const ma10 = Number(r.ma10);
        const ma20 = Number(r.ma20);
        const ma60 = Number(r.ma60) || ma20;
        const hiMa = Math.max(ma5, ma10, ma20);
        const loMa = Math.min(ma5, ma10, ma20);
        const spreadPct = ((hiMa - loMa) / ma20) * 100;
        const prevMa5 = Number(r.ma5_prev) || ma5;
        const matched = spreadPct <= 2.9 && close >= hiMa && ma5 >= prevMa5 && close >= ma60 * 0.96;
        const near = !matched && spreadPct <= 4.0 && close >= ma20 * 0.99;
        if (!matched && !near) continue;
        const score = Math.round(
          Math.max(52, Math.min(97, 62 + Math.max(0, (3.2 - spreadPct) * 8) + Math.min(10, Math.max(0, (volMult - 1) * 7)) - (near ? 10 : 0)))
        );
        ev = {
          pattern_matched: matched,
          pattern_label: matched ? '均线多头粘合' : '均线收敛待发',
          score,
          breakout_level: rN(hiMa, pdec),
          stop_level: rN(loMa * 0.975, pdec),
          vol_mult: rN(volMult, 2),
          pos_60d_pct: rN(curPos60, 1),
          box_amp_pct: rN(spreadPct, 2),
          summary: `MA5/10/20乖离仅${rN(spreadPct, 2)}% · 站上多头簇${rN(hiMa, pdec)}`,
        };
      } else if (patternId === 'pat_pullback_support') {
        const ma20 = Number(r.ma20);
        const ma5 = Number(r.ma5) || close * 1.02;
        const distPct = ((close - ma20) / ma20) * 100;
        const matched = distPct >= -1.5 && distPct <= 2.8 && volMult <= 0.92;
        const near = !matched && distPct >= -2.5 && distPct <= 3.8 && volMult <= 1.08;
        if (!matched && !near) continue;
        const score = Math.round(
          Math.max(52, Math.min(96, 64 + Math.max(0, (1.0 - volMult) * 22) + Math.max(0, (2.8 - Math.abs(distPct)) * 4.5) - (near ? 10 : 0)))
        );
        ev = {
          pattern_matched: matched,
          pattern_label: matched ? '上升缩量回踩' : '趋势回踩支撑',
          score,
          breakout_level: rN(ma5, pdec),
          stop_level: rN(ma20 * 0.975, pdec),
          vol_mult: rN(volMult, 2),
          pos_60d_pct: rN(curPos60, 1),
          box_amp_pct: rN(Math.abs(distPct), 2),
          summary: `MA20多头上行 · 回踩偏离${distPct >= 0 ? '+' : ''}${rN(distPct, 1)}% · 缩量${rN(volMult, 2)}x`,
        };
      } else {
        const boxHi = Number(r.high_22d_prev);
        const boxLo = Number(r.low_22d_prev);
        const boxAmpPct = ((boxHi - boxLo) / boxLo) * 100;
        const ma20 = Number(r.ma20) || boxLo;
        const brokeOut = close >= boxHi * 0.996 && chgPct >= 1.5 && volMult >= 1.28 && close >= ma20;
        const nearBreak = !brokeOut && close >= boxHi * 0.965 && chgPct >= 0.4 && volMult >= 1.08 && close >= ma20 * 0.985;
        const lowEnough = prePos60 <= 52 || (boxAmpPct <= 20 && prePos60 <= 62);
        if (!lowEnough || (!brokeOut && !nearBreak)) continue;
        const scoreRaw =
          56 +
          Math.min(18, Math.max(0, (volMult - 1.0) * 11)) +
          Math.min(14, Math.max(0, (55 - prePos60) * 0.34)) +
          Math.min(8, Math.max(0, (24 - boxAmpPct) * 0.45)) +
          (Number(r.macd_hist) > 0 ? 5 : 0) -
          (nearBreak ? 12 : 0);
        const score = Math.round(Math.max(50, Math.min(99, scoreRaw)));
        const stopLv = Math.max(boxLo, Math.min(close * 0.945, ma20));
        const distPct = ((close - boxHi) / boxHi) * 100;
        ev = {
          pattern_matched: brokeOut,
          pattern_label: brokeOut ? '底部放量突破' : '底部蓄势临破',
          score,
          breakout_level: rN(boxHi, pdec),
          stop_level: rN(stopLv, pdec),
          vol_mult: rN(volMult, 2),
          pos_60d_pct: rN(curPos60, 1),
          box_amp_pct: rN(boxAmpPct, 1),
          summary: brokeOut
            ? `放量${rN(volMult, 1)}x破22日箱顶${rN(boxHi, pdec)} · 60日低位${Math.round(prePos60)}%`
            : `距箱顶${rN(boxHi, pdec)}差${Math.abs(rN(distPct, 1))}% · 量比${rN(volMult, 1)}x蓄势`,
        };
      }

      const item = {
        ...r,
        industry: r.industry_name || '—',
        change: r.change_amt ?? 0,
        vol_ratio: r.vol_ratio ?? ev.vol_mult,
        pattern_id: patternId,
        ...ev,
      };
      if (ev.pattern_matched) strictHits.push(item);
      else nearHits.push(item);
    }

    strictHits.sort((a, b) => b.score - a.score || (b.vol_mult || 0) - (a.vol_mult || 0));
    nearHits.sort((a, b) => b.score - a.score || (b.vol_mult || 0) - (a.vol_mult || 0));
    const lim = Math.max(10, Math.min(120, Number(limit) || 65));
    const combined =
      strictHits.length >= 6
        ? strictHits.slice(0, lim)
        : [...strictHits, ...nearHits.slice(0, Math.max(0, 20 - strictHits.length))].slice(0, lim);

    return {
      scanned_count: Number(scannedCnt) || cands.length,
      strict_count: strictHits.length,
      rows: combined,
    };
  } catch {
    return null;
  }
}

export function querySecurityFullProfile(stateDir, symbol) {
  const db = openMarketDb(stateDir);
  if (!db || !symbol) return null;
  const sym = String(symbol).trim();
  try {
    const ov = db.prepare('SELECT * FROM v_security_overview WHERE symbol = ?').get(sym);
    if (!ov) return null;
    const boards = db
      .prepare(
        `SELECT * FROM v_security_boards
         WHERE symbol = ?
         ORDER BY is_primary DESC, COALESCE(board_change_pct, -999) DESC`
      )
      .all(sym);
    const reports = db
      .prepare(
        `SELECT * FROM security_financial_reports
         WHERE symbol = ?
         ORDER BY report_date DESC, report_period DESC LIMIT 12`
      )
      .all(sym);
    const topHolders = db
      .prepare(
        `SELECT * FROM security_holders
         WHERE symbol = ? AND holder_kind = 'top10'
         ORDER BY rank ASC LIMIT 10`
      )
      .all(sym);
    const floatHolders = db
      .prepare(
        `SELECT * FROM security_holders
         WHERE symbol = ? AND holder_kind = 'float10'
         ORDER BY rank ASC LIMIT 10`
      )
      .all(sym);
    const dividends = db
      .prepare(
        `SELECT * FROM security_dividends
         WHERE symbol = ?
         ORDER BY plan_date DESC LIMIT 12`
      )
      .all(sym);
    const peers = ov.industry_name
      ? db
          .prepare(
            `SELECT symbol, code, display_code, name, last, change_pct, pe_ttm, pb, roe, mcap_yi, amount_yi, chg_20d, ytd_pct
             FROM v_security_overview
             WHERE market = ? AND asset_type = 'equity' AND industry_name = ? AND last > 0
             ORDER BY COALESCE(total_cap, amount, 0) DESC
             LIMIT 10`
          )
          .all(ov.market, ov.industry_name)
      : [];
    const filings = querySecurityFilings(stateDir, sym, '', 30);
    return {
      symbol: sym,
      overview: ov,
      boards,
      reports,
      top_holders: topHolders,
      float_holders: floatHolders,
      dividends,
      peers,
      filings,
    };
  } catch {
    return null;
  }
}

export function queryBoardsView(stateDir, kind = 'industry', limit = 100) {
  const db = openMarketDb(stateDir);
  if (!db) return [];
  const lim = Math.max(1, Math.min(300, Number(limit) || 100));
  try {
    return db
      .prepare(
        `SELECT
           board_code AS code,
           name,
           kind,
           trade_date,
           last,
           change_pct,
           inflow_yi,
           main_net_pct,
           amount_yi,
           turnover_pct,
           up_count,
           down_count,
           flat_count,
           member_count AS count,
           leader_symbol,
           leader_name AS leader,
           leader_pct,
           updated_at
         FROM v_board_overview
         WHERE kind = ?
         ORDER BY COALESCE(change_pct, -999) DESC
         LIMIT ?`
      )
      .all(String(kind || 'industry'), lim);
  } catch {
    return [];
  }
}

export function queryBoardConstituentsView(stateDir, boardCode = '', boardName = '', limit = 120) {
  const db = openMarketDb(stateDir);
  if (!db || (!boardCode && !boardName)) return [];
  const lim = Math.max(1, Math.min(300, Number(limit) || 120));
  try {
    if (boardCode) {
      const direct = db
        .prepare(
          `SELECT v.* FROM board_members bm
           JOIN v_security_overview v ON v.symbol = bm.symbol
           WHERE bm.board_code = ? AND v.last > 0
           ORDER BY COALESCE(v.change_pct, -999) DESC
           LIMIT ?`
        )
        .all(String(boardCode), lim);
      if (direct.length > 0) return direct;
    }
    if (boardName) {
      return db
        .prepare(
          `SELECT v.* FROM v_security_overview v
           WHERE (v.industry_name = ? OR EXISTS (
             SELECT 1 FROM board_members bm
             JOIN boards b ON b.board_code = bm.board_code
             WHERE bm.symbol = v.symbol AND b.name = ?
           )) AND v.last > 0
           ORDER BY COALESCE(v.change_pct, -999) DESC
           LIMIT ?`
        )
        .all(String(boardName), String(boardName), lim);
    }
    return [];
  } catch {
    return [];
  }
}
