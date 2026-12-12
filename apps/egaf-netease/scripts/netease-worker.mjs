#!/usr/bin/env node
// Persistent HTTP/1.1 Keep-Alive NDJSON worker for `egaf-netease'.
// Eliminates per-request Node.js cold start (~200ms) and TLS handshakes (~300ms),
// cutting NetEase Cloud Music API latency from ~1000ms down to ~60-180ms.

import crypto from 'node:crypto';
import { execFile } from 'node:child_process';
import { createInterface } from 'node:readline';

const NONCE = '0CoJUm6Qyw8W8jud';
const IV = '0102030405060708';
const PUBKEY = '010001';
const MODULUS =
  '00e0b509f6259df8642dbc35662901477df22677ec152b5ff68ace615bb7b725152b3ab17a876aea8a5aa76d2e417629ec4ee341f56135fccf695280104e0312ecbda92557c93870114af6c9d05c4f7f0c3685b7a46bee255932575cce10b424d813cfe4875d3e82047b97ddef52741d546b8e289dc6935b3ece0462db0a22b8e7';
const UA =
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36';

const FALLBACK_SCRIPT = process.argv[2] || '';

let cachedCookie = '';
let cachedUid = null;
let cachedLikedPid = null;

function aesEncrypt(text, key) {
  const c = crypto.createCipheriv('aes-128-cbc', Buffer.from(key), Buffer.from(IV));
  return Buffer.concat([c.update(text, 'utf8'), c.final()]).toString('base64');
}

function modPow(b, e, m) {
  let r = 1n;
  b %= m;
  while (e > 0n) {
    if (e & 1n) r = (r * b) % m;
    b = (b * b) % m;
    e >>= 1n;
  }
  return r;
}

function rsaEncrypt(text) {
  const hex = Buffer.from(text).reverse().toString('hex');
  return modPow(BigInt('0x' + hex), BigInt('0x' + PUBKEY), BigInt('0x' + MODULUS))
    .toString(16)
    .padStart(256, '0');
}

function cookieValue(cookie, name) {
  const m = (cookie || '').match(new RegExp('(?:^|;\\s*)' + name + '=([^;]*)'));
  return m ? m[1] : '';
}

function weapi(data, cookie) {
  const secret = crypto.randomBytes(8).toString('hex').slice(0, 16);
  const plain = JSON.stringify({ ...data, csrf_token: cookieValue(cookie, '__csrf') });
  return {
    params: aesEncrypt(aesEncrypt(plain, NONCE), secret),
    encSecKey: rsaEncrypt(secret),
  };
}

async function httpPost(url, bodyObj, cookie) {
  const res = await fetch(url, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/x-www-form-urlencoded',
      Referer: 'https://music.163.com/',
      'User-Agent': UA,
      ...(cookie ? { Cookie: cookie } : {}),
    },
    body: new URLSearchParams(bodyObj).toString(),
  });
  const text = await res.text();
  try {
    return JSON.parse(text);
  } catch {
    throw new Error(`Invalid JSON (HTTP ${res.status}): ${text.slice(0, 120)}`);
  }
}

const weapiPost = (ep, data, cookie) =>
  httpPost('https://music.163.com/weapi/' + ep, weapi(data || {}, cookie), cookie);

const plainPost = (ep, data, cookie) =>
  httpPost('https://music.163.com/' + ep, data || {}, cookie);

const song = (s) => ({
  id: s.id,
  name: s.name,
  artist: (s.ar || s.artists || []).map((a) => a.name).join(' / '),
  album: (s.al || s.album || {}).name || '',
  ms: s.dt || s.duration || 0,
  vip: s.fee === 1 || s.fee === 4,
  cover: String(s.al?.picUrl || s.album?.picUrl || s.picUrl || ''),
  ...(typeof s.liked === 'boolean' ? { liked: s.liked } : {}),
});

async function songsByIds(ids, cookie) {
  if (!ids.length) return [];
  const chunks = [];
  for (let i = 0; i < ids.length; i += 200) chunks.push(ids.slice(i, i + 200));
  const resList = await Promise.all(
    chunks.map((c) => weapiPost('v3/song/detail', { c: JSON.stringify(c.map((id) => ({ id }))) }, cookie))
  );
  const byId = new Map();
  for (const det of resList) {
    for (const s of det.songs || []) byId.set(s.id, song(s));
  }
  return ids.map((id) => byId.get(id)).filter(Boolean);
}

