#!/usr/bin/env node
// Self-contained Keep-Alive NDJSON worker for `egaf-podcast' (zero npm dependencies).
// 100% account-free, zero-ban-risk open podcast engine powered by:
//   1. Standard Podcast RSS 2.0 / Atom / iTunes / Podcasting 2.0 XML feeds
//      (ETag/Last-Modified cache, Podlove `<psc:chapters>`, `<podcast:chapters>`,
//       and native `<podcast:transcript>` SRT / WebVTT / JSON auto-resolution)
//   2. Apple Podcasts / iTunes public directory Search, Suggest, Lookup & Genre
//      Top Charts across both `CN' (中文播客) and `US' (Global English) regions
//   3. Public web episode/podcast URL direct resolver (including public xiaoyuzhoufm.com share links)
//   4. Local JSON library ledger (subscriptions, OPML 2.0 import/export, inbox triage,
//      continue-listening, second-level resume progress, cross-episode timestamp
//      bookmarks, favorites, history & per-podcast listening stats)
//   5. Background `mpv' IPC audio engine (speed, mute, Trim Silence, Voice Boost) & resumable downloads.

import crypto from 'node:crypto';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';

const ITUNES_BASE = process.env.PODCAST_ITUNES_BASE_URL || 'https://itunes.apple.com';
const XYZ_WEB_BASE = process.env.PODCAST_XYZ_WEB_BASE_URL || 'https://www.xiaoyuzhoufm.com';
const FEED_UA =
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) egaf-podcast/0.2 Safari/537.36';
const CN_OFFSET_MS = 8 * 3600 * 1000;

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

// Curated open-RSS seed podcasts (100% standard public RSS feeds + iTunes IDs)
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

function writeJsonAtomic(file, obj, mode = 0o600) {
  const dir = path.dirname(file);
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const tmp = `${file}.tmp.${process.pid}.${Date.now()}.${Math.random().toString(16).slice(2, 8)}`;
  try {
    fs.writeFileSync(tmp, JSON.stringify(obj, null, 2), { encoding: 'utf8', mode });
    if (process.platform !== 'win32') {
      try { fs.chmodSync(tmp, mode); } catch { /* ignore */ }
    }
    fs.renameSync(tmp, file);
  } catch (err) {
    try { if (fs.existsSync(tmp)) fs.unlinkSync(tmp); } catch { /* ignore */ }
    throw err;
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
  // Support `HH:MM:SS.mmm` and `MM:SS.mmm` (Podlove & WebVTT timestamps)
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
// Local Autonomous Library Ledger (`library.json`, `downloads.json`, `transcripts/`)
// ---------------------------------------------------------------------------

function libraryPath(stateDir) {
  return path.join(stateDir, 'library.json');
}

function readLibrary(stateDir) {
  const file = libraryPath(stateDir);
  const raw = readJsonSafe(file, null);
  if (raw && typeof raw === 'object' && Array.isArray(raw.subscriptions)) {
    raw.favorites = Array.isArray(raw.favorites) ? raw.favorites : [];
    raw.history = Array.isArray(raw.history) ? raw.history : [];
    raw.progress = raw.progress && typeof raw.progress === 'object' ? raw.progress : {};
    raw.bookmarks = raw.bookmarks && typeof raw.bookmarks === 'object' ? raw.bookmarks : {};
    raw.episodesMeta =
      raw.episodesMeta && typeof raw.episodesMeta === 'object' ? raw.episodesMeta : {};
    raw.listeningLog =
      raw.listeningLog && typeof raw.listeningLog === 'object' ? raw.listeningLog : {};
    raw.podcastsMeta =
      raw.podcastsMeta && typeof raw.podcastsMeta === 'object' ? raw.podcastsMeta : {};
    return raw;
  }
  const now = Date.now();
  const seeded = {
    version: 2,
    subscriptions: SEED_PODCASTS.slice(0, 4).map((p, idx) => ({
      ...p,
      subscribed: true,
      starred: idx < 2,
      subscribedAt: now - idx * 60000,
      latestPubDate: '',
    })),
    favorites: [],
    history: [],
    progress: {},
    bookmarks: {},
    episodesMeta: {},
    listeningLog: {},
    podcastsMeta: {},
  };
  try { writeJsonAtomic(file, seeded, 0o600); } catch { /* ignore */ }
  return seeded;
}

function writeLibrary(stateDir, lib) {
  writeJsonAtomic(libraryPath(stateDir), lib, 0o600);
}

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

function downloadsIndexPath(stateDir) {
  return path.join(stateDir, 'downloads.json');
}

function readDownloadsMap(stateDir) {
  const raw = readJsonSafe(downloadsIndexPath(stateDir), { items: {} });
  return raw && typeof raw.items === 'object' && raw.items ? raw.items : {};
}

function writeDownloadsMap(stateDir, items) {
  writeJsonAtomic(downloadsIndexPath(stateDir), { items }, 0o600);
}

function downloadRecordForEid(stateDir, eid) {
  if (!eid) return null;
  const items = readDownloadsMap(stateDir);
  const rec = items[eid];
  if (rec && rec.file) {
    try {
      const sz = fs.statSync(rec.file).size;
      if (sz > 0) return { file: rec.file, bytes: sz };
    } catch { /* missing */ }
  }
  return null;
}

function localFileForEid(stateDir, eid) {
  return downloadRecordForEid(stateDir, eid)?.file || '';
}

function transcriptCachePath(stateDir, eid) {
  return path.join(stateDir, 'transcripts', `${sha1Short(eid)}.json`);
}

function hasCachedTranscript(stateDir, eid) {
  try {
    return fs.existsSync(transcriptCachePath(stateDir, eid));
  } catch {
    return false;
  }
}

function parseTranscriptBody(rawText, mimeType = '') {
  const body = String(rawText || '').trim();
  if (!body) return [];

  // 1. Podcasting 2.0 JSON transcript (`{ segments: [{ startTime, body }] }` or array)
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
    } catch { /* fall through to text parsers */ }
  }

  // 2. WebVTT / SRT cue blocks (`00:01:23.450 --> 00:01:28.000` or `01:23,450 --> ...`)
  const vttBlocks = body.replace(/\r\n?/g, '\n').split(/\n{2,}/);
  const cueSegs = [];
  for (const blk of vttBlocks) {
    const lines = blk
      .split('\n')
      .map((l) => l.trim())
      .filter(Boolean);
    if (!lines.length || /^WEBVTT\b/i.test(lines[0]) || /^NOTE\b/i.test(lines[0])) continue;
    const arrowIdx = lines.findIndex((l) => l.includes('-->'));
    if (arrowIdx < 0) continue;
    const startRaw = lines[arrowIdx].split('-->')[0].trim();
    const sec = parseDurationSec(startRaw);
    const txt = stripHtmlPreview(lines.slice(arrowIdx + 1).join(' '), 600);
    if (txt) cueSegs.push({ sec, text: txt });
  }
  if (cueSegs.length) return cueSegs;

  // 3. Timestamped Markdown lines (`[04:15] text`)
  const mdSegs = [];
  for (const ln of body.split(/\r?\n/)) {
    const m = ln.trim().match(/^(?:\*\*)?\[(\d{1,2}:[0-5]\d(?::[0-5]\d)?)\](?:\*\*)?\s*(.+)$/);
    if (m) {
      mdSegs.push({ sec: parseDurationSec(m[1]), text: m[2].trim() });
    }
  }
  return mdSegs;
}

