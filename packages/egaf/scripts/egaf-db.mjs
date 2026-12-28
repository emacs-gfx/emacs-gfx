// EGAF Universal Local Database Engine (`node:sqlite` WAL counterpart to `egaf-db.el`).
// Shares identical WAL pragmas, `_egaf_meta` schema-version/KV table, and `_egaf_watermarks`
// incremental sync cursor protocol so Node workers and Emacs built-in C `sqlite-*` can
// concurrently access the same `.sqlite` database with sub-millisecond reads and zero npm deps.

import fs from 'node:fs';
import path from 'node:path';

let DatabaseSyncCtor = null;
try {
  const mod = await import('node:sqlite');
  DatabaseSyncCtor = mod.DatabaseSync;
} catch {
  DatabaseSyncCtor = null;
}

const dbPool = new Map();

function ensureParentDir(filePath) {
  const dir = path.dirname(path.resolve(filePath));
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
}

export function isSqliteAvailable() {
  return Boolean(DatabaseSyncCtor);
}

export function withTransaction(db, fn) {
  if (!db) return null;
  db.exec('BEGIN IMMEDIATE');
  try {
    const res = fn(db);
    db.exec('COMMIT');
    return res;
  } catch (err) {
    try { db.exec('ROLLBACK'); } catch { /* ignore */ }
    throw err;
  }
}

function initCoreSchema(db, busyTimeout = 3000, readonly = false) {
  if (readonly) {
    db.exec(`PRAGMA busy_timeout = ${Math.max(100, Number(busyTimeout) || 3000)};`);
    return;
  }
  db.exec(`
    PRAGMA journal_mode = WAL;
    PRAGMA synchronous = NORMAL;
    PRAGMA temp_store = MEMORY;
    PRAGMA foreign_keys = ON;
    PRAGMA busy_timeout = ${Math.max(100, Number(busyTimeout) || 3000)};

    CREATE TABLE IF NOT EXISTS _egaf_meta (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL,
      updated_at INTEGER NOT NULL
    );

    CREATE TABLE IF NOT EXISTS _egaf_watermarks (
      scope TEXT NOT NULL,
      series_key TEXT NOT NULL,
      min_cursor TEXT DEFAULT '',
      max_cursor TEXT DEFAULT '',
      item_count INTEGER DEFAULT 0,
      exhausted_head INTEGER DEFAULT 0,
      meta_json TEXT DEFAULT '{}',
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (scope, series_key)
    ) WITHOUT ROWID;
  `);
}

function applyMigrations(db, migrations = []) {
  if (!Array.isArray(migrations) || !migrations.length) return;
  const sorted = [...migrations]
    .filter((m) => m && Number.isInteger(Number(m.version ?? m[0])))
    .map((m) =>
      Array.isArray(m)
        ? { version: Number(m[0]), up: m[1] }
        : { version: Number(m.version), up: m.sql ?? m.up }
    )
    .sort((a, b) => a.version - b.version);

  const curRow = db.prepare("SELECT value FROM _egaf_meta WHERE key = 'schema_version'").get();
  let curVer = curRow ? Number(curRow.value) || 0 : 0;

  for (const mig of sorted) {
    if (mig.version <= curVer) continue;
    withTransaction(db, () => {
      if (typeof mig.up === 'function') {
        mig.up(db);
      } else if (Array.isArray(mig.up)) {
        for (const sql of mig.up) db.exec(String(sql));
      } else if (typeof mig.up === 'string' && mig.up.trim()) {
        db.exec(mig.up);
      }
      db.prepare(
        'INSERT OR REPLACE INTO _egaf_meta (key, value, updated_at) VALUES (?, ?, ?)'
      ).run('schema_version', String(mig.version), Date.now());
    });
    curVer = mig.version;
  }
}

