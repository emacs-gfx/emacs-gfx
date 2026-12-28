#!/usr/bin/env node
// Self-contained Keep-Alive NDJSON worker for `egaf-podcast' (zero npm dependencies).
// Dual-runtime SQLite WAL (`node:sqlite` + Emacs C `sqlite-*` via `egaf-db`) + Open RSS:
//   1. Shared `<stateDir>/podcast.sqlite` WAL database (`podcasts`, `episodes`,
//      `transcripts`, `bookmarks`, `listening_daily`, `directory_cache`) with
//      automatic zero-loss migration from legacy JSON files.
//   2. Standard Podcast RSS 2.0 / Atom / iTunes / Podcasting 2.0 XML feeds
//      (ETag/Last-Modified delta sync, Podlove `<psc:chapters>`, `<podcast:chapters>`,
//       and native `<podcast:transcript>` SRT / WebVTT / JSON auto-resolution).
//   3. Apple Podcasts / iTunes public directory Search, Suggest, Lookup & Genre
//      Top Charts across `CN' and `US' regions, cached in `directory_cache`.
//   4. Public web episode/podcast URL direct resolver (including public xiaoyuzhoufm.com links).
//   5. Background `mpv' IPC audio engine (speed, mute, Trim Silence, Voice Boost) & resumable downloads.

import crypto from 'node:crypto';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { fileURLToPath, pathToFileURL } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const ITUNES_BASE = process.env.PODCAST_ITUNES_BASE_URL || 'https://itunes.apple.com';
const XYZ_WEB_BASE = process.env.PODCAST_XYZ_WEB_BASE_URL || 'https://www.xiaoyuzhoufm.com';
const FEED_UA =
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) egaf-podcast/0.3 Safari/537.36';
const CN_OFFSET_MS = 8 * 3600 * 1000;
const FEED_TTL_MS = 15 * 60 * 1000;
const DIR_TTL_MS = 2 * 60 * 60 * 1000;

// CLI args: node podcast-worker.mjs [--quit-mpv] [--state-dir DIR] [--mpv-sock PATH] [--mpv-bin BIN]
let defaultStateDir = path.join(os.homedir(), '.emacs.d', 'egaf-podcast');
let defaultMpvSock = '';
let mpvBinary = 'mpv';
let cliQuitMpv = false;
for (let i = 2; i < process.argv.length; i++) {
  const a = process.argv[i];
  if (a === '--quit-mpv') cliQuitMpv = true;
  else if (a === '--state-dir' && process.argv[i + 1]) defaultStateDir = process.argv[++i];
  else if (a === '--mpv-sock' && process.argv[i + 1]) defaultMpvSock = process.argv[++i];
  else if (a === '--mpv-bin' && process.argv[i + 1]) mpvBinary = process.argv[++i];
}

// ---------------------------------------------------------------------------
// Load Shared EGAF Dual-Runtime SQLite WAL Engine (`egaf-db.mjs` / `node:sqlite`)
// ---------------------------------------------------------------------------

async function loadEgafDbEngine() {
  const candidates = [];
  if (process.env.EGAF_DB_MODULE) candidates.push(process.env.EGAF_DB_MODULE);
  candidates.push(path.resolve(__dirname, '../../../packages/egaf/scripts/egaf-db.mjs'));
  try {
    const parentElpa = path.resolve(__dirname, '../..');
    for (const ent of fs.readdirSync(parentElpa)) {
      if (ent === 'egaf' || ent.startsWith('egaf-')) {
        candidates.push(path.join(parentElpa, ent, 'scripts', 'egaf-db.mjs'));
      }
    }
  } catch { /* optional */ }

  for (const cand of candidates) {
    try {
      if (cand && fs.existsSync(cand)) {
        return await import(pathToFileURL(path.resolve(cand)).href);
      }
    } catch { /* try next */ }
  }

  // Self-contained fallback directly on `node:sqlite` if `egaf-db.mjs` is not adjacent
  try {
    const { DatabaseSync } = await import('node:sqlite');
    const pool = new Map();
    const withTransaction = (db, fn) => {
      db.exec('BEGIN IMMEDIATE');
      try {
        const r = fn(db);
        db.exec('COMMIT');
        return r;
      } catch (e) {
        try { db.exec('ROLLBACK'); } catch { /* ignore */ }
        throw e;
      }
    };
    const getMeta = (db, key, fallback = null) => {
      const row = db.prepare('SELECT value FROM _egaf_meta WHERE key = ?').get(String(key));
      if (!row) return fallback;
      try { return JSON.parse(row.value); } catch { return row.value; }
    };
    const putMeta = (db, key, val) => {
      const s = typeof val === 'string' ? val : JSON.stringify(val);
      db.prepare('INSERT OR REPLACE INTO _egaf_meta (key, value, updated_at) VALUES (?, ?, ?)').run(
        String(key), s, Date.now()
      );
    };
    const openEgafDb = (dbPath, { migrations = [], busyTimeout = 3000 } = {}) => {
      const resolved = path.resolve(dbPath);
      if (pool.has(resolved)) return pool.get(resolved);
      fs.mkdirSync(path.dirname(resolved), { recursive: true, mode: 0o700 });
      const db = new DatabaseSync(resolved, { open: true });
      db.exec(`
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA temp_store = MEMORY;
        PRAGMA foreign_keys = ON;
        PRAGMA busy_timeout = ${busyTimeout};
        CREATE TABLE IF NOT EXISTS _egaf_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS _egaf_watermarks (
          scope TEXT NOT NULL, series_key TEXT NOT NULL, min_cursor TEXT DEFAULT '', max_cursor TEXT DEFAULT '',
          item_count INTEGER DEFAULT 0, exhausted_head INTEGER DEFAULT 0, meta_json TEXT DEFAULT '{}',
          updated_at INTEGER NOT NULL, PRIMARY KEY (scope, series_key)
        ) WITHOUT ROWID;
      `);
      let curVer = Number(getMeta(db, 'schema_version', 0)) || 0;
      for (const m of migrations) {
        const ver = Number(Array.isArray(m) ? m[0] : m.version);
        const up = Array.isArray(m) ? m[1] : m.up;
        if (ver > curVer) {
          withTransaction(db, () => {
            if (Array.isArray(up)) { for (const sql of up) db.exec(sql); }
            else if (typeof up === 'string') db.exec(up);
            putMeta(db, 'schema_version', String(ver));
          });
          curVer = ver;
        }
      }
      pool.set(resolved, db);
      return db;
    };
    return {
      isSqliteAvailable: () => true,
      openEgafDb,
      closeAllEgafDbs: () => { for (const d of pool.values()) { try { d.close(); } catch {} } pool.clear(); },
      withTransaction,
      getMeta,
      putMeta,
    };
  } catch {
    return {
      isSqliteAvailable: () => false,
      openEgafDb: () => null,
      closeAllEgafDbs: () => {},
      withTransaction: (_db, fn) => fn(null),
      getMeta: (_db, _k, fb) => fb,
      putMeta: () => {},
    };
  }
}

const egafDb = await loadEgafDbEngine();
process.on('exit', () => {
  try { egafDb.closeAllEgafDbs?.(); } catch { /* ignore */ }
});

const CATEGORIES_CN = [
  { id: '1318', name: '科技' },
  { id: '1321', name: '商业' },
  { id: '1324', name: '社会与文化' },
  { id: '1489', name: '新闻' },
  { id: '1304', name: '教育' },
  { id: '1487', name: '历史' },
  { id: '1301', name: '艺术' },
  { id: '1512', name: '健康与生活' },
  { id: '1303', name: '喜剧与闲聊' },
  { id: '1488', name: '故事与纪实' },
  { id: '1309', name: '影视' },
  { id: '1310', name: '音乐' },
];

const CATEGORIES_US = [
  { id: '1318', name: 'Technology' },
  { id: '1321', name: 'Business' },
  { id: '1489', name: 'News' },
  { id: '1324', name: 'Society & Culture' },
  { id: '1533', name: 'Science' },
  { id: '1304', name: 'Education' },
  { id: '1487', name: 'History' },
  { id: '1301', name: 'Arts' },
  { id: '1512', name: 'Health & Fitness' },
  { id: '1303', name: 'Comedy' },
];

const SEARCH_PRESETS_CN = [
  { text: 'AI 与大模型', keyword: 'AI 大模型' },
  { text: '内核恐慌', keyword: '内核恐慌' },
  { text: '硅谷 101', keyword: '硅谷 101' },
  { text: '声动早咖啡', keyword: '声动早咖啡' },
  { text: '软件工程与开源', keyword: '开源 程序员' },
  { text: '商业与投资', keyword: '商业 投资' },
  { text: '历史人文', keyword: '历史 文化' },
];

const SEARCH_PRESETS_US = [
  { text: 'Lex Fridman', keyword: 'Lex Fridman' },
  { text: 'Hard Fork', keyword: 'Hard Fork' },
  { text: 'Acquired', keyword: 'Acquired' },
  { text: 'Changelog', keyword: 'The Changelog' },
  { text: 'Dwarkesh Podcast', keyword: 'Dwarkesh Patel' },
  { text: 'The Daily', keyword: 'The Daily' },
  { text: 'Huberman Lab', keyword: 'Huberman Lab' },
];

const SEED_PODCASTS = [
  {
    pid: 'itunes:928916244',
    itunesId: '928916244',
    feedUrl: 'https://pan.icu/feed',
    title: '内核恐慌',
    author: '吴涛、Rio',
    brief: '号称硬核却没什么干货的信息技术主题娱乐节目',
    description: '探讨软件工程、编译器、操作系统与极客日常的经典中文技术播客。',
    cover: 'https://is1-ssl.mzstatic.com/image/thumb/Podcasts115/v4/42/29/85/422985a5-7649-67e9-bb86-16e69db62528/mza_17711615031769451067.png/600x600bb.jpg',
    category: '科技',
    color: '#FC7C04',
    episodeCount: 72,
  },
  {
    pid: 'itunes:1573189055',
    itunesId: '1573189055',
    feedUrl: 'https://feed.xyzfm.space/xxg76492768l',
    title: '声动早咖啡',
    author: '声动活泼',
    brief: '用一杯咖啡的时间同步商业科技新知',
    description: '工作清晨十五分钟高密度商业与技术焦点解读。',
    cover: 'https://image.xyzcdn.net/FmH9eTO0HDhknAT6XajyN4yY0Naw.jpeg@small',
    category: '商业',
    color: '#B8672E',
    episodeCount: 640,
  },
  {
    pid: 'itunes:1498541229',
    itunesId: '1498541229',
    feedUrl: 'https://feeds.fireside.fm/sv101/rss',
    title: '硅谷 101',
    author: '泓君Jane',
    brief: '分享当下最新鲜的技术、知识与思想的科技播客',
    description: '深度访谈一线 AI 研究员、系统架构师与科技创业者。',
    cover: 'https://bts-image.xyzcdn.net/aHR0cHM6Ly9jZG4uZmlyZXNpZGUuZm0vZmlsZS9maXJlc2lkZS1pbWFnZXMtMjAyNC9wb2RjYXN0cy9pbWFnZXMvZi9mMGYyMDM3Ni04ZmFmLTQ5NDAtYjkyMC04NGFmNmM3MzRlMmQvY292ZXIuanBnP3Y9Ng==.jpg@small',
    category: '科技',
    color: '#FB5B05',
    episodeCount: 265,
  },
  {
    pid: 'itunes:1553655972',
    itunesId: '1553655972',
    feedUrl: 'https://feed.xyzfm.space/bb36dq94p33d',
    title: '知行小酒馆',
    author: '有知有行',
    brief: '关注投资理财，更关注怎样更好地生活',
    description: '有知有行出品的一档分享投资与生活洞察的播客节目。',
    cover: 'https://image.xyzcdn.net/Fso6ZPHSi62eZJOLhorcqpx8TEwv.jpg@small',
    category: '商业',
    color: '#BA3B2E',
    episodeCount: 264,
  },
  {
    pid: 'itunes:1580865185',
    itunesId: '1580865185',
    feedUrl: 'https://feed.xyzfm.space/9c8ad6434k9e',
    title: '无人知晓',
    author: '孟岩',
    brief: '聊聊投资、技术、创作与人心',
    description: '聚焦长期主义思考、工程哲学与深度人物对谈。',
    cover: 'https://image.xyzcdn.net/FrJquLUC5yZR0tQrShVB857O8J8g.jpg@small',
    category: '社会与文化',
    color: '#1E2F84',
    episodeCount: 46,
  },
];

const PALETTE_COLORS = ['#2563EB', '#FC7C04', '#0284C7', '#8B5CF6', '#BA3B2E', '#4F46E5'];

function normalizeCountry(raw) {
  return String(raw || 'CN').trim().toUpperCase() === 'US' ? 'US' : 'CN';
}

function colorForString(s) {
  let h = 0;
  const str = String(s || '');
  for (let i = 0; i < str.length; i++) h = (h * 31 + str.charCodeAt(i)) >>> 0;
  return PALETTE_COLORS[h % PALETTE_COLORS.length];
}

function sha1Short(s) {
  return crypto.createHash('sha1').update(String(s || '')).digest('hex').slice(0, 20);
}

function resolveMpvSock(stateDir) {
  if (defaultMpvSock) return defaultMpvSock;
  if (process.platform === 'win32') {
    const user = (os.userInfo().username || 'user').replace(/[^a-zA-Z0-9_-]/g, '_');
    return `\\\\.\\pipe\\egaf-podcast-mpv-${user}`;
  }
  const cand = path.join(stateDir, 'mpv.sock');
  if (Buffer.byteLength(cand, 'utf8') < 96) return cand;
  const uid = typeof process.getuid === 'function' ? process.getuid() : 'u';
  const shortDir = path.join(os.tmpdir(), `egaf-podcast-${uid}`);
  fs.mkdirSync(shortDir, { recursive: true, mode: 0o700 });
  return path.join(shortDir, 'mpv.sock');
}

function ensureStateDir(stateDir) {
  fs.mkdirSync(stateDir, { recursive: true, mode: 0o700 });
}

function readJsonSafe(file, fallback = null) {
  try {
    if (!fs.existsSync(file)) return fallback;
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    return fallback;
  }
}

function ensureHttps(url) {
  if (!url || typeof url !== 'string') return '';
  const u = url.trim();
  return u.startsWith('http://') ? `https://${u.slice(7)}` : u;
}

function toCnDate(rawStr) {
  if (!rawStr || typeof rawStr !== 'string') return '';
  const ts = Date.parse(rawStr);
  if (!Number.isFinite(ts)) return rawStr.slice(0, 10);
  const cn = new Date(ts + CN_OFFSET_MS);
  const pad = (n) => String(n).padStart(2, '0');
  return `${cn.getUTCFullYear()}-${pad(cn.getUTCMonth() + 1)}-${pad(cn.getUTCDate())}`;
}

function todayCnDate() {
  return toCnDate(new Date().toISOString());
}

function dateOffsetCn(daysBack) {
  const cn = new Date(Date.now() + CN_OFFSET_MS - daysBack * 86400 * 1000);
  const pad = (n) => String(n).padStart(2, '0');
  return `${cn.getUTCFullYear()}-${pad(cn.getUTCMonth() + 1)}-${pad(cn.getUTCDate())}`;
}

function decodeXmlEntities(str) {
  if (!str || typeof str !== 'string') return '';
  return str
    .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, '$1')
    .replace(/&nbsp;/gi, ' ')
    .replace(/&quot;/gi, '"')
    .replace(/&apos;/gi, "'")
    .replace(/&#39;/gi, "'")
    .replace(/&lt;/gi, '<')
    .replace(/&gt;/gi, '>')
    .replace(/&#x([0-9a-fA-F]+);/g, (_, hex) => {
      const cp = parseInt(hex, 16);
      return cp > 0 && cp <= 0x10ffff ? String.fromCodePoint(cp) : '';
    })
    .replace(/&#([0-9]+);/g, (_, dec) => {
      const cp = parseInt(dec, 10);
      return cp > 0 && cp <= 0x10ffff ? String.fromCodePoint(cp) : '';
    })
    .replace(/&amp;/gi, '&');
}