async function getUid(cookie) {
  if (cookie !== cachedCookie) {
    cachedCookie = cookie;
    cachedUid = null;
    cachedLikedPid = null;
  }
  if (cachedUid) return cachedUid;
  const j = await weapiPost('w/nuser/account/get', {}, cookie);
  const uid = j?.profile?.userId || j?.account?.id;
  if (!uid) throw new Error('登录已过期或未登录');
  cachedUid = Number(uid);
  return cachedUid;
}

async function getLikedPid(cookie) {
  const uid = await getUid(cookie);
  if (cachedLikedPid) return cachedLikedPid;
  const j = await weapiPost('user/playlist', { uid, limit: 1000, offset: 0, includeVideo: true }, cookie);
  const p = (j.playlist || []).find((x) => x.specialType === 5) || (j.playlist || [])[0];
  if (!p) throw new Error('找不到「我喜欢的音乐」歌单');
  cachedLikedPid = p.id;
  return cachedLikedPid;
}

function parseOpts(rest, defLimit) {
  const o = { limit: defLimit, offset: 0, start: 1 };
  const pos = [];
  for (let i = 0; i < rest.length; i++) {
    const a = rest[i];
    if (a === '--limit') o.limit = +rest[++i] || defLimit;
    else if (a === '--offset') o.offset = +rest[++i] || 0;
    else if (a === '--start') o.start = +rest[++i] || 1;
    else pos.push(a);
  }
  return { o, pos };
}

function fallbackExec(args, cookie) {
  return new Promise((resolve, reject) => {
    if (!FALLBACK_SCRIPT) return reject(new Error('netease-api.mjs not configured'));
    const env = { ...process.env, ...(cookie ? { NETEASE_COOKIE: cookie } : {}) };
    execFile('node', [FALLBACK_SCRIPT, ...args], { env, maxBuffer: 10 * 1024 * 1024, timeout: 25000 }, (err, stdout, stderr) => {
      if (err) return reject(new Error((stderr || err.message || 'API error').trim()));
      try {
        resolve(JSON.parse(stdout));
      } catch {
        reject(new Error('Invalid fallback JSON'));
      }
    });
  });
}