async function readOrFetchTranscript(stateDir, eid, transcriptUrl = '', transcriptType = '') {
  const data = readJsonSafe(transcriptCachePath(stateDir, eid), null);
  if (data && Array.isArray(data.segments) && data.segments.length > 0) {
    return { status: 'available', segments: data.segments, source: data.source || 'cache' };
  }
  const lib = readLibrary(stateDir);
  const meta = lib.episodesMeta?.[eid] || {};
  const url = ensureHttps(transcriptUrl || meta.transcriptUrl || '');
  const mime = String(transcriptType || meta.transcriptType || '');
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
    } catch { /* fall back to unavailable */ }
  }
  return { status: 'unavailable', segments: [] };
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
  writeJsonAtomic(
    transcriptCachePath(stateDir, eid),
    { eid, source, updatedAt: Date.now(), segments: clean },
    0o600
  );
  return { ok: true, count: clean.length };
}

function decorateEpisode(ep, stateDir, lib) {
  if (!ep || !ep.eid) return null;
  const prog = lib.progress[ep.eid];
  const favSet = new Set((lib.favorites || []).map((f) => f.eid));
  const dlRec = downloadRecordForEid(stateDir, ep.eid);
  const hasTx =
    Boolean(ep.hasTranscript) ||
    Boolean(ep.transcriptUrl) ||
    hasCachedTranscript(stateDir, ep.eid);
  const progressSec = prog ? Math.max(0, Math.round(Number(prog.pos || 0))) : Number(ep.progressSec || 0);
  const dur = Math.max(0, Math.round(Number(ep.duration || prog?.duration || 0)));
  const isFinished = Boolean(prog?.finished || ep.isFinished || (dur > 30 && progressSec >= dur - 15));
  return {
    ...ep,
    duration: dur,
    progressSec,
    isFinished,
    isPlayed: Boolean(prog || ep.isPlayed || progressSec > 5),
    favorited: favSet.has(ep.eid),
    hasTranscript: hasTx,
    localFile: dlRec ? dlRec.file : '',
    bytes: dlRec ? dlRec.bytes : Number(ep.bytes || 0),
  };
}