export function openEgafDb(
  dbPath,
  { migrations = [], readonly = false, busyTimeout = 3000 } = {}
) {
  if (!DatabaseSyncCtor || !dbPath) return null;
  const resolved = path.resolve(dbPath);
  const poolKey = `${resolved}::${readonly ? 'ro' : 'rw'}`;
  let entry = dbPool.get(poolKey);
  if (!entry) {
    if (!readonly) ensureParentDir(resolved);
    const db = new DatabaseSyncCtor(resolved, readonly ? { open: true, readOnly: true } : { open: true });
    if (!readonly && process.platform !== 'win32') {
      try { fs.chmodSync(resolved, 0o600); } catch { /* ignore */ }
    }
    initCoreSchema(db, busyTimeout, readonly);
    entry = { db, path: resolved, readonly, appliedMaxVer: 0 };
    dbPool.set(poolKey, entry);
  }
  if (!readonly && migrations.length) {
    const maxVer = Math.max(
      0,
      ...migrations.map((m) => Number(Array.isArray(m) ? m[0] : m.version) || 0)
    );
    if (maxVer > entry.appliedMaxVer) {
      applyMigrations(entry.db, migrations);
      entry.appliedMaxVer = maxVer;
    }
  }
  return entry.db;
}

export function closeEgafDb(dbOrPath) {
  if (!dbOrPath) return;
  for (const [k, entry] of dbPool.entries()) {
    if (entry.db === dbOrPath || entry.path === path.resolve(String(dbOrPath))) {
      try { entry.db.close(); } catch { /* ignore */ }
      dbPool.delete(k);
    }
  }
}

export function closeAllEgafDbs() {
  for (const entry of dbPool.values()) {
    try { entry.db.close(); } catch { /* ignore */ }
  }
  dbPool.clear();
}

export function getMeta(db, key, fallback = null) {
  if (!db || !key) return fallback;
  try {
    const row = db.prepare('SELECT value FROM _egaf_meta WHERE key = ?').get(String(key));
    if (!row) return fallback;
    try { return JSON.parse(row.value); } catch { return row.value; }
  } catch {
    return fallback;
  }
}

export function putMeta(db, key, value) {
  if (!db || !key) return;
  const serialized = typeof value === 'string' ? value : JSON.stringify(value);
  db.prepare(
    'INSERT OR REPLACE INTO _egaf_meta (key, value, updated_at) VALUES (?, ?, ?)'
  ).run(String(key), serialized, Date.now());
}

export function getWatermark(db, scope, seriesKey) {
  if (!db || !scope || !seriesKey) return null;
  try {
    const row = db
      .prepare(
        `SELECT scope, series_key, min_cursor, max_cursor, item_count, exhausted_head, meta_json, updated_at
         FROM _egaf_watermarks WHERE scope = ? AND series_key = ?`
      )
      .get(String(scope), String(seriesKey));
    if (!row) return null;
    let meta = {};
    try { meta = row.meta_json ? JSON.parse(row.meta_json) : {}; } catch { meta = {}; }
    return {
      scope: row.scope,
      series_key: row.series_key,
      min_cursor: row.min_cursor || '',
      max_cursor: row.max_cursor || '',
      item_count: Number(row.item_count) || 0,
      exhausted_head: Boolean(row.exhausted_head),
      meta,
      updated_at: Number(row.updated_at) || 0,
    };
  } catch {
    return null;
  }
}