async function dispatch(args, cookie) {
  const cmd = args[0];
  const rest = args.slice(1);

  if (cmd === 'raw') {
    const ep = String(rest[0] || '');
    const payload = JSON.parse(rest[1] || '{}');
    return ep.startsWith('api/') ? plainPost(ep, payload, cookie) : weapiPost(ep, payload, cookie);
  }
  if (cmd === 'liked-ids') {
    const j = await weapiPost('song/like/get', { trackIds: '[]' }, cookie);
    if (j.code !== 200) throw new Error(`code=${j.code}`);
    const ids = (Array.isArray(j.ids) ? j.ids : []).map(Number);
    return { count: ids.length, total: ids.length, ids };
  }
  if (cmd === 'daily') {
    const { o } = parseOpts(rest, 40);
    const j = await weapiPost('v2/discovery/recommend/songs', {}, cookie);
    const list = (j.data && j.data.dailySongs) || j.recommend || [];
    if (!list.length && j.code !== 200) throw new Error('登录已过期或未登录');
    const songs = list.slice(o.offset, o.offset + o.limit).map(song);
    return { count: songs.length, total: list.length, songs };
  }
  if (cmd === 'recent') {
    const { o } = parseOpts(rest, 30);
    const uid = await getUid(cookie);
    const j = await weapiPost('v1/play/record', { uid, type: 1 }, cookie);
    const list = j.weekData || j.allData || [];
    const items = list.slice(o.offset, o.offset + o.limit).filter((x) => x.song).map((x) => ({ ...song(x.song), plays: x.playCount }));
    return { count: items.length, total: list.length, songs: items };
  }
  if (cmd === 'fm') {
    const { o } = parseOpts(rest, 12);
    const want = Math.min(o.limit, 30);
    const seen = new Set();
    const out = [];
    for (let i = 0; i < 6 && out.length < want; i++) {
      const j = await weapiPost('radio/get', {}, cookie);
      const batch = j.data || [];
      if (!batch.length) break;
      for (const s of batch) if (!seen.has(s.id)) { seen.add(s.id); out.push(song(s)); }
    }
    return { count: out.slice(0, want).length, songs: out.slice(0, want) };
  }
  if (cmd === 'liked') {
    const { o } = parseOpts(rest, 1000);
    const pid = await getLikedPid(cookie);
    const j = await weapiPost('v6/playlist/detail', { id: pid, n: 0, s: 8 }, cookie);
    const tids = ((j.playlist || {}).trackIds || []).slice().sort((a, b) => (b.at || 0) - (a.at || 0));
    const ids = tids.slice(o.offset, o.offset + o.limit).map((x) => x.id);
    const songs = (await songsByIds(ids, cookie)).map((s) => ({ ...s, liked: true }));
    return { count: songs.length, total: tids.length, songs };
  }
  if (cmd === 'playlist' && /^\d+$/.test(String(rest[0] || ''))) {
    const { o, pos } = parseOpts(rest, 500);
    const id = +pos[0];
    const j = await weapiPost('v6/playlist/detail', { id, n: o.limit, s: 8 }, cookie);
    if (!j.playlist) throw new Error(`没有这个歌单：id=${id}`);
    const tracks = j.playlist.tracks || [];
    let songs = tracks.slice(o.offset, o.offset + o.limit).map(song);
    if (Array.isArray(j.playlist.trackIds)) {
      const ids = j.playlist.trackIds.slice(o.offset, o.offset + o.limit).map((t) => t.id);
      const byId = new Map(tracks.map((s) => [s.id, song(s)]));
      const missing = ids.filter((tid) => !byId.has(tid));
      for (const s of await songsByIds(missing, cookie)) byId.set(s.id, s);
      songs = ids.map((tid) => byId.get(tid)).filter(Boolean);
    }
    return { id: j.playlist.id, name: j.playlist.name, count: songs.length, total: j.playlist.trackCount ?? tracks.length, songs };
  }
  if (cmd === 'artist' && /^\d+$/.test(String(rest[0] || ''))) {
    const { o, pos } = parseOpts(rest, 50);
    const id = +pos[0];
    let j = await weapiPost(`v1/artist/${id}`, {}, cookie);
    let list = j.hotSongs || [];
    const name = (j.artist && j.artist.name) || '';
    if (!list.length) {
      j = await weapiPost('artist/top/song', { id }, cookie);
      list = j.songs || [];
    }
    const songs = list.slice(o.offset, o.offset + o.limit).map(song);
    return { id, name, count: songs.length, total: list.length, songs };
  }
  if (cmd === 'podcast' && /^\d+$/.test(String(rest[0] || ''))) {
    const { o, pos } = parseOpts(rest, 30);
    const id = +pos[0];
    const j = await weapiPost('dj/program/byradio', { radioId: id, limit: o.limit, offset: o.offset, asc: false }, cookie);
    const progs = j.programs || [];
    const songs = progs
      .filter((p) => p.mainSong && p.mainSong.id)
      .map((p) => ({ ...song(p.mainSong), programId: p.id, program: p.name || '' }));
    return { id, name: progs[0]?.radio?.name || String(id), count: songs.length, total: j.count ?? progs.length, songs };
  }
  if (cmd === 'play-ids' && rest[0]) {
    const ids = String(rest[0]).split(',').map(Number).filter((n) => Number.isSafeInteger(n) && n > 0);
    const songs = await songsByIds(ids, cookie);
    return { count: songs.length, total: ids.length, start: 1, songs };
  }
  if (cmd === 'myplaylists') {
    const { o } = parseOpts(rest, 100);
    const uid = await getUid(cookie);
    const j = await weapiPost('user/playlist', { uid, limit: o.offset + o.limit, includeVideo: true }, cookie);
    const list = j.playlist || [];
    const page = list.slice(o.offset, o.offset + o.limit);
    return {
      count: page.length,
      total: j.total ?? j.count ?? list.length,
      playlists: page.map((p) => ({
        id: p.id, name: p.name, count: p.trackCount,
        cover: p.coverImgUrl || '', special: p.specialType || 0, sub: p.subscribed === true,
      })),
    };
  }
  return fallbackExec(args, cookie);
}

const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', (line) => {
  if (!line.trim()) return;
  let req;
  try {
    req = JSON.parse(line);
  } catch {
    return;
  }
  const id = req.id;
  dispatch(Array.isArray(req.args) ? req.args : [], String(req.cookie || ''))
    .then((data) => {
      process.stdout.write(JSON.stringify({ id, ok: true, data }) + '\n');
    })
    .catch((err) => {
      process.stdout.write(JSON.stringify({ id, ok: false, error: err?.message || String(err) }) + '\n');
    });
});
rl.on('close', () => process.exit(0));