function stripHtmlPreview(rawHtml, maxLen = 150) {
  if (!rawHtml || typeof rawHtml !== 'string') return '';
  const text = decodeXmlEntities(rawHtml)
    .replace(/<style[\s\S]*?<\/style>/gi, ' ')
    .replace(/<script[\s\S]*?<\/script>/gi, ' ')
    .replace(/<[^>]+>/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  return text.length > maxLen ? `${text.slice(0, maxLen)}…` : text;
}

function parseDurationSec(raw) {
  if (typeof raw === 'number' && Number.isFinite(raw)) return Math.max(0, Math.round(raw));
  const s = String(raw || '').trim();
  if (!s) return 0;
  if (/^\d+(\.\d+)?$/.test(s)) return Math.max(0, Math.round(Number(s)));
  const clean = s.replace(/,\d+$/, '').replace(/\.\d+$/, '');
  const parts = clean.split(':').map((x) => Number(x.trim()));
  if (parts.some((n) => !Number.isFinite(n) || n < 0)) return 0;
  if (parts.length === 3) return Math.round(parts[0] * 3600 + parts[1] * 60 + parts[2]);
  if (parts.length === 2) return Math.round(parts[0] * 60 + parts[1]);
  return 0;
}

function formatClockSec(sec) {
  const n = Math.max(0, Math.round(Number(sec || 0)));
  const h = Math.floor(n / 3600);
  const m = Math.floor((n % 3600) / 60);
  const s = n % 60;
  const pad = (v) => String(v).padStart(2, '0');
  return h > 0 ? `${h}:${pad(m)}:${pad(s)}` : `${pad(m)}:${pad(s)}`;
}

// ---------------------------------------------------------------------------
// SQLite WAL Schema v1 (`podcast.sqlite`, shared 1:1 with `egaf-podcast-db.el`)
// ---------------------------------------------------------------------------

const PODCAST_SCHEMA_V1 = [
  `CREATE TABLE IF NOT EXISTS podcasts (
     pid TEXT PRIMARY KEY,
     itunes_id TEXT NOT NULL DEFAULT '',
     feed_url TEXT NOT NULL DEFAULT '',
     title TEXT NOT NULL DEFAULT '',
     author TEXT NOT NULL DEFAULT '',
     brief TEXT NOT NULL DEFAULT '',
     description TEXT NOT NULL DEFAULT '',
     cover TEXT NOT NULL DEFAULT '',
     category TEXT NOT NULL DEFAULT '',
     color TEXT NOT NULL DEFAULT '',
     episode_count INTEGER NOT NULL DEFAULT 0,
     latest_pub_date TEXT NOT NULL DEFAULT '',
     subscribed INTEGER NOT NULL DEFAULT 0,
     starred INTEGER NOT NULL DEFAULT 0,
     subscribed_at INTEGER NOT NULL DEFAULT 0,
     seen_pub_date TEXT NOT NULL DEFAULT '',
     pref_speed REAL NOT NULL DEFAULT 0,
     pref_skip_intro INTEGER NOT NULL DEFAULT 0,
     pref_skip_outro INTEGER NOT NULL DEFAULT 0,
     etag TEXT NOT NULL DEFAULT '',
     last_modified TEXT NOT NULL DEFAULT '',
     fetched_at INTEGER NOT NULL DEFAULT 0,
     updated_at INTEGER NOT NULL DEFAULT 0
   )`,
  `CREATE INDEX IF NOT EXISTS idx_podcasts_sub
     ON podcasts (subscribed, starred DESC, latest_pub_date DESC, subscribed_at DESC)`,
  `CREATE INDEX IF NOT EXISTS idx_podcasts_feed
     ON podcasts (feed_url)`,
  `CREATE TABLE IF NOT EXISTS episodes (
     eid TEXT PRIMARY KEY,
     pid TEXT NOT NULL DEFAULT '',
     feed_url TEXT NOT NULL DEFAULT '',
     title TEXT NOT NULL DEFAULT '',
     podcast_title TEXT NOT NULL DEFAULT '',
     podcast_color TEXT NOT NULL DEFAULT '',
     category TEXT NOT NULL DEFAULT '',
     author TEXT NOT NULL DEFAULT '',
     duration INTEGER NOT NULL DEFAULT 0,
     pub_date TEXT NOT NULL DEFAULT '',
     pub_ms INTEGER NOT NULL DEFAULT 0,
     cover TEXT NOT NULL DEFAULT '',
     audio_url TEXT NOT NULL DEFAULT '',
     share_url TEXT NOT NULL DEFAULT '',
     summary TEXT NOT NULL DEFAULT '',
     shownotes TEXT NOT NULL DEFAULT '',
     chapters_json TEXT NOT NULL DEFAULT '[]',
     transcript_url TEXT NOT NULL DEFAULT '',
     transcript_type TEXT NOT NULL DEFAULT '',
     has_transcript INTEGER NOT NULL DEFAULT 0,
     local_file TEXT NOT NULL DEFAULT '',
     bytes INTEGER NOT NULL DEFAULT 0,
     downloaded_at INTEGER NOT NULL DEFAULT 0,
     favorited INTEGER NOT NULL DEFAULT 0,
     favorited_at INTEGER NOT NULL DEFAULT 0,
     progress_sec INTEGER NOT NULL DEFAULT 0,
     is_finished INTEGER NOT NULL DEFAULT 0,
     is_played INTEGER NOT NULL DEFAULT 0,
     last_played_at INTEGER NOT NULL DEFAULT 0,
     pick_comment TEXT NOT NULL DEFAULT '',
     updated_at INTEGER NOT NULL DEFAULT 0
   )`,
  `CREATE INDEX IF NOT EXISTS idx_episodes_pid_pub
     ON episodes (pid, pub_ms DESC, pub_date DESC)`,
  `CREATE INDEX IF NOT EXISTS idx_episodes_pub
     ON episodes (pub_ms DESC, pub_date DESC)`,
  `CREATE INDEX IF NOT EXISTS idx_episodes_fav
     ON episodes (favorited, favorited_at DESC)`,
  `CREATE INDEX IF NOT EXISTS idx_episodes_hist
     ON episodes (last_played_at DESC)`,
  `CREATE INDEX IF NOT EXISTS idx_episodes_dl
     ON episodes (downloaded_at DESC)`,
  `CREATE TABLE IF NOT EXISTS transcripts (
     eid TEXT PRIMARY KEY,
     source TEXT NOT NULL DEFAULT '',
     segments_json TEXT NOT NULL DEFAULT '[]',
     updated_at INTEGER NOT NULL DEFAULT 0
   )`,
  `CREATE TABLE IF NOT EXISTS bookmarks (
     id TEXT PRIMARY KEY,
     eid TEXT NOT NULL,
     pid TEXT NOT NULL DEFAULT '',
     sec INTEGER NOT NULL DEFAULT 0,
     label TEXT NOT NULL DEFAULT '',
     score INTEGER NOT NULL DEFAULT 25,
     created_at INTEGER NOT NULL DEFAULT 0
   )`,
  `CREATE INDEX IF NOT EXISTS idx_bookmarks_eid
     ON bookmarks (eid, sec ASC)`,
  `CREATE INDEX IF NOT EXISTS idx_bookmarks_created
     ON bookmarks (created_at DESC)`,
  `CREATE TABLE IF NOT EXISTS listening_daily (
     day TEXT NOT NULL,
     pid TEXT NOT NULL,
     seconds INTEGER NOT NULL DEFAULT 0,
     PRIMARY KEY (day, pid)
   ) WITHOUT ROWID`,
  `CREATE TABLE IF NOT EXISTS directory_cache (
     cache_key TEXT PRIMARY KEY,
     payload_json TEXT NOT NULL,
     updated_at INTEGER NOT NULL DEFAULT 0
   )`,
];

const UPSERT_PODCAST_META_SQL = `
  INSERT INTO podcasts (
    pid, itunes_id, feed_url, title, author, brief, description, cover, category, color,
    episode_count, latest_pub_date, subscribed, starred, subscribed_at,
    etag, last_modified, fetched_at, updated_at
  ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  ON CONFLICT(pid) DO UPDATE SET
    itunes_id = CASE WHEN excluded.itunes_id != '' THEN excluded.itunes_id ELSE podcasts.itunes_id END,
    feed_url = CASE WHEN excluded.feed_url != '' THEN excluded.feed_url ELSE podcasts.feed_url END,
    title = CASE WHEN excluded.title != '' THEN excluded.title ELSE podcasts.title END,
    author = CASE WHEN excluded.author != '' THEN excluded.author ELSE podcasts.author END,
    brief = CASE WHEN excluded.brief != '' THEN excluded.brief ELSE podcasts.brief END,
    description = CASE WHEN excluded.description != '' THEN excluded.description ELSE podcasts.description END,
    cover = CASE WHEN excluded.cover != '' THEN excluded.cover ELSE podcasts.cover END,
    category = CASE WHEN excluded.category != '' THEN excluded.category ELSE podcasts.category END,
    color = CASE WHEN excluded.color != '' THEN excluded.color ELSE podcasts.color END,
    episode_count = MAX(podcasts.episode_count, excluded.episode_count),
    latest_pub_date = CASE WHEN excluded.latest_pub_date > podcasts.latest_pub_date THEN excluded.latest_pub_date ELSE podcasts.latest_pub_date END,
    etag = CASE WHEN excluded.etag != '' THEN excluded.etag ELSE podcasts.etag END,
    last_modified = CASE WHEN excluded.last_modified != '' THEN excluded.last_modified ELSE podcasts.last_modified END,
    fetched_at = MAX(podcasts.fetched_at, excluded.fetched_at),
    updated_at = excluded.updated_at
`;

const UPSERT_PODCAST_SUB_SQL = `
  INSERT INTO podcasts (
    pid, itunes_id, feed_url, title, author, brief, description, cover, category, color,
    episode_count, latest_pub_date, subscribed, starred, subscribed_at,
    etag, last_modified, fetched_at, updated_at
  ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  ON CONFLICT(pid) DO UPDATE SET
    itunes_id = CASE WHEN excluded.itunes_id != '' THEN excluded.itunes_id ELSE podcasts.itunes_id END,
    feed_url = CASE WHEN excluded.feed_url != '' THEN excluded.feed_url ELSE podcasts.feed_url END,
    title = CASE WHEN excluded.title != '' THEN excluded.title ELSE podcasts.title END,
    author = CASE WHEN excluded.author != '' THEN excluded.author ELSE podcasts.author END,
    brief = CASE WHEN excluded.brief != '' THEN excluded.brief ELSE podcasts.brief END,
    description = CASE WHEN excluded.description != '' THEN excluded.description ELSE podcasts.description END,
    cover = CASE WHEN excluded.cover != '' THEN excluded.cover ELSE podcasts.cover END,
    category = CASE WHEN excluded.category != '' THEN excluded.category ELSE podcasts.category END,
    color = CASE WHEN excluded.color != '' THEN excluded.color ELSE podcasts.color END,
    episode_count = MAX(podcasts.episode_count, excluded.episode_count),
    latest_pub_date = CASE WHEN excluded.latest_pub_date > podcasts.latest_pub_date THEN excluded.latest_pub_date ELSE podcasts.latest_pub_date END,
    subscribed = excluded.subscribed,
    starred = excluded.starred,
    subscribed_at = CASE WHEN excluded.subscribed = 1 AND podcasts.subscribed_at = 0 THEN excluded.subscribed_at WHEN excluded.subscribed = 0 THEN 0 ELSE podcasts.subscribed_at END,
    etag = CASE WHEN excluded.etag != '' THEN excluded.etag ELSE podcasts.etag END,
    last_modified = CASE WHEN excluded.last_modified != '' THEN excluded.last_modified ELSE podcasts.last_modified END,
    fetched_at = MAX(podcasts.fetched_at, excluded.fetched_at),
    updated_at = excluded.updated_at
`;

const UPSERT_EPISODE_SQL = `
  INSERT INTO episodes (
    eid, pid, feed_url, title, podcast_title, podcast_color, category, author,
    duration, pub_date, pub_ms, cover, audio_url, share_url, summary, shownotes,
    chapters_json, transcript_url, transcript_type, has_transcript,
    local_file, bytes, downloaded_at, favorited, favorited_at,
    progress_sec, is_finished, is_played, last_played_at, pick_comment, updated_at
  ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  ON CONFLICT(eid) DO UPDATE SET
    pid = CASE WHEN excluded.pid != '' THEN excluded.pid ELSE episodes.pid END,
    feed_url = CASE WHEN excluded.feed_url != '' THEN excluded.feed_url ELSE episodes.feed_url END,
    title = CASE WHEN excluded.title != '' THEN excluded.title ELSE episodes.title END,
    podcast_title = CASE WHEN excluded.podcast_title != '' THEN excluded.podcast_title ELSE episodes.podcast_title END,
    podcast_color = CASE WHEN excluded.podcast_color != '' THEN excluded.podcast_color ELSE episodes.podcast_color END,
    category = CASE WHEN excluded.category != '' THEN excluded.category ELSE episodes.category END,
    author = CASE WHEN excluded.author != '' THEN excluded.author ELSE episodes.author END,
    duration = CASE WHEN excluded.duration > 0 THEN excluded.duration ELSE episodes.duration END,
    pub_date = CASE WHEN excluded.pub_date != '' THEN excluded.pub_date ELSE episodes.pub_date END,
    pub_ms = CASE WHEN excluded.pub_ms > 0 THEN excluded.pub_ms ELSE episodes.pub_ms END,
    cover = CASE WHEN excluded.cover != '' THEN excluded.cover ELSE episodes.cover END,
    audio_url = CASE WHEN excluded.audio_url != '' THEN excluded.audio_url ELSE episodes.audio_url END,
    share_url = CASE WHEN excluded.share_url != '' THEN excluded.share_url ELSE episodes.share_url END,
    summary = CASE WHEN excluded.summary != '' THEN excluded.summary ELSE episodes.summary END,
    shownotes = CASE WHEN length(excluded.shownotes) >= length(episodes.shownotes) AND excluded.shownotes != '' THEN excluded.shownotes ELSE episodes.shownotes END,
    chapters_json = CASE WHEN excluded.chapters_json != '[]' AND excluded.chapters_json != '' THEN excluded.chapters_json ELSE episodes.chapters_json END,
    transcript_url = CASE WHEN excluded.transcript_url != '' THEN excluded.transcript_url ELSE episodes.transcript_url END,
    transcript_type = CASE WHEN excluded.transcript_type != '' THEN excluded.transcript_type ELSE episodes.transcript_type END,
    has_transcript = MAX(episodes.has_transcript, excluded.has_transcript),
    local_file = CASE WHEN excluded.local_file != '' THEN excluded.local_file ELSE episodes.local_file END,
    bytes = CASE WHEN episodes.local_file != '' AND episodes.bytes > 0 THEN episodes.bytes WHEN excluded.bytes > 0 THEN excluded.bytes ELSE episodes.bytes END,
    downloaded_at = MAX(episodes.downloaded_at, excluded.downloaded_at),
    favorited = MAX(episodes.favorited, excluded.favorited),
    favorited_at = MAX(episodes.favorited_at, excluded.favorited_at),
    progress_sec = MAX(episodes.progress_sec, excluded.progress_sec),
    is_finished = MAX(episodes.is_finished, excluded.is_finished),
    is_played = MAX(episodes.is_played, excluded.is_played),
    last_played_at = MAX(episodes.last_played_at, excluded.last_played_at),
    pick_comment = CASE WHEN excluded.pick_comment != '' THEN excluded.pick_comment ELSE episodes.pick_comment END,
    updated_at = excluded.updated_at
`;

function dbUpsertPodcast(db, pod, touchSub = false) {
  if (!db || !pod || !pod.pid) return;
  const pid = String(pod.pid);
  const now = Date.now();
  const stmt = db.prepare(touchSub ? UPSERT_PODCAST_SUB_SQL : UPSERT_PODCAST_META_SQL);
  stmt.run(
    pid,
    String(pod.itunesId || pod.itunes_id || ''),
    String(pod.feedUrl || pod.feed_url || ''),
    String(pod.title || ''),
    String(pod.author || ''),
    String(pod.brief || ''),
    String(pod.description || ''),
    ensureHttps(pod.cover || ''),
    String(pod.category || ''),
    String(pod.color || colorForString(pod.title || pid)),
    Math.max(0, Number(pod.episodeCount ?? pod.episode_count ?? 0) || 0),
    String(pod.latestPubDate || pod.latest_pub_date || ''),
    pod.subscribed ? 1 : 0,
    pod.starred ? 1 : 0,
    Math.max(0, Number(pod.subscribedAt ?? pod.subscribed_at ?? (pod.subscribed ? now : 0)) || 0),
    String(pod.etag || ''),
    String(pod.lastModified || pod.last_modified || ''),
    Math.max(0, Number(pod.fetchedAt ?? pod.fetched_at ?? 0) || 0),
    now
  );
}

function dbUpsertEpisode(db, ep, stmtOverride = null) {
  if (!db || !ep || !ep.eid) return;
  const eid = String(ep.eid);
  const now = Date.now();
  const pubDate = String(ep.pubDate || ep.pub_date || '');
  const pubMs =
    Number(ep.pubMs ?? ep.pub_ms ?? 0) ||
    (pubDate && Number.isFinite(Date.parse(`${pubDate}T00:00:00Z`))
      ? Date.parse(`${pubDate}T00:00:00Z`)
      : 0);
  const txUrl = ensureHttps(ep.transcriptUrl || ep.transcript_url || '');
  const prog = Math.max(0, Math.round(Number(ep.progressSec ?? ep.progress_sec ?? 0) || 0));
  const fin = Boolean(ep.isFinished ?? ep.is_finished) ? 1 : 0;
  const played = fin || prog > 5 || Boolean(ep.isPlayed ?? ep.is_played) ? 1 : 0;
  const chs = Array.isArray(ep.chapters) && ep.chapters.length ? JSON.stringify(ep.chapters) : '[]';
  const stmt = stmtOverride || db.prepare(UPSERT_EPISODE_SQL);
  stmt.run(
    eid,
    String(ep.pid || ''),
    String(ep.feedUrl || ep.feed_url || ''),
    String(ep.title || ''),
    String(ep.podcastTitle || ep.podcast_title || ''),
    String(ep.podcastColor || ep.podcast_color || ''),
    String(ep.category || ''),
    String(ep.author || ''),
    Math.max(0, Math.round(Number(ep.duration || 0) || 0)),
    pubDate,
    pubMs,
    ensureHttps(ep.cover || ''),
    ensureHttps(ep.audioUrl || ep.audio_url || ''),
    String(ep.shareUrl || ep.share_url || ''),
    String(ep.summary || ''),
    String(ep.shownotes || ''),
    chs,
    txUrl,
    String(ep.transcriptType || ep.transcript_type || ''),
    Boolean(ep.hasTranscript ?? ep.has_transcript ?? txUrl) ? 1 : 0,
    String(ep.localFile || ep.local_file || ''),
    Math.max(0, Math.round(Number(ep.bytes || 0) || 0)),
    Math.max(0, Number(ep.downloadedAt ?? ep.downloaded_at ?? 0) || 0),
    ep.favorited ? 1 : 0,
    Math.max(0, Number(ep.favoritedAt ?? ep.favorited_at ?? (ep.favorited ? now : 0)) || 0),
    prog,
    fin,
    played,
    Math.max(0, Number(ep.lastPlayedAt ?? ep.last_played_at ?? 0) || 0),
    String(ep.pickComment || ep.pick_comment || ''),
    now
  );
}

function migrateLegacyFilesToSqlite(db, stateDir) {
  if (!db || egafDb.getMeta(db, 'legacy_migrated_v2', false)) return;
  const libFile = path.join(stateDir, 'library.json');
  const lib = readJsonSafe(libFile, null);
  const qData = readJsonSafe(path.join(stateDir, 'queue.json'), null);
  const dlData = readJsonSafe(path.join(stateDir, 'downloads.json'), null);
  const feedsDir = path.join(stateDir, 'feeds');
  const txDir = path.join(stateDir, 'transcripts');
  const now = Date.now();

  egafDb.withTransaction(db, () => {
    const epStmt = db.prepare(UPSERT_EPISODE_SQL);

    // 1. Migrate cached RSS feeds (`feeds/*.json`)
    if (fs.existsSync(feedsDir)) {
      for (const fname of fs.readdirSync(feedsDir)) {
        if (!fname.endsWith('.json')) continue;
        const fc = readJsonSafe(path.join(feedsDir, fname), null);
        if (!fc || !fc.podcast) continue;
        dbUpsertPodcast(
          db,
          {
            ...fc.podcast,
            fetchedAt: Number(fc.fetchedAt || 0),
            etag: fc.etag || '',
            lastModified: fc.lastModified || '',
          },
          false
        );
        for (const ep of Array.isArray(fc.episodes) ? fc.episodes : []) {
          dbUpsertEpisode(db, { ...ep, pid: ep.pid || fc.podcast.pid || '' }, epStmt);
        }
      }
    }

    // 2. Migrate `library.json` (or seed initial 4 open-RSS podcasts on brand-new install)
    if (lib && typeof lib === 'object') {
      for (const [pid, pm] of Object.entries(lib.podcastsMeta || {})) {
        if (pm && typeof pm === 'object') dbUpsertPodcast(db, { ...pm, pid }, false);
      }
      for (const [eid, em] of Object.entries(lib.episodesMeta || {})) {
        if (em && typeof em === 'object') dbUpsertEpisode(db, { ...em, eid }, epStmt);
      }
      (Array.isArray(lib.subscriptions) ? lib.subscriptions : []).forEach((sub, idx) => {
        dbUpsertPodcast(
          db,
          {
            ...sub,
            subscribed: true,
            starred: Boolean(sub.starred),
            subscribedAt: Number(sub.subscribedAt || now - idx * 1000),
          },
          true
        );
      });
      (Array.isArray(lib.favorites) ? lib.favorites : []).forEach((fav, idx) => {
        dbUpsertEpisode(db, { ...fav, favorited: true, favoritedAt: now - idx * 1000 }, epStmt);
      });
      (Array.isArray(lib.history) ? lib.history : []).forEach((hep, idx) => {
        dbUpsertEpisode(db, { ...hep, isPlayed: true, lastPlayedAt: now - idx * 1000 }, epStmt);
      });
      const progStmt = db.prepare(
        `UPDATE episodes SET
           progress_sec = MAX(progress_sec, ?),
           is_finished = MAX(is_finished, ?),
           is_played = 1,
           last_played_at = MAX(last_played_at, ?)
         WHERE eid = ?`
      );
      for (const [eid, pr] of Object.entries(lib.progress || {})) {
        if (pr && typeof pr === 'object') {
          progStmt.run(
            Math.max(0, Math.round(Number(pr.pos || 0))),
            pr.finished ? 1 : 0,
            Number(pr.updatedAt || now),
            eid
          );
        }
      }
      const bmStmt = db.prepare(
        `INSERT OR REPLACE INTO bookmarks (id, eid, pid, sec, label, score, created_at)
         VALUES (?, ?, COALESCE((SELECT pid FROM episodes WHERE eid = ?), ''), ?, ?, ?, ?)`
      );
      for (const [eid, arr] of Object.entries(lib.bookmarks || {})) {
        if (!Array.isArray(arr)) continue;
        for (const bm of arr) {
          const sec = Math.max(0, Math.round(Number(bm?.sec || 0)));
          bmStmt.run(
            `${eid}@${sec}`,
            eid,
            eid,
            sec,
            String(bm?.label || '').trim(),
            Number(bm?.score || 25),
            Number(bm?.createdAt || now)
          );
        }
      }
      const logStmt = db.prepare(
        `INSERT INTO listening_daily (day, pid, seconds) VALUES (?, ?, ?)
         ON CONFLICT(day, pid) DO UPDATE SET seconds = MAX(listening_daily.seconds, excluded.seconds)`
      );
      for (const [day, perPod] of Object.entries(lib.listeningLog || {})) {
        if (!perPod || typeof perPod !== 'object') continue;
        for (const [pid, sec] of Object.entries(perPod)) {
          const s = Math.max(0, Math.round(Number(sec || 0)));
          if (s > 0) logStmt.run(day, pid, s);
        }
      }
    }

    // 3. Migrate `downloads.json`
    const dlItems = dlData?.items && typeof dlData.items === 'object' ? dlData.items : {};
    for (const [eid, rec] of Object.entries(dlItems)) {
      if (!rec?.file) continue;
      try {
        const st = fs.statSync(rec.file);
        if (st.size > 0) {
          dbUpsertEpisode(
            db,
            {
              ...rec,
              eid,
              localFile: rec.file,
              bytes: st.size,
              downloadedAt: Number(rec.downloadedAt || now),
            },
            epStmt
          );
        }
      } catch { /* missing file */ }
    }

    // 4. Migrate `transcripts/*.json`
    if (fs.existsSync(txDir)) {
      const txStmt = db.prepare(
        'INSERT OR REPLACE INTO transcripts (eid, source, segments_json, updated_at) VALUES (?, ?, ?, ?)'
      );
      const flagStmt = db.prepare('UPDATE episodes SET has_transcript = 1 WHERE eid = ?');
      for (const fname of fs.readdirSync(txDir)) {
        if (!fname.endsWith('.json')) continue;
        const td = readJsonSafe(path.join(txDir, fname), null);
        if (td?.eid && Array.isArray(td.segments) && td.segments.length) {
          txStmt.run(
            String(td.eid),
            String(td.source || 'cache'),
            JSON.stringify(td.segments),
            Number(td.updatedAt || now)
          );
          flagStmt.run(String(td.eid));
        }
      }
    }

    // 5. Migrate `queue.json`
    if (qData && typeof qData === 'object') {
      const qEids = [];
      for (const qep of Array.isArray(qData.episodes) ? qData.episodes : []) {
        if (qep?.eid) {
          dbUpsertEpisode(db, qep, epStmt);
          qEids.push(String(qep.eid));
        }
      }
      egafDb.putMeta(db, 'queue_state', {
        currentEid: String(qData.currentEid || ''),
        directoryCountry: String(qData.directoryCountry || 'CN'),
        searchHistory: Array.isArray(qData.searchHistory) ? qData.searchHistory : [],
        eids: qEids,
      });
      if (qData.seenPodcasts && typeof qData.seenPodcasts === 'object') {
        const seenStmt = db.prepare('UPDATE podcasts SET seen_pub_date = ? WHERE pid = ?');
        for (const [pid, stamp] of Object.entries(qData.seenPodcasts)) {
          if (typeof stamp === 'string') seenStmt.run(stamp, pid);
        }
      }
      if (qData.podcastPrefs && typeof qData.podcastPrefs === 'object') {
        const prefStmt = db.prepare(
          'UPDATE podcasts SET pref_speed = ?, pref_skip_intro = ?, pref_skip_outro = ? WHERE pid = ?'
        );
        for (const [pid, pr] of Object.entries(qData.podcastPrefs)) {
          if (pr && typeof pr === 'object') {
            prefStmt.run(
              Number(pr.speed || pr[':speed'] || 0),
              Number(pr['skip-intro'] || pr.skipIntro || 0),
              Number(pr['skip-outro'] || pr.skipOutro || 0),
              pid
            );
          }
        }
      }
    }

    // 6. Migrate `discovery-cache-*.json`
    for (const cc of ['cn', 'us']) {
      const df = path.join(stateDir, `discovery-cache-${cc}.json`);
      const parsed = readJsonSafe(df, null);
      if (parsed && typeof parsed === 'object') {
        db.prepare(
          'INSERT OR REPLACE INTO directory_cache (cache_key, payload_json, updated_at) VALUES (?, ?, ?)'
        ).run(`discover:${cc.toUpperCase()}`, JSON.stringify(parsed), Number(parsed.fetchedAt || now));
      }
    }

    // Seed default subscriptions only on a completely empty install (no subscriptions & no legacy file)
    const subCnt = db.prepare('SELECT COUNT(*) AS c FROM podcasts WHERE subscribed = 1').get()?.c ?? 0;
    if (subCnt === 0 && !lib) {
      SEED_PODCASTS.slice(0, 4).forEach((p, idx) => {
        dbUpsertPodcast(
          db,
          { ...p, subscribed: true, starred: idx < 2, subscribedAt: now - idx * 60000 },
          true
        );
      });
    }

    egafDb.putMeta(db, 'legacy_migrated_v2', true);
  });
}

function getDb(stateDir) {
  ensureStateDir(stateDir);
  const dbPath = path.join(stateDir, 'podcast.sqlite');
  const db = egafDb.openEgafDb(dbPath, {
    migrations: [[1, PODCAST_SCHEMA_V1]],
    busyTimeout: 3000,
  });
  if (db) migrateLegacyFilesToSqlite(db, stateDir);
  return db;
}

const EPISODE_LIST_COLS_SQL = `
  e.eid, e.pid, e.feed_url, e.title, e.podcast_title, e.podcast_color, e.category, e.author,
  e.duration, e.pub_date, e.pub_ms, e.cover, e.audio_url, e.share_url, e.summary,
  e.transcript_url, e.transcript_type, e.has_transcript, e.local_file, e.bytes,
  e.favorited, e.progress_sec, e.is_finished, e.is_played, e.pick_comment
`;

function rowToEpisode(row, includeShownotes = false) {
  if (!row || !row.eid) return null;
  const dur = Math.max(0, Math.round(Number(row.duration || 0)));
  const prog = Math.max(0, Math.round(Number(row.progress_sec || 0)));
  const fin = Boolean(row.is_finished || (dur > 30 && prog >= dur - 15));
  const out = {
    eid: row.eid,
    pid: row.pid || '',
    feedUrl: row.feed_url || '',
    title: row.title || '未命名单集',
    podcastTitle: row.podcast_title || '',
    podcastColor: row.podcast_color || '',
    category: row.category || '',
    author: row.author || '',
    duration: dur,
    pubDate: row.pub_date || '',
    pubMs: Number(row.pub_ms || 0),
    cover: row.cover || '',
    audioUrl: row.audio_url || '',
    shareUrl: row.share_url || '',
    summary: row.summary || '',
    shownotes: includeShownotes ? row.shownotes || '' : '',
    transcriptUrl: row.transcript_url || '',
    transcriptType: row.transcript_type || '',
    hasTranscript: Boolean(row.has_transcript || row.transcript_url),
    localFile: row.local_file || '',
    bytes: Number(row.bytes || 0),
    favorited: Boolean(row.favorited),
    progressSec: prog,
    isFinished: fin,
    isPlayed: Boolean(fin || prog > 5 || row.is_played),
    pickComment: row.pick_comment || '',
  };
  if (includeShownotes && row.chapters_json) {
    try {
      const chs = JSON.parse(row.chapters_json);
      if (Array.isArray(chs) && chs.length) out.chapters = chs;
    } catch { /* ignore */ }
  }
  return out;
}

function rowToPodcast(row, extra = {}) {
  if (!row || !row.pid) return null;
  const latest = row.latest_pub_date || '';
  const seen = row.seen_pub_date || '';
  const sub = Boolean(row.subscribed);
  return {
    pid: row.pid,
    itunesId: row.itunes_id || '',
    feedUrl: row.feed_url || '',
    title: row.title || '未命名播客',
    author: row.author || '',
    brief: row.brief || '',
    description: row.description || row.brief || '',
    cover: row.cover || '',
    category: row.category || '',
    color: row.color || colorForString(row.title || row.pid),
    episodeCount: Number(row.episode_count || 0),
    latestPubDate: latest,
    subscribed: sub,
    starred: Boolean(row.starred),
    hasUnread: Boolean(sub && latest && (!seen || latest > seen)),
    fetchedAt: Number(row.fetched_at || 0),
    ...extra,
  };
}

function decoratePodcastDb(db, pod) {
  if (!pod || !pod.pid) return null;
  if (!db) return { ...pod, subscribed: Boolean(pod.subscribed), starred: Boolean(pod.starred) };
  const row =
    db.prepare('SELECT pid, feed_url, itunes_id, color, subscribed, starred FROM podcasts WHERE pid = ?').get(String(pod.pid)) ||
    (pod.feedUrl
      ? db.prepare('SELECT pid, feed_url, itunes_id, color, subscribed, starred FROM podcasts WHERE feed_url = ?').get(String(pod.feedUrl))
      : null);
  return {
    ...pod,
    pid: row?.pid || pod.pid,
    feedUrl: pod.feedUrl || row?.feed_url || '',
    itunesId: pod.itunesId || row?.itunes_id || '',
    color: pod.color || row?.color || colorForString(pod.title || pod.pid),
    subscribed: Boolean(row?.subscribed),
    starred: Boolean(row?.starred),
  };
}

function decorateEpisodeDb(db, ep, stripShownotes = true) {
  if (!ep || !ep.eid) return null;
  const row = db
    ? db
        .prepare(
          `SELECT duration, progress_sec, is_finished, is_played, favorited,
                  has_transcript, transcript_url, local_file, bytes
           FROM episodes WHERE eid = ?`
        )
        .get(String(ep.eid))
    : null;
  const dur = Math.max(0, Math.round(Number(ep.duration || row?.duration || 0)));
  const prog = row ? Math.max(0, Math.round(Number(row.progress_sec || 0))) : Number(ep.progressSec || 0);
  const fin = Boolean(row?.is_finished || ep.isFinished || (dur > 30 && prog >= dur - 15));
  const localFile = row?.local_file && fs.existsSync(row.local_file) ? row.local_file : '';
  return {
    ...ep,
    shownotes: stripShownotes ? '' : ep.shownotes || '',
    duration: dur,
    progressSec: prog,
    isFinished: fin,
    isPlayed: Boolean(fin || prog > 5 || row?.is_played || ep.isPlayed),
    favorited: Boolean(row?.favorited ?? ep.favorited),
    hasTranscript: Boolean(ep.hasTranscript || ep.transcriptUrl || row?.has_transcript || row?.transcript_url),
    localFile,
    bytes: localFile ? Number(row?.bytes || ep.bytes || 0) : Number(ep.bytes || 0),
  };
}

function readDirectoryCache(db, key, maxAgeMs = DIR_TTL_MS) {
  if (!db) return null;
  const row = db
    .prepare('SELECT payload_json, updated_at FROM directory_cache WHERE cache_key = ?')
    .get(String(key));
  if (!row) return null;
  if (maxAgeMs > 0 && Date.now() - Number(row.updated_at || 0) > maxAgeMs) return null;
  try {
    return JSON.parse(row.payload_json);
  } catch {
    return null;
  }
}

function writeDirectoryCache(db, key, payload) {
  if (!db) return;
  db.prepare(
    'INSERT OR REPLACE INTO directory_cache (cache_key, payload_json, updated_at) VALUES (?, ?, ?)'
  ).run(String(key), JSON.stringify(payload), Date.now());
}

// ---------------------------------------------------------------------------
// Transcripts (Podcasting 2.0 + Whisper Cached in `transcripts` Table)
// ---------------------------------------------------------------------------

function parseTranscriptBody(rawText, mimeType = '') {
  const body = String(rawText || '').trim();
  if (!body) return [];

  if (mimeType.includes('json') || body.startsWith('{') || body.startsWith('[')) {
    try {
      const parsed = JSON.parse(body);
      const arr = Array.isArray(parsed)
        ? parsed
        : Array.isArray(parsed?.segments)
          ? parsed.segments
          : Array.isArray(parsed?.cues)
            ? parsed.cues
            : [];
      const segs = arr
        .map((s) => ({
          sec: Math.max(0, Number(s?.startTime ?? s?.start ?? s?.sec ?? 0)),
          text: stripHtmlPreview(String(s?.body ?? s?.text ?? ''), 600),
        }))
        .filter((s) => Number.isFinite(s.sec) && s.text.length > 0);
      if (segs.length) return segs;
    } catch { /* fall through */ }
  }

  const vttBlocks = body.replace(/\r\n?/g, '\n').split(/\n{2,}/);
  const cueSegs = [];
  for (const blk of vttBlocks) {
    const lines = blk.split('\n').map((l) => l.trim()).filter(Boolean);
    if (!lines.length || /^WEBVTT\b/i.test(lines[0]) || /^NOTE\b/i.test(lines[0])) continue;
    const arrowIdx = lines.findIndex((l) => l.includes('-->'));
    if (arrowIdx < 0) continue;
    const sec = parseDurationSec(lines[arrowIdx].split('-->')[0].trim());
    const txt = stripHtmlPreview(lines.slice(arrowIdx + 1).join(' '), 600);
    if (txt) cueSegs.push({ sec, text: txt });
  }
  if (cueSegs.length) return cueSegs;

  const mdSegs = [];
  for (const ln of body.split(/\r?\n/)) {
    const m = ln.trim().match(/^(?:\*\*)?\[(\d{1,2}:[0-5]\d(?::[0-5]\d)?)\](?:\*\*)?\s*(.+)$/);
    if (m) mdSegs.push({ sec: parseDurationSec(m[1]), text: m[2].trim() });
  }
  return mdSegs;
}

function saveCachedTranscript(stateDir, eid, segments, source = 'whisper') {
  if (!eid || !Array.isArray(segments)) return { ok: false };
  const clean = segments
    .map((s) => ({
      sec: Math.max(0, Math.round(Number(s?.sec ?? (Array.isArray(s) ? s[0] : 0)) * 10) / 10),
      text: String(s?.text ?? (Array.isArray(s) ? s[1] : '') ?? '').trim(),
    }))
    .filter((s) => s.text.length > 0);
  if (!clean.length) return { ok: false };
  const db = getDb(stateDir);
  if (db) {
    egafDb.withTransaction(db, () => {
      db.prepare(
        'INSERT OR REPLACE INTO transcripts (eid, source, segments_json, updated_at) VALUES (?, ?, ?, ?)'
      ).run(String(eid), String(source), JSON.stringify(clean), Date.now());
      db.prepare('UPDATE episodes SET has_transcript = 1 WHERE eid = ?').run(String(eid));
    });
  }
  return { ok: true, count: clean.length };
}

async function readOrFetchTranscript(stateDir, eid, transcriptUrl = '', transcriptType = '') {
  const db = getDb(stateDir);
  if (db) {
    const cached = db
      .prepare('SELECT source, segments_json FROM transcripts WHERE eid = ?')
      .get(String(eid));
    if (cached?.segments_json) {
      try {
        const segs = JSON.parse(cached.segments_json);
        if (Array.isArray(segs) && segs.length > 0) {
          return { status: 'available', segments: segs, source: cached.source || 'cache' };
        }
      } catch { /* ignore */ }
    }
  }
  const epRow = db
    ? db.prepare('SELECT transcript_url, transcript_type FROM episodes WHERE eid = ?').get(String(eid))
    : null;
  const url = ensureHttps(transcriptUrl || epRow?.transcript_url || '');
  const mime = String(transcriptType || epRow?.transcript_type || '');
  if (url) {
    try {
      const res = await fetch(url, {
        headers: { 'User-Agent': FEED_UA },
        redirect: 'follow',
        signal: AbortSignal.timeout(10000),
      });
      if (res.ok) {
        const raw = await res.text();
        const segs = parseTranscriptBody(raw, mime || res.headers.get('content-type') || '');
        if (segs.length > 0) {
          saveCachedTranscript(stateDir, eid, segs, 'podcasting2.0');
          return { status: 'available', segments: segs, source: 'podcasting2.0' };
        }
      }
    } catch { /* fall back */ }
  }
  return { status: 'unavailable', segments: [] };
}

// ---------------------------------------------------------------------------
// Standard RSS 2.0 / Atom / Podcasting 2.0 / Podlove Chapters XML Parser
// ---------------------------------------------------------------------------

function extractXmlTag(block, tagNames) {
  for (const tag of tagNames) {
    const escaped = tag.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const re = new RegExp(`<${escaped}(?:\\s[^>]*)?>([\\s\\S]*?)<\\/${escaped}>`, 'i');
    const m = re.exec(block);
    if (m && m[1] !== undefined) {
      const val = decodeXmlEntities(m[1]).trim();
      if (val) return val;
    }
  }
  return '';
}

function extractXmlAttr(block, tagNames, attrName) {
  for (const tag of tagNames) {
    const escaped = tag.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const re = new RegExp(`<${escaped}\\s+[^>]*?\\b${attrName}\\s*=\\s*["']([^"']+)["'][^>]*\\/?>`, 'i');
    const m = re.exec(block);
    if (m && m[1]) return decodeXmlEntities(m[1]).trim();
  }
  return '';
}

function extractPodloveChapters(itemBlock) {
  const out = [];
  const re = /<psc:chapter\s+([^>]+?)\/?>/gi;
  let m;
  while ((m = re.exec(itemBlock)) !== null) {
    const attrs = m[1];
    const startM = /\bstart\s*=\s*["']([^"']+)["']/i.exec(attrs);
    const titleM = /\btitle\s*=\s*["']([^"']+)["']/i.exec(attrs);
    if (startM && titleM) {
      const sec = parseDurationSec(startM[1]);
      const label = decodeXmlEntities(titleM[1]).trim();
      if (label) out.push({ sec, time: formatClockSec(sec), label });
    }
  }
  return out;
}

function extractPodcast20Transcript(itemBlock) {
  const re = /<podcast:transcript\s+([^>]+?)\/?>/gi;
  let best = null;
  let m;
  while ((m = re.exec(itemBlock)) !== null) {
    const attrs = m[1];
    const urlM = /\burl\s*=\s*["']([^"']+)["']/i.exec(attrs);
    if (!urlM || !urlM[1]) continue;
    const typeM = /\btype\s*=\s*["']([^"']+)["']/i.exec(attrs);
    const t = typeM ? typeM[1].toLowerCase() : '';
    const cand = { url: ensureHttps(decodeXmlEntities(urlM[1]).trim()), type: t };
    if (t.includes('srt') || t.includes('vtt') || t.includes('json')) return cand;
    if (!best) best = cand;
  }
  return best;
}

function parseRssXml(xmlText, feedUrl, fallbackPod = {}) {
  const xml = String(xmlText || '');
  if (!xml.includes('<rss') && !xml.includes('<feed') && !xml.includes('<channel')) {
    throw new Error('目标地址返回的不是有效的 Podcast RSS / Atom XML');
  }
  const firstItemIdx = (() => {
    const i1 = xml.search(/<item[\s>]/i);
    const i2 = xml.search(/<entry[\s>]/i);
    if (i1 >= 0 && i2 >= 0) return Math.min(i1, i2);
    return i1 >= 0 ? i1 : i2;
  })();
  const headerXml = firstItemIdx >= 0 ? xml.slice(0, firstItemIdx) : xml;

  const pid = fallbackPod.pid || `rss:${sha1Short(feedUrl)}`;
  const rawTitle = extractXmlTag(headerXml, ['title']) || fallbackPod.title || '未命名播客';
  const title = stripHtmlPreview(rawTitle, 120) || '未命名播客';
  const author =
    stripHtmlPreview(
      extractXmlTag(headerXml, ['itunes:author', 'author', 'dc:creator', 'managingEditor']),
      80
    ) ||
    fallbackPod.author ||
    '';
  const rawDesc =
    extractXmlTag(headerXml, ['description', 'itunes:summary', 'subtitle', 'content:encoded']) ||
    fallbackPod.description ||
    '';
  const description = stripHtmlPreview(rawDesc, 400);
  const brief =
    stripHtmlPreview(extractXmlTag(headerXml, ['itunes:subtitle']), 120) ||
    fallbackPod.brief ||
    stripHtmlPreview(description, 90);
  const cover = ensureHttps(
    extractXmlAttr(headerXml, ['itunes:image'], 'href') ||
      (() => {
        const imgBlk = extractXmlTag(headerXml, ['image']);
        return imgBlk ? extractXmlTag(imgBlk, ['url']) : '';
      })() ||
      fallbackPod.cover ||
      ''
  );
  const category =
    extractXmlAttr(headerXml, ['itunes:category'], 'text') ||
    extractXmlTag(headerXml, ['category']) ||
    fallbackPod.category ||
    '';
  const color = fallbackPod.color || colorForString(title);

  const itemRe = /<(?:item|entry)(?:\s[^>]*)?>([\s\S]*?)<\/(?:item|entry)>/gi;
  const episodes = [];
  let m;
  while ((m = itemRe.exec(xml)) !== null) {
    const blk = m[1];
    const audioUrl = ensureHttps(
      extractXmlAttr(blk, ['enclosure'], 'url') ||
        (() => {
          const linkRe = /<link\s+[^>]*rel=["']enclosure["'][^>]*>/i.exec(blk);
          return linkRe ? extractXmlAttr(linkRe[0], ['link'], 'href') : '';
        })() ||
        extractXmlAttr(blk, ['media:content'], 'url')
    );
    if (!audioUrl) continue;
    const guid = extractXmlTag(blk, ['guid', 'id']) || audioUrl;
    const eid = `ep:${sha1Short(`${pid}:${guid}`)}`;
    const epTitle = stripHtmlPreview(extractXmlTag(blk, ['title']), 180) || '未命名单集';
    const pubRaw = extractXmlTag(blk, ['pubDate', 'published', 'updated', 'dc:date']);
    const pubDate = toCnDate(pubRaw);
    const pubMs = Number.isFinite(Date.parse(pubRaw)) ? Date.parse(pubRaw) : 0;
    const duration = parseDurationSec(extractXmlTag(blk, ['itunes:duration', 'duration']));
    let shownotes =
      extractXmlTag(blk, ['content:encoded', 'description', 'itunes:summary', 'summary', 'content']) || '';
    const pscChapters = extractPodloveChapters(blk);
    if (pscChapters.length > 0 && !/\b\d{1,2}:[0-5]\d\b/.test(shownotes)) {
      const chHtml = pscChapters.map((c) => `<li>[${c.time}] ${c.label}</li>`).join('');
      shownotes = `<ul>${chHtml}</ul>\n${shownotes}`;
    }
    const p20Tx = extractPodcast20Transcript(blk);
    const chaptersUrl = ensureHttps(extractXmlAttr(blk, ['podcast:chapters'], 'url'));
    const epCover = ensureHttps(
      extractXmlAttr(blk, ['itunes:image', 'media:thumbnail'], 'href') ||
        extractXmlAttr(blk, ['media:thumbnail'], 'url') ||
        cover
    );
    const bytes = Number(extractXmlAttr(blk, ['enclosure'], 'length') || 0);
    const link = extractXmlTag(blk, ['link']) || extractXmlAttr(blk, ['link'], 'href') || '';

    episodes.push({
      eid,
      pid,
      feedUrl,
      title: epTitle,
      podcastTitle: title,
      podcastColor: color,
      category,
      author,
      duration,
      pubDate,
      pubMs,
      cover: epCover,
      audioUrl,
      shareUrl: link,
      transcriptUrl: p20Tx ? p20Tx.url : '',
      transcriptType: p20Tx ? p20Tx.type : '',
      chaptersUrl,
      chapters: pscChapters,
      hasTranscript: Boolean(p20Tx),
      bytes: Number.isFinite(bytes) ? bytes : 0,
      summary: stripHtmlPreview(shownotes, 140),
      shownotes,
    });
    if (episodes.length >= 300) break;
  }

  episodes.sort((a, b) => (b.pubMs || 0) - (a.pubMs || 0));
  const latestPubDate = episodes[0]?.pubDate || fallbackPod.latestPubDate || '';
  const podcast = {
    pid,
    feedUrl,
    itunesId: fallbackPod.itunesId || '',
    title,
    author,
    brief,
    description,
    cover,
    category,
    color,
    episodeCount: Math.max(Number(fallbackPod.episodeCount || 0), episodes.length),
    latestPubDate,
  };
  return { podcast, episodes };
}

async function fetchItunesEpisodesFallback(itunesId, fallbackPod = {}, country = 'CN') {
  if (!itunesId) throw new Error('无可用的 iTunes ID 回退源');
  const cc = normalizeCountry(country);
  const url = `${ITUNES_BASE}/lookup?id=${encodeURIComponent(itunesId)}&country=${cc}&entity=podcastEpisode&limit=80`;
  const res = await fetch(url, {
    headers: { 'User-Agent': FEED_UA, Accept: 'application/json' },
    signal: AbortSignal.timeout(8000),
  });
  if (!res.ok) throw new Error(`iTunes 单集查询失败 (HTTP ${res.status})`);
  const json = await res.json();
  const rows = Array.isArray(json?.results) ? json.results : [];
  const col = rows.find((r) => r.wrapperType === 'track' || r.kind === 'podcast') || {};
  const pid = fallbackPod.pid || `itunes:${itunesId}`;
  const feedUrl = String(col.feedUrl || fallbackPod.feedUrl || '');
  const title = String(col.collectionName || fallbackPod.title || '未命名播客');
  const author = String(col.artistName || fallbackPod.author || '');
  const cover = ensureHttps(col.artworkUrl600 || col.artworkUrl100 || fallbackPod.cover || '');
  const category = String(col.primaryGenreName || fallbackPod.category || '');
  const color = fallbackPod.color || colorForString(title);

  const episodes = rows
    .filter((r) => r.kind === 'podcast-episode' && r.episodeUrl)
    .map((r) => {
      const pubRaw = String(r.releaseDate || '');
      const shownotes = String(r.description || r.shortDescription || '');
      return {
        eid: `ep:${sha1Short(`${pid}:${r.episodeGuid || r.trackId}`)}`,
        pid,
        feedUrl,
        title: String(r.trackName || '未命名单集'),
        podcastTitle: title,
        podcastColor: color,
        category,
        author,
        duration: Math.max(0, Math.round(Number(r.trackTimeMillis || 0) / 1000)),
        pubDate: toCnDate(pubRaw),
        pubMs: Number.isFinite(Date.parse(pubRaw)) ? Date.parse(pubRaw) : 0,
        cover: ensureHttps(r.artworkUrl600 || r.artworkUrl160 || cover),
        audioUrl: ensureHttps(r.episodeUrl),
        shareUrl: String(r.trackViewUrl || ''),
        summary: stripHtmlPreview(shownotes, 140),
        shownotes,
      };
    });

  const podcast = {
    pid,
    itunesId: String(itunesId),
    feedUrl,
    title,
    author,
    brief: fallbackPod.brief || stripHtmlPreview(episodes[0]?.summary || '', 80),
    description: fallbackPod.description || stripHtmlPreview(episodes[0]?.shownotes || '', 240),
    cover,
    category,
    color,
    episodeCount: Math.max(Number(col.trackCount || fallbackPod.episodeCount || 0), episodes.length),
    latestPubDate: episodes[0]?.pubDate || '',
  };
  return { podcast, episodes };
}

function persistFeedToSqlite(db, podcast, episodes, etag = '', lastModified = '') {
  if (!db || !podcast?.pid) return;
  const now = Date.now();
  egafDb.withTransaction(db, () => {
    dbUpsertPodcast(
      db,
      {
        ...podcast,
        etag,
        lastModified,
        fetchedAt: now,
      },
      false
    );
    const epStmt = db.prepare(UPSERT_EPISODE_SQL);
    for (const ep of episodes) {
      dbUpsertEpisode(db, { ...ep, pid: podcast.pid }, epStmt);
    }
  });
}

async function loadPodcastFeed(stateDir, podMeta, forceRefresh = false, country = 'CN') {
  const db = getDb(stateDir);
  const pidHint = String(podMeta?.pid || '').trim();
  const dbPodRow =
    db && pidHint
      ? db.prepare('SELECT * FROM podcasts WHERE pid = ?').get(pidHint)
      : db && podMeta?.feedUrl
        ? db.prepare('SELECT * FROM podcasts WHERE feed_url = ?').get(String(podMeta.feedUrl).trim())
        : null;

  const effPid = pidHint || dbPodRow?.pid || (podMeta?.feedUrl ? `rss:${sha1Short(podMeta.feedUrl)}` : '');
  const feedUrl = String(podMeta?.feedUrl || dbPodRow?.feed_url || '').trim();
  const itunesId =
    String(podMeta?.itunesId || dbPodRow?.itunes_id || '').trim() ||
    (effPid.startsWith('itunes:') ? effPid.slice(7) : '');
  const xyzMatch = effPid.match(/^xyz:([0-9a-f]{24})$/i);

  // Fast SQLite WAL hit when TTL is fresh
  const cachedEps =
    db && effPid
      ? db
          .prepare(`SELECT ${EPISODE_LIST_COLS_SQL} FROM episodes e WHERE e.pid = ? ORDER BY e.pub_ms DESC, e.pub_date DESC`)
          .all(effPid)
          .map((r) => rowToEpisode(r, false))
          .filter(Boolean)
      : [];

  if (
    !forceRefresh &&
    dbPodRow &&
    cachedEps.length > 0 &&
    Date.now() - Number(dbPodRow.fetched_at || 0) < FEED_TTL_MS
  ) {
    return { podcast: rowToPodcast(dbPodRow), episodes: cachedEps };
  }

  if (xyzMatch && !feedUrl) {
    const xyzRes = await fetchPublicXyzPodcast(xyzMatch[1]);
    if (db) persistFeedToSqlite(db, xyzRes.podcast, xyzRes.episodes);
    return xyzRes;
  }

  const mergedMeta = {
    ...(dbPodRow ? rowToPodcast(dbPodRow) : {}),
    ...podMeta,
    pid: effPid || podMeta?.pid,
    feedUrl,
    itunesId,
  };

  if (feedUrl) {
    const reqHeaders = {
      'User-Agent': FEED_UA,
      Accept: 'application/rss+xml, application/xml, text/xml, */*',
    };
    if (!forceRefresh && dbPodRow?.etag) reqHeaders['If-None-Match'] = dbPodRow.etag;
    if (!forceRefresh && dbPodRow?.last_modified) reqHeaders['If-Modified-Since'] = dbPodRow.last_modified;

    try {
      const res = await fetch(feedUrl, {
        headers: reqHeaders,
        redirect: 'follow',
        signal: AbortSignal.timeout(itunesId ? 5500 : 12000),
      });
      if (res.status === 304 && dbPodRow && cachedEps.length > 0) {
        if (db) {
          db.prepare('UPDATE podcasts SET fetched_at = ?, updated_at = ? WHERE pid = ?').run(
            Date.now(),
            Date.now(),
            dbPodRow.pid
          );
        }
        return { podcast: rowToPodcast(dbPodRow), episodes: cachedEps };
      }
      if (res.ok) {
        const xml = await res.text();
        const parsed = parseRssXml(xml, feedUrl, mergedMeta);
        if (db) {
          persistFeedToSqlite(
            db,
            parsed.podcast,
            parsed.episodes,
            res.headers.get('etag') || '',
            res.headers.get('last-modified') || ''
          );
          const freshPod = db.prepare('SELECT * FROM podcasts WHERE pid = ?').get(parsed.podcast.pid);
          const freshEps = db
            .prepare(`SELECT ${EPISODE_LIST_COLS_SQL} FROM episodes e WHERE e.pid = ? ORDER BY e.pub_ms DESC, e.pub_date DESC`)
            .all(parsed.podcast.pid)
            .map((r) => rowToEpisode(r, false));
          return {
            podcast: freshPod ? rowToPodcast(freshPod) : parsed.podcast,
            episodes: freshEps,
          };
        }
        return parsed;
      }
    } catch (err) {
      if (!itunesId && !cachedEps.length) throw err;
    }
  }

  if (itunesId) {
    try {
      const fb = await fetchItunesEpisodesFallback(itunesId, mergedMeta, country);
      if (db) {
        persistFeedToSqlite(db, fb.podcast, fb.episodes);
        const freshPod = db.prepare('SELECT * FROM podcasts WHERE pid = ?').get(fb.podcast.pid);
        const freshEps = db
          .prepare(`SELECT ${EPISODE_LIST_COLS_SQL} FROM episodes e WHERE e.pid = ? ORDER BY e.pub_ms DESC, e.pub_date DESC`)
          .all(fb.podcast.pid)
          .map((r) => rowToEpisode(r, false));
        return {
          podcast: freshPod ? rowToPodcast(freshPod) : fb.podcast,
          episodes: freshEps,
        };
      }
      return fb;
    } catch (err) {
      if (!cachedEps.length) throw err;
    }
  }

  if (dbPodRow && cachedEps.length > 0) {
    return { podcast: rowToPodcast(dbPodRow), episodes: cachedEps };
  }
  throw new Error('无法拉取该播客的公开 RSS 源');
}

// ---------------------------------------------------------------------------
// Public Share Page Direct Resolver (including public xiaoyuzhoufm.com HTML)
// ---------------------------------------------------------------------------

function parseNextDataHtml(html) {
  const m = String(html || '').match(/<script id="__NEXT_DATA__"[^>]*>([\s\S]*?)<\/script>/);
  if (!m) return null;
  try { return JSON.parse(m[1]); } catch { return null; }
}

function extractMetaContent(html, prop) {
  const re = new RegExp(
    `<meta\\s+[^>]*?(?:property|name)=["']${prop}["'][^>]*?content=["']([^"']+)["']`,
    'i'
  );
  const m = re.exec(html);
  return m ? decodeXmlEntities(m[1]).trim() : '';
}

function normalizeXyzPublicEpisode(rawEp, fallbackPod = {}) {
  if (!rawEp || typeof rawEp !== 'object') return null;
  const rawEid = String(rawEp.eid || '').trim();
  if (!rawEid) return null;
  const pod = rawEp.podcast || fallbackPod || {};
  const rawPid = String(rawEp.pid || pod.pid || '').trim();
  const pid = rawPid ? (rawPid.startsWith('xyz:') || rawPid.startsWith('itunes:') ? rawPid : `xyz:${rawPid}`) : fallbackPod.pid || '';
  const podTitle = String(pod.title || fallbackPod.title || '');
  const color = String(pod.color?.original || pod.color?.dark || fallbackPod.color || colorForString(podTitle));
  const cover = ensureHttps(
    rawEp.image?.middlePicUrl ||
      rawEp.image?.smallPicUrl ||
      rawEp.image?.picUrl ||
      pod.image?.middlePicUrl ||
      pod.image?.picUrl ||
      fallbackPod.cover ||
      ''
  );
  const audioUrl = ensureHttps(rawEp.enclosure?.url || rawEp.media?.source?.url || '');
  const shownotes = String(rawEp.shownotes || rawEp.description || '');
  const pubRaw = String(rawEp.pubDate || '');
  return {
    eid: `xyz:${rawEid}`,
    pid,
    title: String(rawEp.title || '未命名单集'),
    podcastTitle: podTitle,
    podcastColor: color,
    author: String(pod.author || ''),
    duration: Math.max(0, Math.round(Number(rawEp.duration || 0))),
    pubDate: toCnDate(pubRaw),
    pubMs: Number.isFinite(Date.parse(pubRaw)) ? Date.parse(pubRaw) : 0,
    cover,
    audioUrl,
    shareUrl: `${XYZ_WEB_BASE}/episode/${rawEid}`,
    summary: stripHtmlPreview(shownotes, 140),
    shownotes,
  };
}

async function fetchPublicXyzEpisode(hexId) {
  const res = await fetch(`${XYZ_WEB_BASE}/episode/${hexId}`, {
    headers: { 'User-Agent': FEED_UA, 'Accept-Language': 'zh-CN,zh;q=0.9' },
    signal: AbortSignal.timeout(12000),
  });
  if (!res.ok) throw new Error(`获取公开单集页面失败 (HTTP ${res.status})`);
  const html = await res.text();
  const nd = parseNextDataHtml(html);
  const rawEp = nd?.props?.pageProps?.episode;
  if (rawEp) {
    const ep = normalizeXyzPublicEpisode(rawEp);
    if (!ep?.audioUrl) throw new Error('该单集为付费或私密节目，公开页面未提供音频直链');
    return { episode: ep };
  }
  const ogAudio = ensureHttps(extractMetaContent(html, 'og:audio'));
  if (ogAudio) {
    const ogTitle = extractMetaContent(html, 'og:title') || `单集 ${hexId.slice(0, 8)}`;
    const ogImage = ensureHttps(extractMetaContent(html, 'og:image'));
    const ogDesc = extractMetaContent(html, 'og:description');
    return {
      episode: {
        eid: `xyz:${hexId}`,
        pid: '',
        title: ogTitle,
        podcastTitle: '公开单集',
        podcastColor: '#2563EB',
        author: '',
        duration: 0,
        pubDate: todayCnDate(),
        cover: ogImage,
        audioUrl: ogAudio,
        shareUrl: `${XYZ_WEB_BASE}/episode/${hexId}`,
        summary: stripHtmlPreview(ogDesc, 140),
        shownotes: ogDesc,
      },
    };
  }
  throw new Error('公开页面未包含可播放的音频直链');
}

async function fetchPublicXyzPodcast(hexId) {
  const res = await fetch(`${XYZ_WEB_BASE}/podcast/${hexId}`, {
    headers: { 'User-Agent': FEED_UA, 'Accept-Language': 'zh-CN,zh;q=0.9' },
    signal: AbortSignal.timeout(12000),
  });
  if (!res.ok) throw new Error(`获取公开播客页面失败 (HTTP ${res.status})`);
  const nd = parseNextDataHtml(await res.text());
  const rawPod = nd?.props?.pageProps?.podcast;
  if (!rawPod) throw new Error('公开页面未包含播客元数据');
  const title = String(rawPod.title || '未命名播客');
  const color = String(rawPod.color?.original || rawPod.color?.dark || colorForString(title));
  const cover = ensureHttps(
    rawPod.image?.middlePicUrl || rawPod.image?.smallPicUrl || rawPod.image?.picUrl || ''
  );

  let upgradedFeedUrl = '';
  let upgradedItunesId = '';
  try {
    const hits = await searchItunesPodcasts(title, 3, 'CN');
    const exact = hits.find((h) => h.title.trim() === title.trim() && h.feedUrl);
    if (exact) {
      upgradedFeedUrl = exact.feedUrl;
      upgradedItunesId = exact.itunesId;
    }
  } catch { /* optional */ }

  const podcast = {
    pid: upgradedItunesId ? `itunes:${upgradedItunesId}` : `xyz:${hexId}`,
    itunesId: upgradedItunesId,
    feedUrl: upgradedFeedUrl,
    title,
    author: String(
      rawPod.author ||
        (Array.isArray(rawPod.podcasters)
          ? rawPod.podcasters.map((u) => u?.nickname).filter(Boolean).join(' / ')
          : '')
    ),
    brief: stripHtmlPreview(String(rawPod.brief || rawPod.description || ''), 100),
    description: String(rawPod.description || rawPod.brief || ''),
    cover,
    color,
    episodeCount: Number(rawPod.episodeCount || 0),
    latestPubDate: toCnDate(String(rawPod.latestEpisodePubDate || '')),
  };

  if (upgradedFeedUrl) {
    try {
      return await loadPodcastFeed(defaultStateDir, podcast, false, 'CN');
    } catch { /* fallback */ }
  }

  const episodes = (Array.isArray(rawPod.episodes) ? rawPod.episodes : [])
    .map((e) => normalizeXyzPublicEpisode(e, podcast))
    .filter((e) => e && e.audioUrl);
  return { podcast, episodes };
}

// ---------------------------------------------------------------------------
// Apple Podcasts / iTunes Public Directory Search, Suggest & Genre Top Charts
// ---------------------------------------------------------------------------

function normalizeItunesPodcast(row) {
  if (!row || (!row.collectionId && !row.feedUrl)) return null;
  const itunesId = row.collectionId ? String(row.collectionId) : '';
  const feedUrl = String(row.feedUrl || '').trim();
  const title = String(row.collectionName || row.trackName || '未命名播客');
  return {
    pid: itunesId ? `itunes:${itunesId}` : `rss:${sha1Short(feedUrl)}`,
    itunesId,
    feedUrl,
    title,
    author: String(row.artistName || ''),
    brief: `${row.primaryGenreName ? `${row.primaryGenreName} · ` : ''}共 ${Number(row.trackCount || 0)} 集`,
    description: '',
    cover: ensureHttps(row.artworkUrl600 || row.artworkUrl100 || ''),
    category: String(row.primaryGenreName || ''),
    color: colorForString(title),
    episodeCount: Number(row.trackCount || 0),
    latestPubDate: toCnDate(String(row.releaseDate || '')),
  };
}

async function searchItunesPodcasts(keyword, limit = 20, country = 'CN') {
  const cc = normalizeCountry(country);
  const url = `${ITUNES_BASE}/search?media=podcast&entity=podcast&country=${cc}&limit=${limit}&term=${encodeURIComponent(keyword)}`;
  const res = await fetch(url, {
    headers: { 'User-Agent': FEED_UA, Accept: 'application/json' },
    signal: AbortSignal.timeout(8000),
  });
  if (!res.ok) throw new Error(`播客目录搜索失败 (HTTP ${res.status})`);
  const json = await res.json();
  return (Array.isArray(json?.results) ? json.results : [])
    .map(normalizeItunesPodcast)
    .filter(Boolean);
}

async function searchItunesEpisodes(keyword, limit = 20, country = 'CN') {
  const cc = normalizeCountry(country);
  const url = `${ITUNES_BASE}/search?media=podcast&entity=podcastEpisode&country=${cc}&limit=${limit}&term=${encodeURIComponent(keyword)}`;
  const res = await fetch(url, {
    headers: { 'User-Agent': FEED_UA, Accept: 'application/json' },
    signal: AbortSignal.timeout(8000),
  });
  if (!res.ok) return [];
  const json = await res.json();
  return (Array.isArray(json?.results) ? json.results : [])
    .filter((r) => r.episodeUrl)
    .map((r) => {
      const itunesId = r.collectionId ? String(r.collectionId) : '';
      const pid = itunesId ? `itunes:${itunesId}` : '';
      const podTitle = String(r.collectionName || '');
      const shownotes = String(r.description || r.shortDescription || '');
      const pubRaw = String(r.releaseDate || '');
      return {
        eid: `ep:${sha1Short(`${pid}:${r.episodeGuid || r.trackId}`)}`,
        pid,
        feedUrl: String(r.feedUrl || ''),
        title: String(r.trackName || '未命名单集'),
        podcastTitle: podTitle,
        podcastColor: colorForString(podTitle),
        category: String(r.genres?.[0]?.name || ''),
        author: String(r.artistName || ''),
        duration: Math.max(0, Math.round(Number(r.trackTimeMillis || 0) / 1000)),
        pubDate: toCnDate(pubRaw),
        pubMs: Number.isFinite(Date.parse(pubRaw)) ? Date.parse(pubRaw) : 0,
        cover: ensureHttps(r.artworkUrl600 || r.artworkUrl160 || ''),
        audioUrl: ensureHttps(r.episodeUrl),
        shareUrl: String(r.trackViewUrl || ''),
        summary: stripHtmlPreview(shownotes, 140),
        shownotes,
      };
    });
}

async function fetchItunesTopPodcasts(genreId = '', limit = 18, country = 'CN') {
  const cc = normalizeCountry(country);
  const ccLower = cc.toLowerCase();
  const genrePart = genreId && genreId !== 'all' ? `/genre=${encodeURIComponent(genreId)}` : '';
  const rssUrl = `${ITUNES_BASE}/${ccLower}/rss/toppodcasts/limit=${limit}${genrePart}/json`;
  const res = await fetch(rssUrl, {
    headers: { 'User-Agent': FEED_UA, Accept: 'application/json' },
    signal: AbortSignal.timeout(8000),
  });
  if (!res.ok) throw new Error(`拉取播客榜单失败 (HTTP ${res.status})`);
  const json = await res.json();
  const entries = Array.isArray(json?.feed?.entry) ? json.feed.entry : [];
  const ids = entries.map((e) => e?.id?.attributes?.['im:id']).filter(Boolean);
  const summaryById = new Map();
  for (const e of entries) {
    const id = String(e?.id?.attributes?.['im:id'] || '');
    const sum = String(e?.summary?.label || '').trim();
    if (id && sum) summaryById.set(id, sum);
  }
  if (!ids.length) return [];

  const lookupRes = await fetch(`${ITUNES_BASE}/lookup?id=${ids.join(',')}&country=${cc}`, {
    headers: { 'User-Agent': FEED_UA, Accept: 'application/json' },
    signal: AbortSignal.timeout(8000),
  });
  if (lookupRes.ok) {
    const ljson = await lookupRes.json();
    const byId = new Map();
    for (const r of Array.isArray(ljson?.results) ? ljson.results : []) {
      const norm = normalizeItunesPodcast(r);
      if (norm && norm.itunesId) {
        const desc = summaryById.get(norm.itunesId) || '';
        if (desc) {
          norm.description = desc;
          norm.brief = stripHtmlPreview(desc, 96);
        }
        byId.set(norm.itunesId, norm);
      }
    }
    const ordered = ids.map((id) => byId.get(String(id))).filter(Boolean);
    if (ordered.length) return ordered;
  }

  return entries.map((e) => {
    const id = String(e?.id?.attributes?.['im:id'] || '');
    const title = String(e?.['im:name']?.label || '未命名播客');
    const imgs = Array.isArray(e?.['im:image']) ? e['im:image'] : [];
    const cover = ensureHttps(imgs[imgs.length - 1]?.label || '');
    const desc = String(e?.summary?.label || '');
    return {
      pid: `itunes:${id}`,
      itunesId: id,
      feedUrl: '',
      title,
      author: String(e?.['im:artist']?.label || ''),
      brief: stripHtmlPreview(desc, 96),
      description: desc,
      cover,
      category: String(e?.category?.attributes?.label || ''),
      color: colorForString(title),
      episodeCount: 0,
      latestPubDate: '',
    };
  });
}

async function mapConcurrent(items, limit, workerFn) {
  const results = new Array(items.length);
  let cursor = 0;
  const runners = Array.from({ length: Math.min(limit, items.length) }, async () => {
    while (cursor < items.length) {
      const idx = cursor++;
      try {
        results[idx] = { status: 'fulfilled', value: await workerFn(items[idx], idx) };
      } catch (reason) {
        results[idx] = { status: 'rejected', reason };
      }
    }
  });
  await Promise.all(runners);
  return results;
}

// ---------------------------------------------------------------------------
// SQLite-Backed Domain Queries & Mutations
// ---------------------------------------------------------------------------

function querySubscriptionsDb(db, sortBy = 'latestEpisodePubDate') {
  if (!db) return [];
  const orderSql =
    sortBy === 'subscribedAt'
      ? 'subscribed_at DESC, latest_pub_date DESC'
      : sortBy === 'starred'
        ? 'starred DESC, latest_pub_date DESC, subscribed_at DESC'
        : 'latest_pub_date DESC, subscribed_at DESC';
  return db
    .prepare(`SELECT * FROM podcasts WHERE subscribed = 1 ORDER BY ${orderSql}`)
    .all()
    .map((r) => rowToPodcast(r))
    .filter(Boolean);
}

function queryInboxDb(db, limit = 120) {
  if (!db) return [];
  return db
    .prepare(
      `SELECT ${EPISODE_LIST_COLS_SQL}
       FROM episodes e
       JOIN podcasts p ON p.pid = e.pid
       WHERE p.subscribed = 1
       ORDER BY e.pub_ms DESC, e.pub_date DESC
       LIMIT ?`
    )
    .all(limit)
    .map((r) => rowToEpisode(r, false))
    .filter(Boolean);
}

function computeListeningStatsDb(db) {
  if (!db) {
    return {
      stats: { totalPlayedSeconds: 0, lastThirtyDaySeconds: 0, lastSevenDaySeconds: 0, subscriptionCount: 0 },
      mileage: { total: [], thirtyDays: [], sevenDays: [] },
    };
  }
  const d30 = dateOffsetCn(30);
  const d7 = dateOffsetCn(7);
  const subCount = db.prepare('SELECT COUNT(*) AS c FROM podcasts WHERE subscribed = 1').get()?.c ?? 0;
  const sums =
    db
      .prepare(
        `SELECT COALESCE(SUM(seconds), 0) AS tot,
                COALESCE(SUM(CASE WHEN day >= ? THEN seconds ELSE 0 END), 0) AS s30,
                COALESCE(SUM(CASE WHEN day >= ? THEN seconds ELSE 0 END), 0) AS s7
         FROM listening_daily`
      )
      .get(d30, d7) || {};

  const rankFor = (minDay = '') => {
    const rows = minDay
      ? db
          .prepare(
            `SELECT l.pid AS lpid, SUM(l.seconds) AS played, p.*
             FROM listening_daily l
             LEFT JOIN podcasts p ON p.pid = l.pid
             WHERE l.day >= ?
             GROUP BY l.pid
             HAVING played > 0
             ORDER BY played DESC
             LIMIT 24`
          )
          .all(minDay)
      : db
          .prepare(
            `SELECT l.pid AS lpid, SUM(l.seconds) AS played, p.*
             FROM listening_daily l
             LEFT JOIN podcasts p ON p.pid = l.pid
             GROUP BY l.pid
             HAVING played > 0
             ORDER BY played DESC
             LIMIT 24`
          )
          .all();
    return rows.map((r) =>
      r.pid
        ? rowToPodcast(r, { playedSeconds: Number(r.played || 0) })
        : {
            pid: r.lpid,
            title: r.lpid,
            author: '',
            cover: '',
            color: colorForString(r.lpid),
            subscribed: false,
            starred: false,
            playedSeconds: Number(r.played || 0),
          }
    );
  };

  return {
    stats: {
      totalPlayedSeconds: Number(sums.tot || 0),
      lastThirtyDaySeconds: Number(sums.s30 || 0),
      lastSevenDaySeconds: Number(sums.s7 || 0),
      subscriptionCount: Number(subCount || 0),
    },
    mileage: {
      total: rankFor(''),
      thirtyDays: rankFor(d30),
      sevenDays: rankFor(d7),
    },
  };
}

function listAllBookmarksDb(db) {
  if (!db) return [];
  const rows = db
    .prepare(
      `SELECT b.id AS bm_id, b.eid AS bm_eid, b.sec AS bm_sec, b.label AS bm_label,
              b.created_at AS bm_created_at, ${EPISODE_LIST_COLS_SQL}
       FROM bookmarks b
       LEFT JOIN episodes e ON e.eid = b.eid
       ORDER BY b.created_at DESC, b.sec ASC`
    )
    .all();
  return rows.map((r) => ({
    id: r.bm_id,
    eid: r.bm_eid,
    sec: Number(r.bm_sec || 0),
    time: formatClockSec(r.bm_sec || 0),
    label: r.bm_label || '',
    createdAt: Number(r.bm_created_at || 0),
    episode: r.eid
      ? rowToEpisode(r, false)
      : { eid: r.bm_eid, title: r.bm_eid, podcastTitle: '' },
  }));
}

function listDownloadsDb(db) {
  if (!db) return [];
  const rows = db
    .prepare(
      `SELECT ${EPISODE_LIST_COLS_SQL}
       FROM episodes e
       WHERE e.local_file != ''
       ORDER BY e.downloaded_at DESC, e.updated_at DESC`
    )
    .all();
  const out = [];
  const clearStmt = db.prepare("UPDATE episodes SET local_file = '', downloaded_at = 0 WHERE eid = ?");
  for (const r of rows) {
    try {
      const st = fs.statSync(r.local_file);
      if (st.size > 0) {
        out.push(rowToEpisode({ ...r, bytes: st.size }, false));
      } else {
        clearStmt.run(r.eid);
      }
    } catch {
      clearStmt.run(r.eid);
    }
  }
  return out;
}

async function refreshSubscriptionsInbox(stateDir, force = false) {
  const db = getDb(stateDir);
  if (!db) return [];
  const subs = querySubscriptionsDb(db, 'latestEpisodePubDate');
  if (!subs.length) return [];
  const staleSubs = force
    ? subs
    : subs.filter((s) => Date.now() - Number(s.fetchedAt || 0) >= FEED_TTL_MS);
  if (staleSubs.length > 0) {
    await mapConcurrent(staleSubs.slice(0, 30), 6, (sub) =>
      loadPodcastFeed(stateDir, sub, force, 'CN')
    );
  }
  return queryInboxDb(db, 120);
}

async function fetchHomeBundle(stateDir, opts = {}) {
  const db = getDb(stateDir);
  const subSortBy = opts.subSortBy || 'latestEpisodePubDate';
  const force = Boolean(opts.force);
  const country = normalizeCountry(opts.country);
  const categories = country === 'US' ? CATEGORIES_US : CATEGORIES_CN;
  const searchPresets = country === 'US' ? SEARCH_PRESETS_US : SEARCH_PRESETS_CN;
  const cacheKey = `discover:${country}`;

  const inboxPromise = refreshSubscriptionsInbox(stateDir, force);

  const discoverPromise = (async () => {
    const cachedDisc = !force ? readDirectoryCache(db, cacheKey, DIR_TTL_MS) : null;
    if (cachedDisc && Array.isArray(cachedDisc.podcasts) && cachedDisc.podcasts.length) {
      return cachedDisc;
    }
    let topPods = [];
    let techPods = [];
    let cultPods = [];
    const [topR, techR, cultR] = await Promise.allSettled([
      fetchItunesTopPodcasts('', 18, country),
      fetchItunesTopPodcasts('1318', 8, country),
      fetchItunesTopPodcasts('1324', 8, country),
    ]);
    if (topR.status === 'fulfilled') topPods = topR.value;
    if (techR.status === 'fulfilled') techPods = techR.value;
    if (cultR.status === 'fulfilled') cultPods = cultR.value;
    if (!topPods.length && country === 'CN') topPods = [...SEED_PODCASTS];

    if (db) {
      egafDb.withTransaction(db, () => {
        for (const p of [...topPods, ...techPods, ...cultPods]) {
          if (p?.pid) dbUpsertPodcast(db, p, false);
        }
      });
    }

    const samplePods = [];
    const seenPid = new Set();
    const seeds = country === 'CN' ? SEED_PODCASTS : [];
    for (const p of [...topPods.slice(0, 6), ...techPods.slice(0, 3), ...cultPods.slice(0, 3), ...seeds]) {
      if (p && p.pid && !seenPid.has(p.pid)) {
        seenPid.add(p.pid);
        samplePods.push(p);
      }
      if (samplePods.length >= 9) break;
    }

    const feedSettled = await mapConcurrent(samplePods, 5, (p) =>
      loadPodcastFeed(stateDir, p, false, country)
    );
    const hotEps = [];
    const techEps = [];
    const cultEps = [];
    for (let i = 0; i < feedSettled.length; i++) {
      const r = feedSettled[i];
      if (r.status !== 'fulfilled' || !r.value?.episodes?.length) continue;
      const pod = samplePods[i];
      for (const rawEp of r.value.episodes.slice(0, 3)) {
        const ep = { ...rawEp, shownotes: '' };
        if (!ep.pickComment) ep.pickComment = ep.summary || pod.brief || '';
        hotEps.push(ep);
        if (
          pod.category?.includes('科技') ||
          pod.category?.toLowerCase().includes('tech') ||
          techPods.some((t) => t.pid === pod.pid)
        ) {
          techEps.push(ep);
        } else {
          cultEps.push(ep);
        }
      }
    }
    hotEps.sort((a, b) => (b.pubMs || 0) - (a.pubMs || 0));
    const bundle = {
      fetchedAt: Date.now(),
      country,
      podcasts: topPods,
      techPodcasts: techPods.slice(0, 6),
      hotEpisodes: hotEps.slice(0, 24),
      trendingEpisodes: (techEps.length ? techEps : hotEps.slice().reverse()).slice(0, 20),
      newStarEpisodes: (cultEps.length ? cultEps : hotEps.slice(3)).slice(0, 20),
    };
    writeDirectoryCache(db, cacheKey, bundle);
    return bundle;
  })();

  const [inbox, disc] = await Promise.all([inboxPromise, discoverPromise]);
  const { stats, mileage } = computeListeningStatsDb(db);
  const sortedSubs = querySubscriptionsDb(db, subSortBy);
  const decEps = (arr) => (arr || []).map((e) => decorateEpisodeDb(db, e, true)).filter(Boolean);
  const hotList = decEps(disc.hotEpisodes);
  const trendList = decEps(disc.trendingEpisodes);
  const starList = decEps(disc.newStarEpisodes);
  const discPods = (disc.podcasts || []).map((p) => decoratePodcastDb(db, p)).filter(Boolean);
  const techPods = (disc.techPodcasts || []).map((p) => decoratePodcastDb(db, p)).filter(Boolean);
  const favorites = db
    ? db
        .prepare(
          `SELECT ${EPISODE_LIST_COLS_SQL} FROM episodes e
           WHERE e.favorited = 1 ORDER BY e.favorited_at DESC, e.updated_at DESC LIMIT 200`
        )
        .all()
        .map((r) => rowToEpisode(r, false))
    : [];
  const history = db
    ? db
        .prepare(
          `SELECT ${EPISODE_LIST_COLS_SQL} FROM episodes e
           WHERE e.is_played = 1 OR e.last_played_at > 0 OR e.progress_sec > 5
           ORDER BY e.last_played_at DESC, e.updated_at DESC LIMIT 200`
        )
        .all()
        .map((r) => rowToEpisode(r, false))
    : [];

  return {
    country,
    stats,
    mileage,
    categories,
    searchPresets,
    inbox,
    discover: {
      episodes: hotList.length ? hotList : inbox.slice(0, 15),
      podcasts: discPods,
      techPodcasts: techPods,
      editorPicks: (hotList.length ? hotList : inbox).slice(0, 6),
    },
    charts: {
      hot: hotList,
      trending: trendList.length ? trendList : hotList,
      newStar: starList.length ? starList : hotList,
    },
    subscriptions: sortedSubs,
    favorites,
    history,
    allBookmarks: listAllBookmarksDb(db),
    downloads: listDownloadsDb(db),
  };
}

async function fetchCategoryContent(stateDir, categoryId, tab = 'HOT', country = 'CN') {
  const db = getDb(stateDir);
  const cid = String(categoryId || '').trim() || 'all';
  const cc = normalizeCountry(country);
  const normTab = String(tab || 'HOT').toUpperCase();
  const cacheKey = `category:${cc}:${cid}:${normTab}`;

  const cached = readDirectoryCache(db, cacheKey, DIR_TTL_MS);
  if (cached && Array.isArray(cached.podcasts) && cached.podcasts.length) {
    return {
      categoryId: cid,
      tab: normTab,
      podcasts: cached.podcasts.map((p) => decoratePodcastDb(db, p)).filter(Boolean),
      episodes: (cached.episodes || []).map((e) => decorateEpisodeDb(db, e, true)).filter(Boolean),
    };
  }

  const pods = await fetchItunesTopPodcasts(cid === 'all' ? '' : cid, 18, cc);
  if (db) {
    egafDb.withTransaction(db, () => {
      for (const p of pods) dbUpsertPodcast(db, p, false);
    });
  }
  const sample = pods.slice(0, 5);
  const settled = await mapConcurrent(sample, 5, (p) => loadPodcastFeed(stateDir, p, false, cc));
  const eps = [];
  for (const r of settled) {
    if (r.status === 'fulfilled' && r.value?.episodes) {
      for (const e of r.value.episodes.slice(0, 3)) {
        eps.push({ ...e, shownotes: '' });
      }
    }
  }
  eps.sort((a, b) => (b.pubMs || 0) - (a.pubMs || 0));
  const result = {
    categoryId: cid,
    tab: normTab,
    podcasts: normTab === 'ALL' ? pods.slice().reverse() : pods,
    episodes: normTab === 'RECOMMEND' ? eps.slice().reverse() : eps,
  };
  writeDirectoryCache(db, cacheKey, result);
  return {
    ...result,
    podcasts: result.podcasts.map((p) => decoratePodcastDb(db, p)).filter(Boolean),
    episodes: result.episodes.map((e) => decorateEpisodeDb(db, e, true)).filter(Boolean),
  };
}

async function toggleSubscription(stateDir, payload) {
  const db = getDb(stateDir);
  const pod = payload?.podcast || payload || {};
  const pid = String(payload?.pid || pod?.pid || '').trim();
  const subscribe = Boolean(payload?.subscribe);
  if (!pid) throw new Error('缺少播客 ID');

  if (!subscribe) {
    if (db) {
      db.prepare('UPDATE podcasts SET subscribed = 0, starred = 0, subscribed_at = 0, updated_at = ? WHERE pid = ?').run(
        Date.now(),
        pid
      );
    }
    return {
      ok: true,
      pid,
      subscribed: false,
      podcast: decoratePodcastDb(db, { ...pod, pid, subscribed: false, starred: false }),
      episodes: [],
    };
  }

  let enriched = {
    ...pod,
    pid,
    itunesId: pod.itunesId || (pid.startsWith('itunes:') ? pid.slice(7) : ''),
    subscribed: true,
    subscribedAt: Date.now(),
  };
  if (db) dbUpsertPodcast(db, enriched, true);

  let warmEps = [];
  try {
    const loaded = await loadPodcastFeed(stateDir, enriched, false, 'CN');
    enriched = { ...enriched, ...loaded.podcast, pid, subscribed: true };
    if (db) dbUpsertPodcast(db, enriched, true);
    warmEps = (loaded.episodes || []).slice(0, 12);
  } catch { /* keep immediate local subscription even if offline */ }

  const savedRow = db ? db.prepare('SELECT * FROM podcasts WHERE pid = ?').get(pid) : null;
  return {
    ok: true,
    pid,
    subscribed: true,
    podcast: savedRow ? rowToPodcast(savedRow) : enriched,
    episodes: warmEps,
  };
}

function toggleSubscriptionStar(stateDir, pid, starred) {
  const db = getDb(stateDir);
  if (db) {
    db.prepare('UPDATE podcasts SET starred = ?, updated_at = ? WHERE pid = ?').run(
      starred ? 1 : 0,
      Date.now(),
      String(pid)
    );
  }
  const row = db ? db.prepare('SELECT * FROM podcasts WHERE pid = ?').get(String(pid)) : null;
  return { ok: true, pid, starred: Boolean(starred), podcast: row ? rowToPodcast(row) : null };
}

async function resolveAndAddUrl(stateDir, rawInput) {
  const db = getDb(stateDir);
  const input = String(rawInput || '').trim();
  if (!input) throw new Error('请输入有效的 RSS 链接或公开单集链接');

  const xyzEp = input.match(/xiaoyuzhoufm\.com\/episode\/([0-9a-f]{24})/i);
  if (xyzEp) {
    const { episode } = await fetchPublicXyzEpisode(xyzEp[1].toLowerCase());
    if (db) dbUpsertEpisode(db, episode);
    return { kind: 'episode', episode: decorateEpisodeDb(db, episode, false) };
  }

  const xyzPod = input.match(/xiaoyuzhoufm\.com\/podcast\/([0-9a-f]{24})/i);
  if (xyzPod) {
    const { podcast, episodes } = await fetchPublicXyzPodcast(xyzPod[1].toLowerCase());
    if (db) persistFeedToSqlite(db, podcast, episodes);
    const subRes = await toggleSubscription(stateDir, { pid: podcast.pid, podcast, subscribe: true });
    return {
      kind: 'podcast',
      podcast: subRes.podcast,
      episodes: episodes.map((e) => decorateEpisodeDb(db, e, true)),
    };
  }

  const applePod = input.match(/podcasts\.apple\.com\/[^?#]*\/id(\d{6,14})/i);
  if (applePod) {
    const itunesId = applePod[1];
    const { podcast, episodes } = await fetchItunesEpisodesFallback(itunesId, { pid: `itunes:${itunesId}` });
    if (db) persistFeedToSqlite(db, podcast, episodes);
    const subRes = await toggleSubscription(stateDir, { pid: podcast.pid, podcast, subscribe: true });
    return {
      kind: 'podcast',
      podcast: subRes.podcast,
      episodes: episodes.map((e) => decorateEpisodeDb(db, e, true)),
    };
  }

  if (/^[0-9a-f]{24}$/i.test(input)) {
    try {
      const { episode } = await fetchPublicXyzEpisode(input.toLowerCase());
      if (db) dbUpsertEpisode(db, episode);
      return { kind: 'episode', episode: decorateEpisodeDb(db, episode, false) };
    } catch {
      const { podcast, episodes } = await fetchPublicXyzPodcast(input.toLowerCase());
      if (db) persistFeedToSqlite(db, podcast, episodes);
      const subRes = await toggleSubscription(stateDir, { pid: podcast.pid, podcast, subscribe: true });
      return {
        kind: 'podcast',
        podcast: subRes.podcast,
        episodes: episodes.map((e) => decorateEpisodeDb(db, e, true)),
      };
    }
  }

  if (/\.(mp3|m4a|aac|ogg|opus|wav)(\?|$)/i.test(input) && /^https?:\/\//i.test(input)) {
    const title = decodeURIComponent(path.basename(new URL(input).pathname));
    const ep = {
      eid: `url:${sha1Short(input)}`,
      pid: '',
      title,
      podcastTitle: '直链音频',
      podcastColor: '#2563EB',
      duration: 0,
      pubDate: todayCnDate(),
      cover: '',
      audioUrl: ensureHttps(input),
      summary: input,
      shownotes: input,
    };
    if (db) dbUpsertEpisode(db, ep);
    return { kind: 'episode', episode: decorateEpisodeDb(db, ep, false) };
  }

  const url = /^https?:\/\//i.test(input) ? input : `https://${input}`;
  const { podcast, episodes } = await loadPodcastFeed(stateDir, { feedUrl: url }, true);
  const subRes = await toggleSubscription(stateDir, { pid: podcast.pid, podcast, subscribe: true });
  return {
    kind: 'podcast',
    podcast: subRes.podcast,
    episodes: episodes.map((e) => decorateEpisodeDb(db, e, true)),
  };
}

async function importOpmlFile(stateDir, filePath) {
  const expanded = String(filePath || '').startsWith('~/')
    ? path.join(os.homedir(), String(filePath).slice(2))
    : path.resolve(String(filePath || ''));
  if (!fs.existsSync(expanded)) throw new Error(`找不到 OPML 文件: ${expanded}`);
  const xml = fs.readFileSync(expanded, 'utf8');
  const outlineRe = /<outline\s+([^>]+?)\/?>/gi;
  const feeds = [];
  let m;
  while ((m = outlineRe.exec(xml)) !== null) {
    const attrs = m[1];
    const urlM = /\bxmlUrl\s*=\s*["']([^"']+)["']/i.exec(attrs);
    if (!urlM || !urlM[1]) continue;
    const titleM = /\b(?:title|text)\s*=\s*["']([^"']+)["']/i.exec(attrs);
    feeds.push({
      feedUrl: decodeXmlEntities(urlM[1]).trim(),
      title: titleM ? decodeXmlEntities(titleM[1]).trim() : '导入播客',
    });
  }
  if (!feeds.length) throw new Error('该 OPML 文件中未找到包含 xmlUrl 的播客 RSS 源');

  const db = getDb(stateDir);
  let added = 0;
  if (db) {
    const existingUrls = new Set(
      db.prepare('SELECT feed_url FROM podcasts WHERE subscribed = 1 AND feed_url != ""').all().map((r) => r.feed_url)
    );
    const now = Date.now();
    egafDb.withTransaction(db, () => {
      for (const f of feeds) {
        if (existingUrls.has(f.feedUrl)) continue;
        existingUrls.add(f.feedUrl);
        dbUpsertPodcast(
          db,
          {
            pid: `rss:${sha1Short(f.feedUrl)}`,
            feedUrl: f.feedUrl,
            title: f.title,
            brief: f.feedUrl,
            color: colorForString(f.title),
            subscribed: true,
            starred: false,
            subscribedAt: now - added * 100,
          },
          true
        );
        added++;
      }
    });
  }
  await refreshSubscriptionsInbox(stateDir, false);
  const subs = querySubscriptionsDb(db, 'latestEpisodePubDate');
  return { ok: true, added, total: subs.length, subscriptions: subs };
}

function exportOpmlFile(stateDir, filePath) {
  const expanded = String(filePath || '').startsWith('~/')
    ? path.join(os.homedir(), String(filePath).slice(2))
    : path.resolve(String(filePath || ''));
  const db = getDb(stateDir);
  const subs = querySubscriptionsDb(db, 'latestEpisodePubDate');
  const esc = (s) =>
    String(s || '')
      .replace(/&/g, '&amp;')
      .replace(/"/g, '&quot;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;');
  const lines = [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<opml version="2.0">',
    '  <head>',
    '    <title>egaf-podcast Subscriptions</title>',
    `    <dateCreated>${new Date().toUTCString()}</dateCreated>`,
    '  </head>',
    '  <body>',
    '    <outline text="Podcasts" title="Podcasts">',
  ];
  let exported = 0;
  for (const sub of subs) {
    if (!sub.feedUrl) continue;
    lines.push(
      `      <outline type="rss" text="${esc(sub.title)}" title="${esc(sub.title)}" xmlUrl="${esc(sub.feedUrl)}"/>`
    );
    exported++;
  }
  lines.push('    </outline>', '  </body>', '</opml>', '');
  fs.mkdirSync(path.dirname(expanded), { recursive: true });
  fs.writeFileSync(expanded, lines.join('\n'), 'utf8');
  return { ok: true, file: expanded, count: exported };
}

async function fetchPodcastDetail(stateDir, payload) {
  const db = getDb(stateDir);
  const pid = String(payload?.pid || '').trim();
  const order = payload?.order === 'asc' ? 'asc' : 'desc';
  const filter = String(payload?.filter || '').trim().toLowerCase();
  const force = Boolean(payload?.force);
  const dbRow = db && pid ? db.prepare('SELECT * FROM podcasts WHERE pid = ?').get(pid) : null;
  const seed = SEED_PODCASTS.find((s) => s.pid === pid) || {};

  const meta = {
    ...seed,
    ...(dbRow ? rowToPodcast(dbRow) : {}),
    ...(payload?.podcast || {}),
    pid: pid || dbRow?.pid || '',
    feedUrl: payload?.feedUrl || dbRow?.feed_url || seed.feedUrl || '',
    itunesId:
      payload?.itunesId ||
      dbRow?.itunes_id ||
      seed.itunesId ||
      (pid.startsWith('itunes:') ? pid.slice(7) : ''),
  };

  const { podcast, episodes } = await loadPodcastFeed(stateDir, meta, force);
  const mergedPod = decoratePodcastDb(db, { ...meta, ...podcast, pid: meta.pid || podcast.pid });
  let list = episodes.map((e) => decorateEpisodeDb(db, { ...e, pid: mergedPod.pid }, true)).filter(Boolean);
  if (filter) {
    if (db) {
      const pat = `%${filter}%`;
      list = db
        .prepare(
          `SELECT ${EPISODE_LIST_COLS_SQL} FROM episodes e
           WHERE e.pid = ? AND (lower(e.title) LIKE ? OR lower(e.summary) LIKE ? OR lower(e.shownotes) LIKE ?)
           ORDER BY e.pub_ms DESC, e.pub_date DESC`
        )
        .all(mergedPod.pid, pat, pat, pat)
        .map((r) => rowToEpisode(r, false));
    } else {
      list = list.filter(
        (e) => e.title.toLowerCase().includes(filter) || (e.summary && e.summary.toLowerCase().includes(filter))
      );
    }
  }
  if (order === 'asc') list = list.slice().reverse();

  const related = db
    ? db
        .prepare(
          `SELECT * FROM podcasts
           WHERE pid != ?
           ORDER BY (CASE WHEN ? != '' AND category = ? THEN 0 ELSE 1 END),
                    subscribed DESC, episode_count DESC
           LIMIT 3`
        )
        .all(mergedPod.pid, mergedPod.category || '', mergedPod.category || '')
        .map((r) => rowToPodcast(r))
    : SEED_PODCASTS.filter((p) => p.pid !== mergedPod.pid).slice(0, 3);

  return { podcast: mergedPod, episodes: list, related, loadMoreKey: null };
}

function buildWaveformBins(durationSec, bookmarks = [], shownotes = '', binCount = 40) {
  const dur = Math.max(1, Number(durationSec || 1800));
  const bins = new Array(binCount).fill(0);
  for (let i = 0; i < binCount; i++) {
    bins[i] = 6 + ((i * 7 + 3) % 9) + Math.round(4 * Math.sin(i * 0.55));
  }
  const tsRe = /\b(\d{1,2}):([0-5]\d)(?::([0-5]\d))?\b/g;
  let m;
  while ((m = tsRe.exec(String(shownotes || ''))) !== null) {
    const sec =
      m[3] !== undefined
        ? Number(m[1]) * 3600 + Number(m[2]) * 60 + Number(m[3])
        : Number(m[1]) * 60 + Number(m[2]);
    if (sec >= 0 && sec <= dur) {
      const idx = Math.min(binCount - 1, Math.floor((sec / dur) * binCount));
      bins[idx] += 14;
    }
  }
  for (const bm of bookmarks) {
    const sec = Math.max(0, Number(bm?.sec || 0));
    const idx = Math.min(binCount - 1, Math.floor((sec / dur) * binCount));
    bins[idx] += 24;
  }
  return bins;
}

async function fetchEpisodeDetail(stateDir, payload) {
  const db = getDb(stateDir);
  const rawId = String(payload?.eid || payload || '').trim();
  if (!rawId) throw new Error('缺少单集标识');

  if (
    /xiaoyuzhoufm\.com\/episode\/([0-9a-f]{24})/i.test(rawId) ||
    /^xyz:([0-9a-f]{24})$/i.test(rawId) ||
    /^[0-9a-f]{24}$/i.test(rawId)
  ) {
    const eidCand = rawId.startsWith('xyz:') ? rawId : `xyz:${(rawId.match(/([0-9a-f]{24})/i)?.[1] || '').toLowerCase()}`;
    const cachedRow = db
      ? db.prepare(`SELECT ${EPISODE_LIST_COLS_SQL}, e.shownotes, e.chapters_json FROM episodes e WHERE e.eid = ?`).get(eidCand)
      : null;
    if (cachedRow?.audio_url && cachedRow?.shownotes) {
      const dec = rowToEpisode(cachedRow, true);
      const bms = db.prepare('SELECT sec, score, label FROM bookmarks WHERE eid = ? ORDER BY sec ASC').all(dec.eid);
      return { episode: dec, bookmarks: bms, waveformBins: buildWaveformBins(dec.duration, bms, dec.shownotes) };
    }
    const hex = (rawId.match(/([0-9a-f]{24})/i)?.[1] || '').toLowerCase();
    const { episode } = await fetchPublicXyzEpisode(hex);
    if (db) dbUpsertEpisode(db, episode);
    const dec = decorateEpisodeDb(db, episode, false);
    const bms = db ? db.prepare('SELECT sec, score, label FROM bookmarks WHERE eid = ? ORDER BY sec ASC').all(dec.eid) : [];
    return { episode: dec, bookmarks: bms, waveformBins: buildWaveformBins(dec.duration, bms, dec.shownotes) };
  }

  let dbRow = db
    ? db.prepare(`SELECT ${EPISODE_LIST_COLS_SQL}, e.shownotes, e.chapters_json FROM episodes e WHERE e.eid = ?`).get(rawId)
    : null;
  let found = dbRow ? rowToEpisode(dbRow, true) : payload?.episode?.eid ? payload.episode : null;

  if ((!found || !found.shownotes) && (payload?.pid || payload?.feedUrl || found?.pid || found?.feedUrl)) {
    try {
      await loadPodcastFeed(
        stateDir,
        { pid: payload?.pid || found?.pid || '', feedUrl: payload?.feedUrl || found?.feedUrl || '' },
        false
      );
      dbRow = db
        ? db.prepare(`SELECT ${EPISODE_LIST_COLS_SQL}, e.shownotes, e.chapters_json FROM episodes e WHERE e.eid = ?`).get(rawId)
        : null;
      if (dbRow) found = rowToEpisode(dbRow, true);
    } catch { /* ignore */ }
  }

  if (!found && /^https?:\/\//i.test(rawId)) {
    const resolved = await resolveAndAddUrl(stateDir, rawId);
    if (resolved.kind === 'episode') found = resolved.episode;
  }
  if (!found) throw new Error('未找到该单集的公开音频信息');

  if (found.chaptersUrl && !/\b\d{1,2}:[0-5]\d\b/.test(found.shownotes || '')) {
    try {
      const chRes = await fetch(found.chaptersUrl, {
        headers: { 'User-Agent': FEED_UA, Accept: 'application/json' },
        signal: AbortSignal.timeout(5000),
      });
      if (chRes.ok) {
        const chJson = await chRes.json();
        const chArr = Array.isArray(chJson?.chapters) ? chJson.chapters : [];
        const lines = chArr
          .filter((c) => c && typeof c.startTime === 'number' && c.title)
          .map((c) => `<li>[${formatClockSec(c.startTime)}] ${c.title}</li>`)
          .join('');
        if (lines) {
          found.shownotes = `<ul>${lines}</ul>\n${found.shownotes || ''}`;
          if (db) dbUpsertEpisode(db, found);
        }
      }
    } catch { /* optional */ }
  }

  if (db && payload?.episode?.eid) dbUpsertEpisode(db, { ...payload.episode, ...found });
  const dec = decorateEpisodeDb(db, found, false);
  const bms = db
    ? db.prepare('SELECT sec, score, label FROM bookmarks WHERE eid = ? ORDER BY sec ASC').all(dec.eid)
    : [];
  return {
    episode: dec,
    bookmarks: bms,
    waveformBins: buildWaveformBins(dec.duration, bms, dec.shownotes),
  };
}

function addBookmark(stateDir, payload) {
  const eid = String(payload?.eid || '').trim();
  if (!eid) throw new Error('缺少单集 ID');
  const db = getDb(stateDir);
  const cleanSec = Math.max(0, Math.round(Number(payload?.sec || 0)));
  const label = String(payload?.label || '').trim();
  if (db) {
    egafDb.withTransaction(db, () => {
      if (payload?.episode?.eid) dbUpsertEpisode(db, payload.episode);
      db.prepare('DELETE FROM bookmarks WHERE eid = ? AND ABS(sec - ?) <= 2').run(eid, cleanSec);
      db.prepare(
        'INSERT OR REPLACE INTO bookmarks (id, eid, pid, sec, label, score, created_at) VALUES (?, ?, ?, ?, ?, 25, ?)'
      ).run(`${eid}@${cleanSec}`, eid, String(payload?.episode?.pid || ''), cleanSec, label, Date.now());
    });
  }
  const bms = db ? db.prepare('SELECT sec, score, label FROM bookmarks WHERE eid = ? ORDER BY sec ASC').all(eid) : [];
  return { ok: true, eid, bookmarks: bms, allBookmarks: listAllBookmarksDb(db) };
}

function deleteBookmark(stateDir, eid, sec) {
  if (!eid) throw new Error('缺少单集 ID');
  const db = getDb(stateDir);
  const cleanSec = Math.round(Number(sec || 0));
  if (db) {
    db.prepare('DELETE FROM bookmarks WHERE eid = ? AND ABS(sec - ?) <= 2').run(String(eid), cleanSec);
  }
  const bms = db ? db.prepare('SELECT sec, score, label FROM bookmarks WHERE eid = ? ORDER BY sec ASC').all(String(eid)) : [];
  return { ok: true, eid, bookmarks: bms, allBookmarks: listAllBookmarksDb(db) };
}

async function searchAll(stateDir, keyword, opts = {}) {
  const db = getDb(stateDir);
  const kw = String(keyword || '').trim();
  const limit = Number(opts?.limit || 25);
  const country = normalizeCountry(opts?.country);
  if (!kw) return { podcasts: [], episodes: [] };

  const cacheKey = `search:${country}:${kw.toLowerCase()}:${limit}`;
  const cached = readDirectoryCache(db, cacheKey, 30 * 60 * 1000);
  if (cached && Array.isArray(cached.podcasts)) {
    return {
      podcasts: cached.podcasts.map((p) => decoratePodcastDb(db, p)).filter(Boolean),
      episodes: (cached.episodes || []).map((e) => decorateEpisodeDb(db, e, true)).filter(Boolean),
    };
  }

  const [podR, epR] = await Promise.allSettled([
    searchItunesPodcasts(kw, limit, country),
    searchItunesEpisodes(kw, limit, country),
  ]);
  const rawPods = podR.status === 'fulfilled' ? podR.value : [];
  const rawEps = epR.status === 'fulfilled' ? epR.value : [];
  if (db) {
    egafDb.withTransaction(db, () => {
      for (const p of rawPods) dbUpsertPodcast(db, p, false);
      const epStmt = db.prepare(UPSERT_EPISODE_SQL);
      for (const e of rawEps) dbUpsertEpisode(db, e, epStmt);
    });
  }
  const strippedEps = rawEps.map((e) => ({ ...e, shownotes: '' }));
  writeDirectoryCache(db, cacheKey, { podcasts: rawPods, episodes: strippedEps });
  return {
    podcasts: rawPods.map((p) => decoratePodcastDb(db, p)).filter(Boolean),
    episodes: strippedEps.map((e) => decorateEpisodeDb(db, e, true)).filter(Boolean),
  };
}

async function searchSuggest(stateDir, keyword, country = 'CN') {
  const db = getDb(stateDir);
  const kw = String(keyword || '').trim();
  if (!kw) return { podcasts: [] };
  const pods = await searchItunesPodcasts(kw, 5, country);
  return { podcasts: pods.map((p) => decoratePodcastDb(db, p)).filter(Boolean) };
}

function toggleFavorite(stateDir, episode, favorited) {
  const eid = String(episode?.eid || '').trim();
  if (!eid) throw new Error('缺少单集 ID');
  const db = getDb(stateDir);
  if (db) {
    const now = Date.now();
    egafDb.withTransaction(db, () => {
      if (episode?.title) dbUpsertEpisode(db, episode);
      db.prepare('UPDATE episodes SET favorited = ?, favorited_at = ?, updated_at = ? WHERE eid = ?').run(
        favorited ? 1 : 0,
        favorited ? now : 0,
        now,
        eid
      );
    });
  }
  return { ok: true, eid, favorited: Boolean(favorited) };
}

function markEpisodesFinished(stateDir, eids, finished = true) {
  const db = getDb(stateDir);
  const arr = Array.isArray(eids) ? eids : [eids];
  let count = 0;
  if (db) {
    const now = Date.now();
    const stmtFin = db.prepare(
      'UPDATE episodes SET is_finished = 1, is_played = 1, progress_sec = MAX(progress_sec, duration), updated_at = ? WHERE eid = ?'
    );
    const stmtUnfin = db.prepare(
      'UPDATE episodes SET is_finished = 0, progress_sec = 0, updated_at = ? WHERE eid = ?'
    );
    egafDb.withTransaction(db, () => {
      for (const rawEid of arr) {
        const eid = String(rawEid || '').trim();
        if (!eid) continue;
        if (finished) stmtFin.run(now, eid);
        else stmtUnfin.run(now, eid);
        count++;
      }
    });
  }
  return { ok: true, count, finished: Boolean(finished) };
}

function updateProgress(stateDir, payload) {
  const eid = String(payload?.eid || '').trim();
  if (!eid) return { ok: false };
  const db = getDb(stateDir);
  if (!db) return { ok: false };
  const pid = String(payload?.pid || payload?.episode?.pid || '').trim();
  const pos = Math.max(0, Math.round(Number(payload?.progress || 0)));
  const dur = Math.max(0, Math.round(Number(payload?.duration || payload?.episode?.duration || 0)));
  const markPlayed = Boolean(payload?.markPlayed);
  const now = Date.now();

  egafDb.withTransaction(db, () => {
    const prev = db.prepare('SELECT progress_sec, duration, is_finished FROM episodes WHERE eid = ?').get(eid);
    if (!prev && payload?.episode) {
      dbUpsertEpisode(db, { ...payload.episode, eid, pid });
    }
    const prevPos = prev ? Number(prev.progress_sec || 0) : 0;
    const delta = pos - prevPos;
    if (pid && delta > 0 && delta <= 180) {
      const day = todayCnDate();
      db.prepare(
        `INSERT INTO listening_daily (day, pid, seconds) VALUES (?, ?, ?)
         ON CONFLICT(day, pid) DO UPDATE SET seconds = listening_daily.seconds + excluded.seconds`
      ).run(day, pid, delta);
    }
    const effDur = dur || Number(prev?.duration || 0);
    const fin = Boolean(payload?.finished || prev?.is_finished || (effDur > 30 && pos >= effDur - 15)) ? 1 : 0;
    const played = markPlayed || pos > 5 || fin ? 1 : 0;
    db.prepare(
      `UPDATE episodes SET
         progress_sec = ?,
         duration = CASE WHEN ? > 0 THEN ? ELSE duration END,
         is_finished = ?,
         is_played = MAX(is_played, ?),
         last_played_at = CASE WHEN ? = 1 THEN ? ELSE last_played_at END,
         updated_at = ?
       WHERE eid = ?`
    ).run(pos, effDur, effDur, fin, played, played, now, now, eid);
  });
  return { ok: true };
}

// ---------------------------------------------------------------------------
// Resumable Local Episode Downloads (Persisted in `episodes` Table)
// ---------------------------------------------------------------------------

function resolveDownloadDir(_stateDir, explicitDir) {
  const expandHome = (raw) => {
    const d = String(raw).trim();
    return d.startsWith('~/') || d.startsWith('~\\')
      ? path.join(os.homedir(), d.slice(2))
      : path.resolve(d);
  };
  if (explicitDir && String(explicitDir).trim()) return expandHome(explicitDir);
  return path.join(os.homedir(), 'Music', 'Podcasts');
}

function sanitizeSegment(raw, fallback) {
  let s = String(raw || '')
    .replace(/[\x00-\x1f\\/:*?"<>|]+/g, '_')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, 96)
    .replace(/[. ]+$/g, '');
  if (/^(con|prn|aux|nul|com[1-9]|lpt[1-9])$/i.test(s)) s = `_${s}`;
  return s || fallback;
}

function downloadRecordForEid(stateDir, eid) {
  if (!eid) return null;
  const db = getDb(stateDir);
  if (!db) return null;
  const row = db.prepare('SELECT local_file FROM episodes WHERE eid = ?').get(String(eid));
  if (row?.local_file) {
    try {
      const sz = fs.statSync(row.local_file).size;
      if (sz > 0) return { file: row.local_file, bytes: sz };
    } catch { /* missing */ }
  }
  return null;
}

const activeDownloads = new Map();

function getDownloadStatus() {
  const items = [];
  for (const [eid, rec] of activeDownloads.entries()) {
    const pct =
      rec.totalBytes > 0 ? Math.min(100, Math.round((rec.bytes * 100) / rec.totalBytes)) : 0;
    items.push({
      eid,
      title: rec.title,
      bytes: rec.bytes,
      totalBytes: rec.totalBytes,
      percent: pct,
    });
  }
  return { active: items };
}

function cancelDownload(arg) {
  const eid = typeof arg === 'object' && arg ? String(arg.eid || '') : String(arg || '');
  const rec = activeDownloads.get(eid);
  if (!rec) return { ok: false, eid };
  try { rec.controller.abort(); } catch { /* ignore */ }
  activeDownloads.delete(eid);
  return { ok: true, eid };
}

async function resolvePlayableAudioUrl(stateDir, eid, fallbackAudioUrl = '') {
  const local = downloadRecordForEid(stateDir, eid)?.file || '';
  if (local) return { target: local, isLocal: true };
  if (fallbackAudioUrl && /^https?:\/\//i.test(fallbackAudioUrl)) {
    return { target: ensureHttps(fallbackAudioUrl), isLocal: false };
  }
  const det = await fetchEpisodeDetail(stateDir, { eid });
  if (det?.episode?.audioUrl) {
    return { target: ensureHttps(det.episode.audioUrl), isLocal: false };
  }
  throw new Error('该单集缺少公开音频直链');
}

async function downloadEpisode(stateDir, downloadDir, epMeta) {
  const eid = String(epMeta?.eid || '').trim();
  if (!eid) throw new Error('缺少单集 ID');
  const existing = downloadRecordForEid(stateDir, eid);
  if (existing) return { ok: true, eid, file: existing.file, bytes: existing.bytes, cached: true };

  const { target: audioUrl } = await resolvePlayableAudioUrl(stateDir, eid, epMeta?.audioUrl);
  const urlPath = (() => {
    try { return new URL(audioUrl).pathname; } catch { return ''; }
  })();
  const extMatch = urlPath.match(/\.(m4a|mp3|aac|ogg|opus|wav)$/i);
  const ext = extMatch ? extMatch[1].toLowerCase() : 'm4a';
  const podFolder = sanitizeSegment(epMeta.podcastTitle, 'Podcasts');
  const datePrefix = epMeta.pubDate ? `${epMeta.pubDate}_` : '';
  const baseName = `${datePrefix}${sanitizeSegment(epMeta.title, sha1Short(eid))}.${ext}`;
  const outDir = path.join(resolveDownloadDir(stateDir, downloadDir), podFolder);
  await fsp.mkdir(outDir, { recursive: true });
  const finalPath = path.join(outDir, baseName);
  const partPath = `${finalPath}.part`;

  let offset = 0;
  try { offset = fs.statSync(partPath).size; } catch { offset = 0; }
  const headers = { 'User-Agent': FEED_UA };
  if (offset > 0) headers.Range = `bytes=${offset}-`;

  const controller = new AbortController();
  const timeoutTimer = setTimeout(() => controller.abort(), 20 * 60 * 1000);
  if (typeof timeoutTimer.unref === 'function') timeoutTimer.unref();
  const tracker = { title: epMeta.title || eid, bytes: offset, totalBytes: 0, controller };
  activeDownloads.set(eid, tracker);

  try {
    const res = await fetch(audioUrl, { headers, redirect: 'follow', signal: controller.signal });
    if (!res.ok && res.status !== 206) throw new Error(`下载音频失败 (HTTP ${res.status})`);
    const appendMode = res.status === 206 && offset > 0;
    const cl = Number(res.headers.get('content-length') || 0);
    tracker.totalBytes = cl > 0 ? (appendMode ? offset + cl : cl) : 0;
    const ws = fs.createWriteStream(partPath, { flags: appendMode ? 'a' : 'w' });
    const reader = res.body.getReader();
    let bytes = appendMode ? offset : 0;
    tracker.bytes = bytes;
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        bytes += value.byteLength;
        tracker.bytes = bytes;
        if (!ws.write(Buffer.from(value))) {
          await new Promise((r) => ws.once('drain', r));
        }
      }
    } finally {
      ws.end();
    }
    await new Promise((resolve, reject) => ws.on('finish', resolve).on('error', reject));
    await fsp.rename(partPath, finalPath);

    const db = getDb(stateDir);
    if (db) {
      dbUpsertEpisode(db, {
        ...epMeta,
        eid,
        audioUrl,
        localFile: finalPath,
        bytes,
        downloadedAt: Date.now(),
      });
    }
    return { ok: true, eid, file: finalPath, bytes };
  } catch (err) {
    if (err?.name === 'AbortError') throw new Error('已取消下载（已保留断点缓存）');
    throw err;
  } finally {
    clearTimeout(timeoutTimer);
    activeDownloads.delete(eid);
  }
}

async function deleteDownloadedEpisode(stateDir, arg) {
  const eid = typeof arg === 'object' && arg ? String(arg.eid || '') : String(arg || '');
  const db = getDb(stateDir);
  const row = db ? db.prepare('SELECT local_file FROM episodes WHERE eid = ?').get(eid) : null;
  if (row?.local_file) {
    try { await fsp.rm(row.local_file, { force: true }); } catch { /* ignore */ }
  }
  if (db) {
    db.prepare("UPDATE episodes SET local_file = '', downloaded_at = 0, updated_at = ? WHERE eid = ?").run(
      Date.now(),
      eid
    );
  }
  return { ok: true, eid };
}

// ---------------------------------------------------------------------------
// Background `mpv` Daemon & IPC Podcast Controller
// ---------------------------------------------------------------------------

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function cleanEnvForMpv() {
  const env = { ...process.env };
  for (const k of ['HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy']) {
    delete env[k];
  }
  const bypass = 'xiaoyuzhoufm.com,.xiaoyuzhoufm.com,.xyzcdn.net,.ximalaya.com,.xmcdn.com,localhost,127.0.0.1';
  env.NO_PROXY = env.NO_PROXY ? `${bypass},${env.NO_PROXY}` : bypass;
  env.no_proxy = env.NO_PROXY;
  return env;
}

function connectMpv(sockPath, timeoutMs = 600) {
  return new Promise((resolve) => {
    const s = net.connect(sockPath);
    let done = false;
    const onConnect = () => {
      if (done) return;
      done = true;
      clearTimeout(t);
      s.removeListener('error', onError);
      resolve(s);
    };
    const onError = () => {
      if (done) return;
      done = true;
      clearTimeout(t);
      s.removeListener('connect', onConnect);
      s.destroy();
      resolve(null);
    };
    const t = setTimeout(() => {
      if (done) return;
      done = true;
      s.removeListener('connect', onConnect);
      s.removeListener('error', onError);
      s.destroy();
      resolve(null);
    }, timeoutMs);
    s.once('connect', onConnect);
    s.once('error', onError);
  });
}

function makeMpvClient(sock) {
  let buf = '';
  let seq = 0;
  let closed = false;
  const pending = new Map();
  sock.setEncoding('utf8');
  const failAll = (reason) => {
    if (closed) return;
    closed = true;
    for (const [, finish] of pending) finish({ __error: reason });
    pending.clear();
  };
  sock.on('error', (err) => failAll(err?.message || 'socket error'));
  sock.on('close', () => failAll('closed'));
  sock.on('data', (d) => {
    buf += d;
    let nl;
    while ((nl = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, nl);
      buf = buf.slice(nl + 1);
      let msg;
      try { msg = JSON.parse(line); } catch { continue; }
      if (msg.request_id && pending.has(msg.request_id)) {
        const resolve = pending.get(msg.request_id);
        pending.delete(msg.request_id);
        resolve(
          msg.error === 'success' || msg.error === undefined ? msg.data : { __error: msg.error }
        );
      }
    }
  });
  const send = (command, timeoutMs = 4000) =>
    new Promise((resolve) => {
      if (closed || sock.destroyed) {
        resolve({ __error: 'closed' });
        return;
      }
      const rid = ++seq;
      const tm = setTimeout(() => {
        pending.delete(rid);
        resolve({ __error: 'timeout' });
      }, timeoutMs);
      pending.set(rid, (val) => {
        clearTimeout(tm);
        resolve(val);
      });
      try {
        sock.write(JSON.stringify({ command, request_id: rid }) + '\n');
      } catch (err) {
        clearTimeout(tm);
        pending.delete(rid);
        resolve({ __error: err.message });
      }
    });
  const waitClosed = (timeoutMs = 1500) => {
    if (closed || sock.destroyed) return Promise.resolve(true);
    return new Promise((resolve) => {
      const done = (v) => {
        clearTimeout(tm);
        sock.off('close', onClose);
        resolve(v);
      };
      const onClose = () => done(true);
      const tm = setTimeout(() => done(false), timeoutMs);
      if (typeof tm.unref === 'function') tm.unref();
      sock.once('close', onClose);
    });
  };
  return {
    send,
    waitClosed,
    close: () => {
      failAll('closed');
      try { sock.destroy(); } catch { /* ignore */ }
    },
  };
}

function acquireLockDir(lockDir) {
  for (let retry = 0; retry < 2; retry++) {
    try {
      fs.mkdirSync(lockDir);
      return true;
    } catch (err) {
      if (err.code !== 'EEXIST') return false;
      try {
        if (Date.now() - fs.statSync(lockDir).mtimeMs > 15000) {
          fs.rmSync(lockDir, { recursive: true, force: true });
          continue;
        }
      } catch {
        continue;
      }
      return false;
    }
  }
  return false;
}

async function ensureMpv(stateDir, sockPath) {
  ensureStateDir(stateDir);
  let sock = await connectMpv(sockPath, 300);
  if (sock) return makeMpvClient(sock);

  const lockDir = path.join(stateDir, 'mpv.start.lock');
  const logFile = path.join(stateDir, 'mpv.log');
  const deadline = Date.now() + 9000;

  if (!acquireLockDir(lockDir)) {
    while (Date.now() < deadline) {
      await sleep(200);
      sock = await connectMpv(sockPath, 300);
      if (sock) return makeMpvClient(sock);
    }
    throw new Error('等待 mpv 播放器启动超时');
  }

  try {
    sock = await connectMpv(sockPath, 250);
    if (sock) return makeMpvClient(sock);
    if (process.platform !== 'win32' && fs.existsSync(sockPath)) {
      try { fs.unlinkSync(sockPath); } catch { /* ignore */ }
    }
    const outFd = fs.openSync(logFile, 'a');
    let spawnErr = null;
    let exitedCode = null;
    try {
      const child = spawn(
        mpvBinary,
        [
          '--idle=yes',
          '--no-video',
          '--force-window=no',
          '--audio-display=no',
          '--no-terminal',
          '--keep-open=no',
          `--input-ipc-server=${sockPath}`,
          '--volume=75',
        ],
        {
          detached: true,
          windowsHide: true,
          stdio: ['ignore', outFd, outFd],
          env: cleanEnvForMpv(),
        }
      );
      child.on('error', (e) => { spawnErr = e; });
      child.on('exit', (code) => { exitedCode = code ?? 1; });
      child.unref();
    } finally {
      try { fs.closeSync(outFd); } catch { /* ignore */ }
    }

    while (Date.now() < deadline) {
      if (spawnErr || exitedCode !== null) break;
      await sleep(220);
      sock = await connectMpv(sockPath, 300);
      if (sock) return makeMpvClient(sock);
    }
    if (spawnErr && spawnErr.code === 'ENOENT') {
      const hint =
        process.platform === 'darwin'
          ? 'macOS: brew install mpv'
          : process.platform === 'win32'
            ? 'Windows: winget install mpv 或 scoop install mpv'
            : 'Linux: sudo apt install mpv';
      throw new Error(`未检测到 mpv 播放器，请先安装 mpv（${hint}）`);
    }
  } finally {
    try { fs.rmSync(lockDir, { recursive: true, force: true }); } catch { /* ignore */ }
  }
  throw new Error('mpv 播放器未能启动，请确认本机已安装 mpv');
}

async function quitMpv(stateDir, sockPath, waitMs = 1500) {
  const sock = await connectMpv(sockPath, 300);
  if (!sock) return { ok: true, quit: true, running: false };
  const client = makeMpvClient(sock);
  const closed = client.waitClosed(waitMs);
  try {
    await client.send(['quit'], waitMs);
    await closed;
  } finally {
    client.close();
  }
  if (process.platform !== 'win32' && fs.existsSync(sockPath)) {
    try { fs.unlinkSync(sockPath); } catch { /* ignore */ }
  }
  return { ok: true, quit: true, running: false };
}

async function withMpv(stateDir, sockPath, onlyIfRunning, fn) {
  let client;
  if (onlyIfRunning) {
    const sock = await connectMpv(sockPath, 250);
    if (!sock) return null;
    client = makeMpvClient(sock);
  } else {
    client = await ensureMpv(stateDir, sockPath);
  }
  try {
    return await fn(client);
  } finally {
    client.close();
  }
}

let playGeneration = 0;

function buildAudioFilter(trimSilence, voiceBoost) {
  const chain = [];
  if (voiceBoost) chain.push('highpass=f=80', 'dynaudnorm=f=150:g=15:p=0.9:m=6');
  if (trimSilence) chain.push('silenceremove=stop_periods=-1:stop_duration=0.45:stop_threshold=-38dB');
  return chain.length ? `lavfi=[${chain.join(',')}]` : '';
}

async function playEpisode(stateDir, sockPath, opts = {}) {
  const myGen = ++playGeneration;
  const eid = String(opts.eid || '').trim();
  const pid = String(opts.pid || '').trim();
  const audioHint = String(opts.audioUrl || '').trim();
  const startSec = Math.max(0, Number(opts.startSec || 0));
  const speed = Math.min(3.0, Math.max(0.5, Number(opts.speed || 1.0)));
  const volume = Math.min(100, Math.max(0, Number(opts.volume ?? 75)));
  const muted = Boolean(opts.muted);
  const af = buildAudioFilter(Boolean(opts.trimSilence), Boolean(opts.voiceBoost));

  const { target, isLocal } = await resolvePlayableAudioUrl(stateDir, eid, audioHint);
  if (myGen !== playGeneration) return { cancelled: true };

  return withMpv(stateDir, sockPath, false, async (mpv) => {
    await mpv.send(['set_property', 'volume', volume]);
    await mpv.send(['set_property', 'mute', muted]);
    await mpv.send(['set_property', 'speed', speed]);
    await mpv.send(['set_property', 'af', af]);
    await mpv.send(['loadfile', target, 'replace']);
    await mpv.send(['set_property', 'pause', false]);
    if (startSec > 2) {
      for (let i = 0; i < 20; i++) {
        if (myGen !== playGeneration) break;
        await sleep(110);
        const dur = await mpv.send(['get_property', 'duration']);
        if (typeof dur === 'number' && dur > 0) {
          if (startSec < dur - 5) await mpv.send(['seek', startSec, 'absolute']);
          break;
        }
      }
    }
    if (eid) {
      updateProgress(stateDir, {
        eid,
        pid,
        progress: startSec,
        markPlayed: true,
        episode: opts.episode || null,
      });
    }
    return { ok: true, eid, target, isLocal, startSec, speed, volume, muted, af };
  });
}

async function playerCommand(stateDir, sockPath, action, value) {
  const onlyRunning = action !== 'play';
  const res = await withMpv(stateDir, sockPath, onlyRunning, async (mpv) => {
    if (action === 'toggle') {
      const p = await mpv.send(['get_property', 'pause']);
      const next = p !== true;
      await mpv.send(['set_property', 'pause', next]);
      return { paused: next };
    }
    if (action === 'play') {
      await mpv.send(['set_property', 'pause', false]);
      return { paused: false };
    }
    if (action === 'pause') {
      await mpv.send(['set_property', 'pause', true]);
      return { paused: true };
    }
    if (action === 'seek') {
      await mpv.send(['seek', Math.max(0, Number(value || 0)), 'absolute']);
      return { ok: true };
    }
    if (action === 'seek-rel') {
      await mpv.send(['seek', Number(value || 0), 'relative']);
      return { ok: true };
    }
    if (action === 'speed') {
      const sp = Math.min(3.0, Math.max(0.5, Number(value || 1.0)));
      await mpv.send(['set_property', 'speed', sp]);
      return { speed: sp };
    }
    if (action === 'volume') {
      const vol = Math.min(100, Math.max(0, Number(value ?? 75)));
      await mpv.send(['set_property', 'volume', vol]);
      return { volume: vol };
    }
    if (action === 'mute') {
      const muted = value === true || value === 'true' || value === '1';
      await mpv.send(['set_property', 'mute', muted]);
      return { muted };
    }
    if (action === 'af') {
      const p = parsePayloadArg(value);
      const af =
        typeof value === 'string' && value.startsWith('lavfi=')
          ? value
          : buildAudioFilter(Boolean(p.trimSilence), Boolean(p.voiceBoost));
      await mpv.send(['set_property', 'af', af]);
      return { af };
    }
    throw new Error(`Unknown player action: ${action}`);
  });
  return res || { inactive: true };
}

async function playerStatus(stateDir, sockPath) {
  const props = await withMpv(stateDir, sockPath, true, async (mpv) => {
    const keys = [
      'pause',
      'time-pos',
      'duration',
      'volume',
      'mute',
      'speed',
      'idle-active',
      'eof-reached',
    ];
    const vals = await Promise.all(keys.map((k) => mpv.send(['get_property', k], 1200)));
    const isErr = (v) => v && typeof v === 'object' && '__error' in v;
    return {
      active: true,
      paused: isErr(vals[0]) ? true : Boolean(vals[0]),
      pos: isErr(vals[1]) ? 0 : Number(vals[1] || 0),
      duration: isErr(vals[2]) ? 0 : Number(vals[2] || 0),
      volume: isErr(vals[3]) ? 75 : Number(vals[3] ?? 75),
      muted: isErr(vals[4]) ? false : Boolean(vals[4]),
      speed: isErr(vals[5]) ? 1.0 : Number(vals[5] || 1.0),
      idle: isErr(vals[6]) ? false : Boolean(vals[6]),
      eof: isErr(vals[7]) ? false : Boolean(vals[7]),
    };
  });
  return props || { active: false };
}

// ---------------------------------------------------------------------------
// NDJSON RPC Dispatcher & Keep-Alive Loop
// ---------------------------------------------------------------------------

function parsePayloadArg(arg) {
  if (!arg) return {};
  if (typeof arg === 'object') return arg;
  try {
    const parsed = JSON.parse(String(arg));
    return parsed && typeof parsed === 'object' ? parsed : {};
  } catch {
    return {};
  }
}

async function dispatch(args, stateDir, downloadDir, sockPath) {
  const [cmd, ...rest] = args;
  switch (cmd) {
    case 'ping':
      return {
        ok: true,
        engine: 'egaf-podcast-sqlite-wal',
        sqlite: egafDb.isSqliteAvailable(),
        version: 3,
      };
    case 'home-bundle': {
      const p = parsePayloadArg(rest[0]);
      return fetchHomeBundle(stateDir, {
        subSortBy: p.subSortBy || 'latestEpisodePubDate',
        country: p.country || 'CN',
        force: Boolean(p.force),
      });
    }
    case 'refresh-home': {
      const p = parsePayloadArg(rest[0]);
      return fetchHomeBundle(stateDir, {
        subSortBy: p.subSortBy || 'latestEpisodePubDate',
        country: p.country || 'CN',
        force: true,
      });
    }
    case 'category-content': {
      const p = parsePayloadArg(rest[0]);
      return fetchCategoryContent(
        stateDir,
        p.categoryId || rest[0],
        p.tab || 'HOT',
        p.country || 'CN'
      );
    }
    case 'subscriptions': {
      const p = parsePayloadArg(rest[0]);
      const db = getDb(stateDir);
      const sorted = querySubscriptionsDb(db, p.sortBy || 'latestEpisodePubDate');
      return { podcasts: sorted, total: sorted.length, sortBy: p.sortBy };
    }
    case 'subscribe':
      return toggleSubscription(stateDir, parsePayloadArg(rest[0]));
    case 'subscription-star': {
      const p = parsePayloadArg(rest[0]);
      return toggleSubscriptionStar(stateDir, p.pid, Boolean(p.starred));
    }
    case 'add-feed': {
      const p = parsePayloadArg(rest[0]);
      return resolveAndAddUrl(stateDir, p.url || rest[0]);
    }
    case 'import-opml': {
      const p = parsePayloadArg(rest[0]);
      return importOpmlFile(stateDir, p.file || rest[0]);
    }
    case 'export-opml': {
      const p = parsePayloadArg(rest[0]);
      return exportOpmlFile(stateDir, p.file || rest[0]);
    }
    case 'podcast-detail':
      return fetchPodcastDetail(stateDir, parsePayloadArg(rest[0]));
    case 'episode-detail':
      return fetchEpisodeDetail(stateDir, parsePayloadArg(rest[0]));
    case 'bookmark-add':
      return addBookmark(stateDir, parsePayloadArg(rest[0]));
    case 'bookmark-delete': {
      const p = parsePayloadArg(rest[0]);
      return deleteBookmark(stateDir, p.eid, p.sec);
    }
    case 'bookmarks-list': {
      const db = getDb(stateDir);
      return { bookmarks: listAllBookmarksDb(db) };
    }
    case 'transcript-read': {
      const p = parsePayloadArg(rest[0]);
      return readOrFetchTranscript(
        stateDir,
        p.eid || rest[0],
        p.transcriptUrl || '',
        p.transcriptType || ''
      );
    }
    case 'transcript-save': {
      const p = parsePayloadArg(rest[0]);
      return saveCachedTranscript(stateDir, p.eid, p.segments || []);
    }
    case 'search': {
      const p = parsePayloadArg(rest[0]);
      return searchAll(stateDir, p.keyword || rest[0], {
        limit: Number(p.limit || 25),
        country: p.country || 'CN',
      });
    }
    case 'search-suggest': {
      const p = parsePayloadArg(rest[0]);
      return searchSuggest(stateDir, p.keyword || rest[0], p.country || 'CN');
    }
    case 'favorites': {
      const db = getDb(stateDir);
      const episodes = db
        ? db
            .prepare(
              `SELECT ${EPISODE_LIST_COLS_SQL} FROM episodes e
               WHERE e.favorited = 1 ORDER BY e.favorited_at DESC, e.updated_at DESC LIMIT 200`
            )
            .all()
            .map((r) => rowToEpisode(r, false))
        : [];
      return { episodes };
    }
    case 'favorite-toggle': {
      const p = parsePayloadArg(rest[0]);
      return toggleFavorite(stateDir, p.episode || { eid: p.eid }, Boolean(p.favorited));
    }
    case 'mark-finished': {
      const p = parsePayloadArg(rest[0]);
      return markEpisodesFinished(
        stateDir,
        p.eids || p.eid,
        p.finished === undefined ? true : Boolean(p.finished)
      );
    }
    case 'history': {
      const db = getDb(stateDir);
      const episodes = db
        ? db
            .prepare(
              `SELECT ${EPISODE_LIST_COLS_SQL} FROM episodes e
               WHERE e.is_played = 1 OR e.last_played_at > 0 OR e.progress_sec > 5
               ORDER BY e.last_played_at DESC, e.updated_at DESC LIMIT 200`
            )
            .all()
            .map((r) => rowToEpisode(r, false))
        : [];
      return { episodes };
    }
    case 'progress-update':
      return updateProgress(stateDir, parsePayloadArg(rest[0]));
    case 'play-episode':
      return playEpisode(stateDir, sockPath, parsePayloadArg(rest[0]));
    case 'player-cmd':
      return playerCommand(stateDir, sockPath, rest[0], rest[1]);
    case 'player-status':
      return playerStatus(stateDir, sockPath);
    case 'quit-mpv':
      return quitMpv(stateDir, sockPath);
    case 'downloads-list': {
      const db = getDb(stateDir);
      return { downloads: listDownloadsDb(db) };
    }
    case 'download-status':
      return getDownloadStatus();
    case 'download-cancel':
      return cancelDownload(parsePayloadArg(rest[0]).eid || rest[0]);
    case 'download-episode':
      return downloadEpisode(stateDir, downloadDir, parsePayloadArg(rest[0]));
    case 'delete-download':
      return deleteDownloadedEpisode(stateDir, parsePayloadArg(rest[0]).eid || rest[0]);
    default:
      throw new Error(`Unsupported podcast-worker command: ${cmd}`);
  }
}

if (cliQuitMpv) {
  const sock = resolveMpvSock(defaultStateDir);
  quitMpv(defaultStateDir, sock)
    .then(() => { process.exitCode = 0; })
    .catch(() => { process.exitCode = 0; });
} else {
  let activeRequests = 0;
  let stdinClosed = false;
  const maybeExitOnDrain = () => {
    if (stdinClosed && activeRequests === 0) {
      process.exitCode = 0;
    }
  };

  const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
  rl.on('line', async (line) => {
    const trimmed = line.trim();
    if (!trimmed) return;
    let req;
    try {
      req = JSON.parse(trimmed);
    } catch {
      return;
    }
    const id = req.id;
    const args = Array.isArray(req.args) ? req.args : [];
    const stDir = req.stateDir || defaultStateDir;
    const dlDir = req.downloadDir || '';
    const mSock = req.mpvSock || resolveMpvSock(stDir);
    if (req.mpvBin) mpvBinary = req.mpvBin;

    activeRequests++;
    try {
      const data = await dispatch(args, stDir, dlDir, mSock);
      process.stdout.write(JSON.stringify({ id, ok: true, data }) + '\n');
    } catch (err) {
      process.stdout.write(
        JSON.stringify({ id, ok: false, error: err?.message || String(err) }) + '\n'
      );
    } finally {
      activeRequests--;
      maybeExitOnDrain();
    }
  });

  rl.on('close', () => {
    stdinClosed = true;
    maybeExitOnDrain();
  });
}