export function putWatermark(
  db,
  scope,
  seriesKey,
  { min_cursor, max_cursor, item_count, exhausted_head, meta } = {}
) {
  if (!db || !scope || !seriesKey) return null;
  const prev = getWatermark(db, scope, seriesKey);
  const nextMin =
    min_cursor !== undefined
      ? String(min_cursor || '')
      : prev?.min_cursor || '';
  const nextMax =
    max_cursor !== undefined
      ? String(max_cursor || '')
      : prev?.max_cursor || '';
  const nextCount =
    item_count !== undefined
      ? Math.max(0, Number(item_count) || 0)
      : prev?.item_count || 0;
  const nextExh =
    exhausted_head !== undefined
      ? (exhausted_head ? 1 : 0)
      : (prev?.exhausted_head ? 1 : 0);
  const nextMeta =
    meta !== undefined
      ? { ...(prev?.meta || {}), ...(meta && typeof meta === 'object' ? meta : {}) }
      : (prev?.meta || {});
  const now = Date.now();
  db.prepare(
    `INSERT OR REPLACE INTO _egaf_watermarks
     (scope, series_key, min_cursor, max_cursor, item_count, exhausted_head, meta_json, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?)`
  ).run(
    String(scope),
    String(seriesKey),
    nextMin,
    nextMax,
    nextCount,
    nextExh,
    JSON.stringify(nextMeta),
    now
  );
  return {
    scope: String(scope),
    series_key: String(seriesKey),
    min_cursor: nextMin,
    max_cursor: nextMax,
    item_count: nextCount,
    exhausted_head: Boolean(nextExh),
    meta: nextMeta,
    updated_at: now,
  };
}

export function deleteWatermark(db, scope, seriesKey) {
  if (!db || !scope || !seriesKey) return false;
  const res = db
    .prepare('DELETE FROM _egaf_watermarks WHERE scope = ? AND series_key = ?')
    .run(String(scope), String(seriesKey));
  return (res?.changes ?? 0) > 0;
}

export function listWatermarks(db, scope, keys = null) {
  if (!db || !scope) return new Map();
  const out = new Map();
  try {
    const rows =
      Array.isArray(keys) && keys.length
        ? db
            .prepare(
              `SELECT scope, series_key, min_cursor, max_cursor, item_count, exhausted_head, meta_json, updated_at
               FROM _egaf_watermarks WHERE scope = ? AND series_key IN (${keys.map(() => '?').join(',')})`
            )
            .all(String(scope), ...keys.map(String))
        : db
            .prepare(
              `SELECT scope, series_key, min_cursor, max_cursor, item_count, exhausted_head, meta_json, updated_at
               FROM _egaf_watermarks WHERE scope = ?`
            )
            .all(String(scope));
    for (const row of rows) {
      let meta = {};
      try { meta = row.meta_json ? JSON.parse(row.meta_json) : {}; } catch { meta = {}; }
      out.set(row.series_key, {
        scope: row.scope,
        series_key: row.series_key,
        min_cursor: row.min_cursor || '',
        max_cursor: row.max_cursor || '',
        item_count: Number(row.item_count) || 0,
        exhausted_head: Boolean(row.exhausted_head),
        meta,
        updated_at: Number(row.updated_at) || 0,
      });
    }
  } catch { /* ignore */ }
  return out;
}

export function getEgafDbStats(db, dbPath = '', tableNames = []) {
  if (!db) {
    return { available: false, path: dbPath, size_kb: 0, schema_version: 0, watermarks: 0, tables: {} };
  }
  let sizeBytes = 0;
  if (dbPath) {
    try { sizeBytes = fs.statSync(dbPath).size; } catch { /* ignore */ }
    try { sizeBytes += fs.statSync(`${dbPath}-wal`).size; } catch { /* ignore */ }
  }
  const tables = {};
  for (const tbl of tableNames) {
    if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(tbl)) continue;
    try {
      tables[tbl] = db.prepare(`SELECT COUNT(*) AS c FROM ${tbl}`).get()?.c ?? 0;
    } catch {
      tables[tbl] = 0;
    }
  }
  return {
    available: true,
    path: dbPath,
    size_kb: Math.round((sizeBytes / 1024) * 10) / 10,
    schema_version: Number(getMeta(db, 'schema_version', 0)) || 0,
    watermarks: db.prepare('SELECT COUNT(*) AS c FROM _egaf_watermarks').get()?.c ?? 0,
    tables,
  };
}