function decoratePodcast(pod, lib) {
  if (!pod || !pod.pid) return null;
  const sub = (lib.subscriptions || []).find(
    (s) => s.pid === pod.pid || (pod.feedUrl && s.feedUrl && s.feedUrl === pod.feedUrl)
  );
  return {
    ...pod,
    pid: sub ? sub.pid : pod.pid,
    feedUrl: pod.feedUrl || sub?.feedUrl || '',
    itunesId: pod.itunesId || sub?.itunesId || '',
    color: pod.color || sub?.color || colorForString(pod.title || pod.pid),
    subscribed: Boolean(sub),
    starred: Boolean(sub?.starred),
  };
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
      if (label) {
        out.push({ sec, time: formatClockSec(sec), label });
      }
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
    if (t.includes('srt') || t.includes('vtt') || t.includes('json')) {
      return cand;
    }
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
      isPrivate: false,
      payType: 'FREE',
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

function feedCachePath(stateDir, key) {
  return path.join(stateDir, 'feeds', `${sha1Short(key)}.json`);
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
        isPrivate: false,
        payType: 'FREE',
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

async function loadPodcastFeed(stateDir, podMeta, forceRefresh = false, country = 'CN') {
  const feedUrl = String(podMeta?.feedUrl || '').trim();
  const itunesId =
    String(podMeta?.itunesId || '').trim() ||
    (String(podMeta?.pid || '').startsWith('itunes:') ? String(podMeta.pid).slice(7) : '');
  const xyzMatch = String(podMeta?.pid || '').match(/^xyz:([0-9a-f]{24})$/i);

  if (xyzMatch && !feedUrl) {
    return fetchPublicXyzPodcast(xyzMatch[1]);
  }

  const cacheKey = feedUrl || `itunes:${itunesId}`;
  const cfile = feedCachePath(stateDir, cacheKey);
  const cached = readJsonSafe(cfile, null);
  const ttlMs = 15 * 60 * 1000;
  if (!forceRefresh && cached && cached.podcast && Array.isArray(cached.episodes)) {
    if (Date.now() - Number(cached.fetchedAt || 0) < ttlMs) {
      return { podcast: { ...podMeta, ...cached.podcast }, episodes: cached.episodes };
    }
  }

  if (feedUrl) {
    const reqHeaders = {
      'User-Agent': FEED_UA,
      Accept: 'application/rss+xml, application/xml, text/xml, */*',
    };
    if (!forceRefresh && cached?.etag) reqHeaders['If-None-Match'] = cached.etag;
    if (!forceRefresh && cached?.lastModified) reqHeaders['If-Modified-Since'] = cached.lastModified;

    try {
      const res = await fetch(feedUrl, {
        headers: reqHeaders,
        redirect: 'follow',
        signal: AbortSignal.timeout(itunesId ? 5500 : 12000),
      });
      if (res.status === 304 && cached?.podcast) {
        cached.fetchedAt = Date.now();
        try { writeJsonAtomic(cfile, cached, 0o600); } catch { /* ignore */ }
        return { podcast: { ...podMeta, ...cached.podcast }, episodes: cached.episodes };
      }
      if (res.ok) {
        const xml = await res.text();
        const parsed = parseRssXml(xml, feedUrl, podMeta);
        const rec = {
          fetchedAt: Date.now(),
          etag: res.headers.get('etag') || '',
          lastModified: res.headers.get('last-modified') || '',
          podcast: parsed.podcast,
          episodes: parsed.episodes,
        };
        try { writeJsonAtomic(cfile, rec, 0o600); } catch { /* ignore */ }
        return parsed;
      }
    } catch (err) {
      if (!itunesId && !cached?.podcast) throw err;
    }
  }

  if (itunesId) {
    try {
      const fb = await fetchItunesEpisodesFallback(itunesId, podMeta, country);
      try {
        writeJsonAtomic(
          cfile,
          { fetchedAt: Date.now(), podcast: fb.podcast, episodes: fb.episodes },
          0o600
        );
      } catch { /* ignore */ }
      return fb;
    } catch (err) {
      if (!cached?.podcast) throw err;
    }
  }

  if (cached?.podcast) {
    return { podcast: { ...podMeta, ...cached.podcast }, episodes: cached.episodes || [] };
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
  const pid = rawPid ? `xyz:${rawPid}` : fallbackPod.pid || '';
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
  const payType = String(rawEp.payType || 'FREE');
  const isPrivate = Boolean(rawEp.isPrivateMedia) || !audioUrl;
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
    isPrivate,
    payType,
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
    if (!ep?.audioUrl) {
      throw new Error('该单集为付费或私密节目，公开页面未提供音频直链');
    }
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
        isPrivate: false,
        payType: 'FREE',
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
  } catch { /* optional upgrade */ }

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
      const full = await loadPodcastFeed(defaultStateDir, podcast, false, 'CN');
      return full;
    } catch { /* fallback to visible 15 episodes */ }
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
        isPrivate: false,
        payType: 'FREE',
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
  const ids = entries
    .map((e) => e?.id?.attributes?.['im:id'])
    .filter(Boolean);
  const summaryById = new Map();
  for (const e of entries) {
    const id = String(e?.id?.attributes?.['im:id'] || '');
    const sum = String(e?.summary?.label || '').trim();
    if (id && sum) summaryById.set(id, sum);
  }
  if (!ids.length) return [];

  const lookupRes = await fetch(
    `${ITUNES_BASE}/lookup?id=${ids.join(',')}&country=${cc}`,
    {
      headers: { 'User-Agent': FEED_UA, Accept: 'application/json' },
      signal: AbortSignal.timeout(8000),
    }
  );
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
// High-Level Domain Operations (Home Bundle, Subscriptions, OPML, Bookmarks)
// ---------------------------------------------------------------------------

function computeListeningStats(lib) {
  const log = lib.listeningLog || {};
  const subMap = new Map();
  for (const p of [...SEED_PODCASTS, ...Object.values(lib.podcastsMeta || {}), ...(lib.subscriptions || [])]) {
    if (p && p.pid) subMap.set(p.pid, p);
  }
  const nowMs = Date.now() + CN_OFFSET_MS;
  const dayMs = 86400 * 1000;
  let totalSec = 0;
  let sec30 = 0;
  let sec7 = 0;
  const aggTotal = new Map();
  const agg30 = new Map();
  const agg7 = new Map();

  for (const [dateKey, perPod] of Object.entries(log)) {
    if (!perPod || typeof perPod !== 'object') continue;
    const dMs = Date.parse(`${dateKey}T00:00:00Z`);
    const ageDays = Number.isFinite(dMs) ? (nowMs - dMs) / dayMs : 9999;
    for (const [pid, rawSec] of Object.entries(perPod)) {
      const sec = Math.max(0, Math.round(Number(rawSec || 0)));
      if (!sec) continue;
      totalSec += sec;
      aggTotal.set(pid, (aggTotal.get(pid) || 0) + sec);
      if (ageDays <= 30.5) {
        sec30 += sec;
        agg30.set(pid, (agg30.get(pid) || 0) + sec);
      }
      if (ageDays <= 7.5) {
        sec7 += sec;
        agg7.set(pid, (agg7.get(pid) || 0) + sec);
      }
    }
  }

  const rankFrom = (map) =>
    [...map.entries()]
      .sort((a, b) => b[1] - a[1])
      .map(([pid, playedSeconds]) => {
        const meta = subMap.get(pid) || { pid, title: pid, author: '', cover: '' };
        return {
          ...decoratePodcast(meta, lib),
          playedSeconds,
        };
      });

  return {
    stats: {
      totalPlayedSeconds: totalSec,
      lastThirtyDaySeconds: sec30,
      lastSevenDaySeconds: sec7,
      subscriptionCount: (lib.subscriptions || []).length,
    },
    mileage: {
      total: rankFrom(aggTotal),
      thirtyDays: rankFrom(agg30),
      sevenDays: rankFrom(agg7),
    },
  };
}

function listAllBookmarks(stateDir, lib) {
  const out = [];
  const epLookup = new Map();
  for (const e of [...(lib.history || []), ...(lib.favorites || []), ...Object.values(lib.episodesMeta || {})]) {
    if (e && e.eid) epLookup.set(e.eid, e);
  }
  for (const [eid, arr] of Object.entries(lib.bookmarks || {})) {
    if (!Array.isArray(arr)) continue;
    const ep = epLookup.get(eid) || {};
    for (const bm of arr) {
      out.push({
        id: `${eid}@${bm.sec}`,
        eid,
        sec: Number(bm.sec || 0),
        time: formatClockSec(bm.sec || 0),
        label: String(bm.label || '').trim(),
        createdAt: Number(bm.createdAt || 0),
        episode: ep.eid ? decorateEpisode(ep, stateDir, lib) : { eid, title: bm.episodeTitle || eid, podcastTitle: bm.podcastTitle || '' },
      });
    }
  }
  out.sort((a, b) => (b.createdAt || 0) - (a.createdAt || 0));
  return out;
}

function sortSubscriptions(subs, sortBy = 'latestEpisodePubDate') {
  const copy = [...subs];
  if (sortBy === 'subscribedAt') {
    copy.sort((a, b) => Number(b.subscribedAt || 0) - Number(a.subscribedAt || 0));
  } else if (sortBy === 'starred') {
    copy.sort((a, b) => {
      if (Boolean(a.starred) !== Boolean(b.starred)) return a.starred ? -1 : 1;
      return String(b.latestPubDate || '').localeCompare(String(a.latestPubDate || ''));
    });
  } else {
    copy.sort((a, b) =>
      String(b.latestPubDate || '').localeCompare(String(a.latestPubDate || ''))
    );
  }
  return copy;
}

async function refreshSubscriptionsInbox(stateDir, lib, force = false) {
  const subs = lib.subscriptions || [];
  if (!subs.length) return [];
  const settled = await mapConcurrent(subs.slice(0, 30), 6, (sub) =>
    loadPodcastFeed(stateDir, sub, force, 'CN')
  );
  const inbox = [];
  let libDirty = false;
  for (let i = 0; i < settled.length; i++) {
    const r = settled[i];
    if (r.status !== 'fulfilled' || !r.value) continue;
    const { podcast, episodes } = r.value;
    const targetSub = subs[i];
    if (podcast.latestPubDate && podcast.latestPubDate !== targetSub.latestPubDate) {
      targetSub.latestPubDate = podcast.latestPubDate;
      libDirty = true;
    }
    if (podcast.cover && !targetSub.cover) {
      targetSub.cover = podcast.cover;
      libDirty = true;
    }
    if (podcast.episodeCount > (targetSub.episodeCount || 0)) {
      targetSub.episodeCount = podcast.episodeCount;
      libDirty = true;
    }
    lib.podcastsMeta[targetSub.pid] = { ...targetSub, ...podcast, pid: targetSub.pid };
    for (const ep of episodes.slice(0, 8)) {
      if (ep.transcriptUrl) {
        lib.episodesMeta[ep.eid] = {
          eid: ep.eid,
          pid: targetSub.pid,
          title: ep.title,
          podcastTitle: ep.podcastTitle,
          cover: ep.cover,
          duration: ep.duration,
          audioUrl: ep.audioUrl,
          transcriptUrl: ep.transcriptUrl,
          transcriptType: ep.transcriptType,
        };
        libDirty = true;
      }
      inbox.push(decorateEpisode({ ...ep, pid: targetSub.pid }, stateDir, lib));
    }
  }
  if (libDirty) {
    try { writeLibrary(stateDir, lib); } catch { /* ignore */ }
  }
  inbox.sort((a, b) => (b.pubMs || 0) - (a.pubMs || 0) || String(b.pubDate).localeCompare(String(a.pubDate)));
  return inbox.slice(0, 90);
}

async function fetchHomeBundle(stateDir, opts = {}) {
  ensureStateDir(stateDir);
  const subSortBy = opts.subSortBy || 'latestEpisodePubDate';
  const force = Boolean(opts.force);
  const country = normalizeCountry(opts.country);
  const categories = country === 'US' ? CATEGORIES_US : CATEGORIES_CN;
  const searchPresets = country === 'US' ? SEARCH_PRESETS_US : SEARCH_PRESETS_CN;

  const lib = readLibrary(stateDir);
  const discCacheFile = path.join(stateDir, `discovery-cache-${country.toLowerCase()}.json`);
  const cachedDisc = !force ? readJsonSafe(discCacheFile, null) : null;
  const discFresh = cachedDisc && Date.now() - Number(cachedDisc.fetchedAt || 0) < 30 * 60 * 1000;

  const inboxPromise = refreshSubscriptionsInbox(stateDir, lib, force);

  const discoverPromise = (async () => {
    if (discFresh && Array.isArray(cachedDisc.podcasts) && cachedDisc.podcasts.length) {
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
      const eps = r.value.episodes.slice(0, 3);
      for (const ep of eps) {
        if (!ep.pickComment) {
          ep.pickComment = ep.summary || pod.brief || '';
        }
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
    try { writeJsonAtomic(discCacheFile, bundle, 0o600); } catch { /* ignore */ }
    return bundle;
  })();

  const [inbox, disc] = await Promise.all([inboxPromise, discoverPromise]);
  const freshLib = readLibrary(stateDir);
  const { stats, mileage } = computeListeningStats(freshLib);
  const sortedSubs = sortSubscriptions(
    (freshLib.subscriptions || []).map((s) => decoratePodcast(s, freshLib)),
    subSortBy
  );
  const decEps = (arr) => (arr || []).map((e) => decorateEpisode(e, stateDir, freshLib)).filter(Boolean);
  const hotList = decEps(disc.hotEpisodes);
  const trendList = decEps(disc.trendingEpisodes);
  const starList = decEps(disc.newStarEpisodes);
  const discPods = (disc.podcasts || []).map((p) => decoratePodcast(p, freshLib)).filter(Boolean);
  const techPods = (disc.techPodcasts || []).map((p) => decoratePodcast(p, freshLib)).filter(Boolean);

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
    favorites: decEps(freshLib.favorites),
    history: decEps(freshLib.history),
    allBookmarks: listAllBookmarks(stateDir, freshLib),
    downloads: listDownloads(stateDir),
  };
}

async function fetchCategoryContent(stateDir, categoryId, tab = 'HOT', country = 'CN') {
  const cid = String(categoryId || '').trim();
  const cc = normalizeCountry(country);
  const lib = readLibrary(stateDir);
  const pods = await fetchItunesTopPodcasts(cid === 'all' ? '' : cid, 18, cc);
  const decPods = pods.map((p) => decoratePodcast(p, lib)).filter(Boolean);
  const sample = decPods.slice(0, 5);
  const settled = await mapConcurrent(sample, 5, (p) => loadPodcastFeed(stateDir, p, false, cc));
  const eps = [];
  for (const r of settled) {
    if (r.status === 'fulfilled' && r.value?.episodes) {
      for (const e of r.value.episodes.slice(0, 3)) {
        eps.push(decorateEpisode(e, stateDir, lib));
      }
    }
  }
  eps.sort((a, b) => (b.pubMs || 0) - (a.pubMs || 0));
  const normTab = String(tab || 'HOT').toUpperCase();
  return {
    categoryId: cid || 'all',
    tab: normTab,
    podcasts: normTab === 'ALL' ? decPods.slice().reverse() : decPods,
    episodes: normTab === 'RECOMMEND' ? eps.slice().reverse() : eps,
  };
}

async function toggleSubscription(stateDir, payload) {
  const lib = readLibrary(stateDir);
  const pod = payload?.podcast || payload || {};
  const pid = String(payload?.pid || pod?.pid || '').trim();
  const subscribe = Boolean(payload?.subscribe);
  if (!pid) throw new Error('缺少播客 ID');

  const idx = lib.subscriptions.findIndex(
    (s) => s.pid === pid || (pod.feedUrl && s.feedUrl && s.feedUrl === pod.feedUrl)
  );
  let target = idx >= 0 ? lib.subscriptions[idx] : null;

  if (subscribe) {
    let enriched = { ...lib.podcastsMeta[pid], ...pod, pid };
    if (!enriched.feedUrl && pid.startsWith('itunes:')) {
      try {
        const fb = await fetchItunesEpisodesFallback(pid.slice(7), enriched);
        enriched = { ...enriched, ...fb.podcast };
      } catch { /* ignore */ }
    }
    if (idx < 0) {
      target = {
        pid,
        itunesId: enriched.itunesId || (pid.startsWith('itunes:') ? pid.slice(7) : ''),
        feedUrl: enriched.feedUrl || '',
        title: enriched.title || '未命名播客',
        author: enriched.author || '',
        brief: enriched.brief || '',
        description: enriched.description || '',
        cover: enriched.cover || '',
        category: enriched.category || '',
        color: enriched.color || colorForString(enriched.title || pid),
        episodeCount: Number(enriched.episodeCount || 0),
        latestPubDate: enriched.latestPubDate || '',
        subscribed: true,
        starred: false,
        subscribedAt: Date.now(),
      };
      lib.subscriptions.unshift(target);
    } else {
      target.subscribed = true;
    }
    writeLibrary(stateDir, lib);
    return { ok: true, pid, subscribed: true, podcast: decoratePodcast(target, lib) };
  }

  if (idx >= 0) lib.subscriptions.splice(idx, 1);
  writeLibrary(stateDir, lib);
  return {
    ok: true,
    pid,
    subscribed: false,
    podcast: decoratePodcast({ ...pod, pid }, lib),
  };
}

function toggleSubscriptionStar(stateDir, pid, starred) {
  const lib = readLibrary(stateDir);
  const sub = lib.subscriptions.find((s) => s.pid === pid);
  if (!sub) throw new Error('请先订阅该播客再设置星标');
  sub.starred = Boolean(starred);
  writeLibrary(stateDir, lib);
  return { ok: true, pid, starred: sub.starred, podcast: decoratePodcast(sub, lib) };
}

async function resolveAndAddUrl(stateDir, rawInput) {
  const input = String(rawInput || '').trim();
  if (!input) throw new Error('请输入有效的 RSS 链接或公开单集链接');

  const xyzEp = input.match(/xiaoyuzhoufm\.com\/episode\/([0-9a-f]{24})/i);
  if (xyzEp) {
    const { episode } = await fetchPublicXyzEpisode(xyzEp[1].toLowerCase());
    const lib = readLibrary(stateDir);
    return { kind: 'episode', episode: decorateEpisode(episode, stateDir, lib) };
  }

  const xyzPod = input.match(/xiaoyuzhoufm\.com\/podcast\/([0-9a-f]{24})/i);
  if (xyzPod) {
    const { podcast, episodes } = await fetchPublicXyzPodcast(xyzPod[1].toLowerCase());
    await toggleSubscription(stateDir, { pid: podcast.pid, podcast, subscribe: true });
    const lib = readLibrary(stateDir);
    return {
      kind: 'podcast',
      podcast: decoratePodcast(podcast, lib),
      episodes: episodes.map((e) => decorateEpisode(e, stateDir, lib)),
    };
  }

  // Apple Podcasts share URL (`podcasts.apple.com/.../id123456789`)
  const applePod = input.match(/podcasts\.apple\.com\/[^?#]*\/id(\d{6,14})/i);
  if (applePod) {
    const itunesId = applePod[1];
    const { podcast, episodes } = await fetchItunesEpisodesFallback(itunesId, { pid: `itunes:${itunesId}` });
    await toggleSubscription(stateDir, { pid: podcast.pid, podcast, subscribe: true });
    const lib = readLibrary(stateDir);
    return {
      kind: 'podcast',
      podcast: decoratePodcast(podcast, lib),
      episodes: episodes.map((e) => decorateEpisode(e, stateDir, lib)),
    };
  }

  if (/^[0-9a-f]{24}$/i.test(input)) {
    try {
      const { episode } = await fetchPublicXyzEpisode(input.toLowerCase());
      const lib = readLibrary(stateDir);
      return { kind: 'episode', episode: decorateEpisode(episode, stateDir, lib) };
    } catch {
      const { podcast, episodes } = await fetchPublicXyzPodcast(input.toLowerCase());
      await toggleSubscription(stateDir, { pid: podcast.pid, podcast, subscribe: true });
      const lib = readLibrary(stateDir);
      return {
        kind: 'podcast',
        podcast: decoratePodcast(podcast, lib),
        episodes: episodes.map((e) => decorateEpisode(e, stateDir, lib)),
      };
    }
  }

  if (/\.(mp3|m4a|aac|ogg|opus|wav)(\?|$)/i.test(input) && /^https?:\/\//i.test(input)) {
    const lib = readLibrary(stateDir);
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
      isPrivate: false,
      payType: 'FREE',
      summary: input,
      shownotes: input,
    };
    return { kind: 'episode', episode: decorateEpisode(ep, stateDir, lib) };
  }

  const url = /^https?:\/\//i.test(input) ? input : `https://${input}`;
  const { podcast, episodes } = await loadPodcastFeed(stateDir, { feedUrl: url }, true);
  await toggleSubscription(stateDir, { pid: podcast.pid, podcast, subscribe: true });
  const lib = readLibrary(stateDir);
  return {
    kind: 'podcast',
    podcast: decoratePodcast(podcast, lib),
    episodes: episodes.map((e) => decorateEpisode(e, stateDir, lib)),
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

  const lib = readLibrary(stateDir);
  const existingUrls = new Set(lib.subscriptions.map((s) => s.feedUrl).filter(Boolean));
  let added = 0;
  for (const f of feeds) {
    if (existingUrls.has(f.feedUrl)) continue;
    existingUrls.add(f.feedUrl);
    const pid = `rss:${sha1Short(f.feedUrl)}`;
    lib.subscriptions.push({
      pid,
      itunesId: '',
      feedUrl: f.feedUrl,
      title: f.title,
      author: '',
      brief: f.feedUrl,
      description: '',
      cover: '',
      category: '',
      color: colorForString(f.title),
      episodeCount: 0,
      latestPubDate: '',
      subscribed: true,
      starred: false,
      subscribedAt: Date.now() - added * 100,
    });
    added++;
  }
  writeLibrary(stateDir, lib);
  await refreshSubscriptionsInbox(stateDir, lib, false);
  const updated = readLibrary(stateDir);
  return {
    ok: true,
    added,
    total: updated.subscriptions.length,
    subscriptions: updated.subscriptions.map((s) => decoratePodcast(s, updated)),
  };
}

function exportOpmlFile(stateDir, filePath) {
  const expanded = String(filePath || '').startsWith('~/')
    ? path.join(os.homedir(), String(filePath).slice(2))
    : path.resolve(String(filePath || ''));
  const lib = readLibrary(stateDir);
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
  for (const sub of lib.subscriptions || []) {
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
  const pid = String(payload?.pid || '').trim();
  const order = payload?.order === 'asc' ? 'asc' : 'desc';
  const filter = String(payload?.filter || '').trim().toLowerCase();
  const force = Boolean(payload?.force);
  const lib = readLibrary(stateDir);
  const known =
    lib.subscriptions.find((s) => s.pid === pid) ||
    lib.podcastsMeta[pid] ||
    SEED_PODCASTS.find((s) => s.pid === pid) ||
    {};
  const meta = {
    ...known,
    ...(payload?.podcast || {}),
    pid: pid || known.pid || '',
    feedUrl: payload?.feedUrl || known.feedUrl || '',
    itunesId:
      payload?.itunesId ||
      known.itunesId ||
      (pid.startsWith('itunes:') ? pid.slice(7) : ''),
  };

  const { podcast, episodes } = await loadPodcastFeed(stateDir, meta, force);
  const mergedPod = decoratePodcast({ ...meta, ...podcast, pid: meta.pid || podcast.pid }, lib);
  lib.podcastsMeta[mergedPod.pid] = mergedPod;
  for (const ep of episodes) {
    if (ep.transcriptUrl) {
      lib.episodesMeta[ep.eid] = {
        eid: ep.eid,
        pid: mergedPod.pid,
        title: ep.title,
        podcastTitle: ep.podcastTitle,
        cover: ep.cover,
        duration: ep.duration,
        audioUrl: ep.audioUrl,
        transcriptUrl: ep.transcriptUrl,
        transcriptType: ep.transcriptType,
      };
    }
  }
  try { writeLibrary(stateDir, lib); } catch { /* ignore */ }

  let list = episodes.map((e) => decorateEpisode({ ...e, pid: mergedPod.pid }, stateDir, lib)).filter(Boolean);
  if (filter) {
    list = list.filter(
      (e) =>
        e.title.toLowerCase().includes(filter) ||
        (e.summary && e.summary.toLowerCase().includes(filter)) ||
        (e.shownotes && e.shownotes.toLowerCase().includes(filter))
    );
  }
  if (order === 'asc') list.reverse();

  // Related podcasts from local meta / seeds sharing the same category
  const related = [...Object.values(lib.podcastsMeta || {}), ...SEED_PODCASTS]
    .filter((p) => p && p.pid && p.pid !== mergedPod.pid)
    .filter((p) => !mergedPod.category || p.category === mergedPod.category)
    .slice(0, 3)
    .map((p) => decoratePodcast(p, lib));

  return {
    podcast: mergedPod,
    episodes: list,
    related,
    loadMoreKey: null,
  };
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
    const sec = m[3] !== undefined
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
  const rawId = String(payload?.eid || payload || '').trim();
  if (!rawId) throw new Error('缺少单集标识');
  const lib = readLibrary(stateDir);

  if (
    /xiaoyuzhoufm\.com\/episode\/([0-9a-f]{24})/i.test(rawId) ||
    /^xyz:([0-9a-f]{24})$/i.test(rawId) ||
    /^[0-9a-f]{24}$/i.test(rawId)
  ) {
    const hex = (rawId.match(/([0-9a-f]{24})/i)?.[1] || '').toLowerCase();
    const { episode } = await fetchPublicXyzEpisode(hex);
    const dec = decorateEpisode(episode, stateDir, lib);
    const bms = lib.bookmarks[dec.eid] || [];
    return {
      episode: dec,
      bookmarks: bms,
      waveformBins: buildWaveformBins(dec.duration, bms, dec.shownotes),
    };
  }

  let found =
    (payload?.episode && payload.episode.eid ? payload.episode : null) ||
    lib.episodesMeta[rawId] ||
    lib.history.find((e) => e.eid === rawId) ||
    lib.favorites.find((e) => e.eid === rawId) ||
    null;

  if ((!found || !found.shownotes) && (payload?.pid || payload?.feedUrl)) {
    try {
      const det = await fetchPodcastDetail(stateDir, {
        pid: payload.pid,
        feedUrl: payload.feedUrl,
      });
      const hit = det.episodes.find((e) => e.eid === rawId);
      if (hit) found = { ...found, ...hit };
    } catch { /* ignore */ }
  }

  if (!found && /^https?:\/\//i.test(rawId)) {
    const resolved = await resolveAndAddUrl(stateDir, rawId);
    if (resolved.kind === 'episode') found = resolved.episode;
  }
  if (!found) throw new Error('未找到该单集的公开音频信息');

  // Optional Podcasting 2.0 external JSON chapters
  if (found.chaptersUrl && !/\b\d{1,2}:[0-5]\d\b/.test(found.shownotes || '')) {
    try {
      const chRes = await fetch(found.chaptersUrl, {
        headers: { 'User-Agent': FEED_UA, Accept: 'application/json' },
        signal: AbortSignal.timeout(5000),
      });
      if (chRes.ok) {
        const chJson = await chRes.json();
        const chArr = Array.isArray(chJson?.chapters) ? chJson.chapters : [];
        if (chArr.length > 0) {
          const lines = chArr
            .filter((c) => c && typeof c.startTime === 'number' && c.title)
            .map((c) => `<li>[${formatClockSec(c.startTime)}] ${c.title}</li>`)
            .join('');
          if (lines) found.shownotes = `<ul>${lines}</ul>\n${found.shownotes || ''}`;
        }
      }
    } catch { /* optional */ }
  }

  const dec = decorateEpisode(found, stateDir, lib);
  const bms = lib.bookmarks[dec.eid] || [];
  return {
    episode: dec,
    bookmarks: bms,
    waveformBins: buildWaveformBins(dec.duration, bms, dec.shownotes),
  };
}

function addBookmark(stateDir, payload) {
  const eid = String(payload?.eid || '').trim();
  if (!eid) throw new Error('缺少单集 ID');
  const lib = readLibrary(stateDir);
  const cleanSec = Math.max(0, Math.round(Number(payload?.sec || 0)));
  if (payload?.episode && payload.episode.eid) {
    lib.episodesMeta[eid] = { ...(lib.episodesMeta[eid] || {}), ...payload.episode };
  }
  const list = Array.isArray(lib.bookmarks[eid]) ? lib.bookmarks[eid] : [];
  const existing = list.find((b) => Math.abs(Number(b.sec) - cleanSec) <= 2);
  if (existing) {
    if (payload?.label) existing.label = String(payload.label).trim();
  } else {
    list.push({
      sec: cleanSec,
      label: String(payload?.label || '').trim(),
      episodeTitle: String(payload?.episode?.title || ''),
      podcastTitle: String(payload?.episode?.podcastTitle || ''),
      score: 25,
      createdAt: Date.now(),
    });
    list.sort((a, b) => a.sec - b.sec);
  }
  lib.bookmarks[eid] = list;
  writeLibrary(stateDir, lib);
  return {
    ok: true,
    eid,
    bookmarks: list,
    allBookmarks: listAllBookmarks(stateDir, lib),
  };
}

function deleteBookmark(stateDir, eid, sec) {
  if (!eid) throw new Error('缺少单集 ID');
  const lib = readLibrary(stateDir);
  const cleanSec = Math.round(Number(sec || 0));
  const list = Array.isArray(lib.bookmarks[eid]) ? lib.bookmarks[eid] : [];
  lib.bookmarks[eid] = list.filter((b) => Math.abs(Number(b.sec) - cleanSec) > 1);
  if (!lib.bookmarks[eid].length) delete lib.bookmarks[eid];
  writeLibrary(stateDir, lib);
  return {
    ok: true,
    eid,
    bookmarks: lib.bookmarks[eid] || [],
    allBookmarks: listAllBookmarks(stateDir, lib),
  };
}

async function searchAll(stateDir, keyword, opts = {}) {
  const kw = String(keyword || '').trim();
  const limit = Number(opts?.limit || 25);
  const country = normalizeCountry(opts?.country);
  if (!kw) return { podcasts: [], episodes: [] };

  const lib = readLibrary(stateDir);
  const [podR, epR] = await Promise.allSettled([
    searchItunesPodcasts(kw, limit, country),
    searchItunesEpisodes(kw, limit, country),
  ]);
  const podcasts = (podR.status === 'fulfilled' ? podR.value : []).map((p) =>
    decoratePodcast(p, lib)
  );
  const episodes = (epR.status === 'fulfilled' ? epR.value : []).map((e) =>
    decorateEpisode(e, stateDir, lib)
  );
  return { podcasts, episodes };
}

async function searchSuggest(stateDir, keyword, country = 'CN') {
  const kw = String(keyword || '').trim();
  if (!kw) return { podcasts: [] };
  const lib = readLibrary(stateDir);
  const pods = await searchItunesPodcasts(kw, 5, country);
  return { podcasts: pods.map((p) => decoratePodcast(p, lib)) };
}

function toggleFavorite(stateDir, episode, favorited) {
  const eid = String(episode?.eid || '').trim();
  if (!eid) throw new Error('缺少单集 ID');
  const lib = readLibrary(stateDir);
  const idx = lib.favorites.findIndex((e) => e.eid === eid);
  if (favorited) {
    if (idx < 0) lib.favorites.unshift({ ...episode, favorited: true });
  } else if (idx >= 0) {
    lib.favorites.splice(idx, 1);
  }
  writeLibrary(stateDir, lib);
  return { ok: true, eid, favorited: Boolean(favorited) };
}

function markEpisodesFinished(stateDir, eids, finished = true) {
  const lib = readLibrary(stateDir);
  const arr = Array.isArray(eids) ? eids : [eids];
  let count = 0;
  for (const rawEid of arr) {
    const eid = String(rawEid || '').trim();
    if (!eid) continue;
    const prev = lib.progress[eid] || { pos: 0, duration: 0 };
    lib.progress[eid] = {
      ...prev,
      pos: finished ? Math.max(Number(prev.pos || 0), Number(prev.duration || 0)) : 0,
      finished: Boolean(finished),
      updatedAt: Date.now(),
    };
    count++;
  }
  writeLibrary(stateDir, lib);
  return { ok: true, count, finished: Boolean(finished) };
}

function updateProgress(stateDir, payload) {
  const eid = String(payload?.eid || '').trim();
  if (!eid) return { ok: false };
  const pid = String(payload?.pid || '').trim();
  const pos = Math.max(0, Math.round(Number(payload?.progress || 0)));
  const dur = Math.max(0, Math.round(Number(payload?.duration || payload?.episode?.duration || 0)));
  const markPlayed = Boolean(payload?.markPlayed);

  const lib = readLibrary(stateDir);
  const prev = lib.progress[eid];
  const prevPos = prev ? Number(prev.pos || 0) : 0;
  const delta = pos - prevPos;
  if (pid && delta > 0 && delta <= 180) {
    const day = todayCnDate();
    if (!lib.listeningLog[day]) lib.listeningLog[day] = {};
    lib.listeningLog[day][pid] = Number(lib.listeningLog[day][pid] || 0) + delta;
  }

  const finished = Boolean(
    payload?.finished || prev?.finished || (dur > 30 && pos >= dur - 15)
  );
  lib.progress[eid] = {
    pos,
    duration: dur || prev?.duration || 0,
    finished,
    updatedAt: Date.now(),
  };

  if (payload?.episode) {
    lib.episodesMeta[eid] = { ...(lib.episodesMeta[eid] || {}), ...payload.episode, eid };
  }

  if (payload?.episode && (markPlayed || pos > 5)) {
    const epSnap = { ...payload.episode, eid, pid: pid || payload.episode.pid || '' };
    lib.history = [
      epSnap,
      ...lib.history.filter((h) => h.eid !== eid),
    ].slice(0, 300);
  }

  writeLibrary(stateDir, lib);
  return { ok: true };
}

// ---------------------------------------------------------------------------
// Resumable Local Episode Downloads
// ---------------------------------------------------------------------------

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

function listDownloads(stateDir) {
  const map = readDownloadsMap(stateDir);
  const out = [];
  let dirty = false;
  for (const [eid, rec] of Object.entries(map)) {
    try {
      const st = fs.statSync(rec.file);
      if (st.size > 0) {
        out.push({ ...rec, bytes: st.size, localFile: rec.file });
      } else {
        delete map[eid];
        dirty = true;
      }
    } catch {
      delete map[eid];
      dirty = true;
    }
  }
  if (dirty) {
    try { writeDownloadsMap(stateDir, map); } catch { /* ignore */ }
  }
  out.sort((a, b) => (b.downloadedAt || 0) - (a.downloadedAt || 0));
  return out;
}

const activeDownloads = new Map();

function getDownloadStatus() {
  const items = [];
  for (const [eid, rec] of activeDownloads.entries()) {
    const pct =
      rec.totalBytes > 0
        ? Math.min(100, Math.round((rec.bytes * 100) / rec.totalBytes))
        : 0;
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
  const local = localFileForEid(stateDir, eid);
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
    if (!res.ok && res.status !== 206) {
      throw new Error(`下载音频失败 (HTTP ${res.status})`);
    }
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

    const map = readDownloadsMap(stateDir);
    map[eid] = {
      eid,
      pid: epMeta.pid || '',
      title: epMeta.title || '',
      podcastTitle: epMeta.podcastTitle || '',
      duration: Number(epMeta.duration || 0),
      pubDate: epMeta.pubDate || '',
      cover: epMeta.cover || '',
      audioUrl,
      file: finalPath,
      bytes,
      downloadedAt: Date.now(),
    };
    writeDownloadsMap(stateDir, map);
    return { ok: true, eid, file: finalPath, bytes };
  } catch (err) {
    if (err?.name === 'AbortError') {
      throw new Error('已取消下载（已保留断点缓存）');
    }
    throw err;
  } finally {
    clearTimeout(timeoutTimer);
    activeDownloads.delete(eid);
  }
}

async function deleteDownloadedEpisode(stateDir, arg) {
  const eid = typeof arg === 'object' && arg ? String(arg.eid || '') : String(arg || '');
  const map = readDownloadsMap(stateDir);
  const rec = map[eid];
  if (rec?.file) {
    try { await fsp.rm(rec.file, { force: true }); } catch { /* ignore */ }
  }
  delete map[eid];
  writeDownloadsMap(stateDir, map);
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
          msg.error === 'success' || msg.error === undefined
            ? msg.data
            : { __error: msg.error }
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
  if (voiceBoost) {
    chain.push('highpass=f=80', 'dynaudnorm=f=150:g=15:p=0.9:m=6');
  }
  if (trimSilence) {
    chain.push('silenceremove=stop_periods=-1:stop_duration=0.45:stop_threshold=-38dB');
  }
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
          if (startSec < dur - 5) {
            await mpv.send(['seek', startSec, 'absolute']);
          }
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
      return { ok: true, engine: 'egaf-podcast-open-rss', version: 2 };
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
      const lib = readLibrary(stateDir);
      const sorted = sortSubscriptions(
        (lib.subscriptions || []).map((s) => decoratePodcast(s, lib)),
        p.sortBy || 'latestEpisodePubDate'
      );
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
      const lib = readLibrary(stateDir);
      return { bookmarks: listAllBookmarks(stateDir, lib) };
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
      const lib = readLibrary(stateDir);
      return { episodes: (lib.favorites || []).map((e) => decorateEpisode(e, stateDir, lib)) };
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
      const lib = readLibrary(stateDir);
      return { episodes: (lib.history || []).map((e) => decorateEpisode(e, stateDir, lib)) };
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
    case 'downloads-list':
      return { downloads: listDownloads(stateDir) };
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
