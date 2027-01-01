// EGAF Virtual `mpv` JSON-IPC & One-Shot Audio Bridge for Web Projection (Node 18+/22+).
// Speaks standard `mpv --input-ipc-server=<sock>` JSON IPC (`loadfile`, `loadlist` M3U8,
// `playlist-*`, `seek`, `get_property`, `set_property`, `quit`) plus one-shot CLI file
// playback, forwarding audio streams over loopback IPC to `egaf-web-server.mjs` so music,
// podcasts, and voice notes play directly inside connected Web browsers with zero server
// sound-card or native `mpv` dependency.

import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';

let ipcServerPath = '';
let initialVolume = 75;
let loopPlaylist = 'no';
let idleMode = false;
const positionalFiles = [];

for (let i = 2; i < process.argv.length; i++) {
  const arg = process.argv[i];
  if (arg.startsWith('--input-ipc-server=')) {
    ipcServerPath = arg.slice('--input-ipc-server='.length).trim();
  } else if (arg === '--input-ipc-server' && process.argv[i + 1]) {
    ipcServerPath = process.argv[++i].trim();
  } else if (arg.startsWith('--volume=')) {
    const v = Number(arg.slice('--volume='.length));
    if (Number.isFinite(v)) initialVolume = Math.max(0, Math.min(130, v));
  } else if (arg.startsWith('--loop-playlist=')) {
    loopPlaylist = arg.slice('--loop-playlist='.length).trim() || 'inf';
  } else if (arg === '--loop-playlist') {
    loopPlaylist = 'inf';
  } else if (arg === '--idle' || arg === '--idle=yes' || arg === '--idle=once') {
    idleMode = true;
  } else if (!arg.startsWith('-')) {
    positionalFiles.push(arg);
  }
}

const gatewayPort = Number(process.env.EGAF_IPC_PORT || 0);
const gatewaySecret = process.env.EGAF_IPC_SECRET || '';
const channelId = ipcServerPath
  ? path.basename(ipcServerPath).replace(/[^a-zA-Z0-9_.-]/g, '_')
  : `oneshot-${process.pid}`;

const state = {
  playlist: [],     // [{ filename, title, duration }]
  playlistPos: -1,
  paused: true,
  timePos: 0,
  duration: 0,
  volume: initialVolume,
  muted: false,
  speed: 1.0,
  af: '',
  shuffle: false,
  loopPlaylist,
  loopFile: false,
  prefetchPlaylist: false,
  eofReached: false,
  playSeq: 0,
  seekSeq: 0,
  wallAnchorMs: Date.now(),
  posAnchorSec: 0,
  browserActive: false,
  browserReportedAt: 0,
};

let gatewaySock = null;
let gatewayAuthed = false;
let localIpcServer = null;
const ipcClients = new Set();

function parseM3uFile(filePath) {
  let raw = '';
  try {
    raw = fs.readFileSync(filePath, 'utf8');
  } catch {
    return [];
  }
  const dir = path.dirname(filePath);
  const out = [];
  let pendingTitle = '';
  let pendingDur = 0;
  for (const rawLine of raw.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line) continue;
    if (line.startsWith('#EXTINF:')) {
      const rest = line.slice(8);
      const comma = rest.indexOf(',');
      if (comma >= 0) {
        const d = parseFloat(rest.slice(0, comma));
        pendingDur = Number.isFinite(d) && d > 0 ? d : 0;
        pendingTitle = rest.slice(comma + 1).trim();
      } else {
        pendingTitle = rest.trim();
      }
      continue;
    }
    if (line.startsWith('#')) continue;
    const target = /^https?:\/\//i.test(line) || path.isAbsolute(line)
      ? line
      : path.resolve(dir, line);
    out.push({
      filename: target,
      title: pendingTitle || path.basename(target),
      duration: pendingDur,
    });
    pendingTitle = '';
    pendingDur = 0;
  }
  return out;
}

function currentTrack() {
  if (state.playlistPos >= 0 && state.playlistPos < state.playlist.length) {
    return state.playlist[state.playlistPos];
  }
  return null;
}

function effectiveTimePos() {
  const tr = currentTrack();
  if (!tr) return 0;
  if (state.paused) return state.timePos;
  // If browser reported recently (< 1.8s), interpolate smoothly between browser ticks;
  // if no browser tab is actively playing yet, advance a synthetic clock so progress never stalls.
  const dt = Math.max(0, (Date.now() - state.wallAnchorMs) / 1000) * state.speed;
  const est = state.posAnchorSec + dt;
  return state.duration > 0 ? Math.min(state.duration, est) : est;
}

function syncClockAnchor(pos) {
  const clean = Math.max(0, Number(pos) || 0);
  state.timePos = clean;
  state.posAnchorSec = clean;
  state.wallAnchorMs = Date.now();
}

function sendGatewayPacket(obj) {
  if (!gatewaySock || gatewaySock.destroyed || !gatewaySock.writable) return;
  const body = Buffer.from(JSON.stringify(obj), 'utf8');
  const hdr = Buffer.allocUnsafe(5);
  hdr[0] = 3; // Packet type 3 = Virtual MPV Media Bridge
  hdr.writeUInt32LE(body.length, 1);
  gatewaySock.write(hdr);
  gatewaySock.write(body);
}

function pushMediaState(reason = 'update') {
  if (!gatewayAuthed) return;
  const tr = currentTrack();
  sendGatewayPacket({
    op: 'mpv_state',
    channel: channelId,
    reason,
    active: Boolean(tr),
    src: tr ? tr.filename : '',
    title: tr ? tr.title : '',
    paused: state.paused,
    timePos: effectiveTimePos(),
    duration: state.duration || (tr ? tr.duration || 0 : 0),
    volume: state.volume,
    muted: state.muted,
    speed: state.speed,
    af: state.af,
    playlistPos: state.playlistPos,
    playlistCount: state.playlist.length,
    playSeq: state.playSeq,
    seekSeq: state.seekSeq,
  });
}

function selectTrack(idx, autoPlay = !state.paused) {
  if (idx < 0 || idx >= state.playlist.length) {
    state.playlistPos = -1;
    state.paused = true;
    syncClockAnchor(0);
    state.duration = 0;
    state.eofReached = true;
    pushMediaState('stop');
    if (!idleMode && !ipcServerPath) shutdown(0);
    return;
  }
  state.playlistPos = idx;
  const tr = state.playlist[idx];
  syncClockAnchor(0);
  state.duration = tr.duration > 0 ? tr.duration : 0;
  state.eofReached = false;
  state.paused = !autoPlay;
  state.playSeq += 1;
  pushMediaState('track');
}

function advanceTrackOnEof() {
  if (!state.playlist.length) return;
  if (state.loopFile) {
    selectTrack(state.playlistPos, true);
    return;
  }
  const next = state.playlistPos + 1;
  if (next < state.playlist.length) {
    selectTrack(next, true);
  } else if (state.loopPlaylist === 'inf' || state.loopPlaylist === 'yes' || state.loopPlaylist === 'force') {
    selectTrack(0, true);
  } else {
    state.paused = true;
    state.eofReached = true;
    if (state.duration > 0) syncClockAnchor(state.duration);
    pushMediaState('eof');
    if (!idleMode && !ipcServerPath) {
      shutdown(0);
    }
  }
}

function handleBrowserMediaEvent(msg) {
  if (!msg || typeof msg !== 'object') return;
  state.browserActive = true;
  state.browserReportedAt = Date.now();
  switch (msg.ev) {
    case 'progress': {
      if (typeof msg.playSeq === 'number' && msg.playSeq !== state.playSeq) return;
      if (typeof msg.duration === 'number' && Number.isFinite(msg.duration) && msg.duration > 0) {
        state.duration = msg.duration;
        const tr = currentTrack();
        if (tr) tr.duration = msg.duration;
      }
      if (typeof msg.timePos === 'number' && Number.isFinite(msg.timePos) && msg.timePos >= 0) {
        syncClockAnchor(msg.timePos);
      }
      if (typeof msg.paused === 'boolean') {
        state.paused = msg.paused;
      }
      break;
    }
    case 'ended': {
      if (typeof msg.playSeq === 'number' && msg.playSeq !== state.playSeq) return;
      advanceTrackOnEof();
      break;
    }
    case 'action': {
      if (msg.action === 'play') {
        syncClockAnchor(effectiveTimePos());
        state.paused = false;
        pushMediaState('play');
      } else if (msg.action === 'pause') {
        syncClockAnchor(effectiveTimePos());
        state.paused = true;
        pushMediaState('pause');
      } else if (msg.action === 'toggle') {
        syncClockAnchor(effectiveTimePos());
        state.paused = !state.paused;
        pushMediaState(state.paused ? 'pause' : 'play');
      } else if (msg.action === 'next') {
        if (state.playlist.length > 0) {
          const next = (state.playlistPos + 1) % state.playlist.length;
          selectTrack(next, true);
        }
      } else if (msg.action === 'prev') {
        if (state.playlist.length > 0) {
          const prev = (state.playlistPos - 1 + state.playlist.length) % state.playlist.length;
          selectTrack(prev, true);
        }
      } else if (msg.action === 'seek' && typeof msg.timePos === 'number') {
        syncClockAnchor(msg.timePos);
        state.seekSeq += 1;
        pushMediaState('seek');
      }
      break;
    }
  }
}

function connectGateway() {
  if (!gatewayPort) return;
  const sock = net.createConnection({ host: '127.0.0.1', port: gatewayPort });
  sock.setNoDelay(true);
  gatewaySock = sock;
  let buf = Buffer.alloc(0);

  sock.on('connect', () => {
    gatewayAuthed = true;
    sendGatewayPacket({
      op: 'mpv_hello',
      secret: gatewaySecret,
      channel: channelId,
    });
    if (currentTrack()) pushMediaState('track');
  });

  sock.on('data', (chunk) => {
    buf = buf.length ? Buffer.concat([buf, chunk]) : chunk;
    while (buf.length >= 5) {
      const ptype = buf[0];
      const plen = buf.readUInt32LE(1);
      if (plen > 4 * 1024 * 1024) { sock.destroy(); return; }
      if (buf.length < 5 + plen) break;
      const payload = buf.subarray(5, 5 + plen);
      buf = buf.subarray(5 + plen);
      if (ptype === 3) {
        try {
          handleBrowserMediaEvent(JSON.parse(payload.toString('utf8')));
        } catch { /* ignore */ }
      }
    }
  });

  sock.on('close', () => {
    gatewayAuthed = false;
    gatewaySock = null;
    setTimeout(connectGateway, 1000).unref();
  });
  sock.on('error', () => {
    try { sock.destroy(); } catch { /* ignore */ }
  });
}

function getProperty(prop) {
  const tr = currentTrack();
  switch (prop) {
    case 'pause': return state.paused;
    case 'time-pos':
    case 'playback-time': return tr ? effectiveTimePos() : 0;
    case 'duration': return state.duration || (tr ? tr.duration || 0 : 0);
    case 'percent-pos': {
      const d = state.duration || (tr ? tr.duration || 0 : 0);
      return d > 0 ? Math.min(100, (effectiveTimePos() / d) * 100) : 0;
    }
    case 'volume': return state.volume;
    case 'mute': return state.muted;
    case 'speed': return state.speed;
    case 'af': return state.af;
    case 'shuffle': return state.shuffle;
    case 'loop-playlist': return state.loopPlaylist;
    case 'loop-file': return state.loopFile;
    case 'prefetch-playlist': return state.prefetchPlaylist;
    case 'playlist-pos':
    case 'playlist-pos-1':
      return prop === 'playlist-pos-1'
        ? (state.playlistPos >= 0 ? state.playlistPos + 1 : 0)
        : state.playlistPos;
    case 'playlist-count': return state.playlist.length;
    case 'playlist':
      return state.playlist.map((it, idx) => ({
        filename: it.filename,
        title: it.title,
        id: idx + 1,
        current: idx === state.playlistPos,
        playing: idx === state.playlistPos && !state.paused,
      }));
    case 'path':
    case 'stream-open-filename': return tr ? tr.filename : null;
    case 'filename': return tr ? path.basename(tr.filename) : null;
    case 'media-title': return tr ? tr.title : null;
    case 'idle-active': return !tr;
    case 'core-idle': return !tr || state.paused;
    case 'eof-reached': return state.eofReached;
    case 'seeking': return false;
    case 'paused-for-cache': return false;
    default: return null;
  }
}

function setProperty(prop, val) {
  switch (prop) {
    case 'pause': {
      const next = val === true || val === 'yes';
      if (state.paused !== next) {
        syncClockAnchor(effectiveTimePos());
        state.paused = next;
        if (!next && state.playlistPos < 0 && state.playlist.length > 0) {
          selectTrack(0, true);
        } else {
          pushMediaState(next ? 'pause' : 'play');
        }
      }
      return true;
    }
    case 'volume': {
      const v = Number(val);
      if (Number.isFinite(v)) {
        state.volume = Math.max(0, Math.min(130, v));
        pushMediaState('volume');
      }
      return true;
    }
    case 'mute':
      state.muted = val === true || val === 'yes';
      pushMediaState('mute');
      return true;
    case 'speed': {
      const sp = Number(val);
      if (Number.isFinite(sp) && sp > 0) {
        syncClockAnchor(effectiveTimePos());
        state.speed = Math.max(0.25, Math.min(4.0, sp));
        pushMediaState('speed');
      }
      return true;
    }
    case 'af':
      state.af = String(val ?? '');
      pushMediaState('af');
      return true;
    case 'shuffle':
      state.shuffle = val === true || val === 'yes';
      return true;
    case 'loop-playlist':
      state.loopPlaylist = val === true ? 'inf' : (val === false ? 'no' : String(val || 'no'));
      return true;
    case 'loop-file':
      state.loopFile = val === true || val === 'yes' || val === 'inf';
      return true;
    case 'prefetch-playlist':
      state.prefetchPlaylist = Boolean(val);
      return true;
    case 'playlist-pos': {
      const idx = Number(val);
      if (Number.isInteger(idx) && idx >= 0 && idx < state.playlist.length) {
        selectTrack(idx, !state.paused);
      }
      return true;
    }
    case 'time-pos': {
      const t = Number(val);
      if (Number.isFinite(t)) {
        syncClockAnchor(Math.max(0, t));
        state.seekSeq += 1;
        pushMediaState('seek');
      }
      return true;
    }
    default:
      return true;
  }
}

function shufflePlaylistInPlace() {
  if (state.playlist.length <= 1) return;
  const cur = currentTrack();
  for (let i = state.playlist.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    const tmp = state.playlist[i];
    state.playlist[i] = state.playlist[j];
    state.playlist[j] = tmp;
  }
  if (cur) {
    state.playlistPos = state.playlist.indexOf(cur);
  }
}

function executeMpvCommand(cmd) {
  if (!Array.isArray(cmd) || !cmd.length) return { error: 'invalid parameter' };
  const op = String(cmd[0]);
  switch (op) {
    case 'get_property':
    case 'get_property_string': {
      const val = getProperty(String(cmd[1] || ''));
      if (val === undefined) return { error: 'property unavailable' };
      return { data: op === 'get_property_string' && val != null ? String(val) : val, error: 'success' };
    }
    case 'set_property':
    case 'set_property_string':
      setProperty(String(cmd[1] || ''), cmd[2]);
      return { data: null, error: 'success' };
    case 'cycle': {
      const p = String(cmd[1] || '');
      if (p === 'pause') setProperty('pause', !state.paused);
      else if (p === 'mute') setProperty('mute', !state.muted);
      return { data: null, error: 'success' };
    }
    case 'loadfile': {
      const target = String(cmd[1] || '').trim();
      const mode = String(cmd[2] || 'replace');
      if (!target) return { error: 'invalid parameter' };
      const item = { filename: target, title: path.basename(target), duration: 0 };
      if (mode === 'append') {
        state.playlist.push(item);
        if (state.playlistPos < 0) state.playlistPos = 0;
      } else if (mode === 'append-play') {
        state.playlist.push(item);
        if (state.playlistPos < 0 || state.paused) {
          selectTrack(state.playlist.length - 1, true);
        }
      } else {
        state.playlist = [item];
        selectTrack(0, !state.paused);
      }
      return { data: null, error: 'success' };
    }
    case 'loadlist': {
      const listPath = String(cmd[1] || '').trim();
      const mode = String(cmd[2] || 'replace');
      const items = parseM3uFile(listPath);
      if (!items.length) return { error: 'error loading file' };
      if (mode === 'append' || mode === 'append-play') {
        const wasEmpty = state.playlist.length === 0;
        state.playlist.push(...items);
        if (wasEmpty) {
          state.playlistPos = 0;
          if (mode === 'append-play') selectTrack(0, true);
        }
      } else {
        state.playlist = items;
        selectTrack(0, !state.paused);
      }
      return { data: null, error: 'success' };
    }
    case 'playlist-clear': {
      const cur = currentTrack();
      state.playlist = cur ? [cur] : [];
      state.playlistPos = cur ? 0 : -1;
      return { data: null, error: 'success' };
    }
    case 'playlist-remove': {
      const arg = cmd[1];
      const idx = arg === 'current' ? state.playlistPos : Number(arg);
      if (Number.isInteger(idx) && idx >= 0 && idx < state.playlist.length) {
        state.playlist.splice(idx, 1);
        if (!state.playlist.length) {
          selectTrack(-1, false);
        } else if (idx < state.playlistPos) {
          state.playlistPos -= 1;
        } else if (idx === state.playlistPos) {
          selectTrack(Math.min(idx, state.playlist.length - 1), !state.paused);
        }
      }
      return { data: null, error: 'success' };
    }
    case 'playlist-move': {
      const i1 = Number(cmd[1]);
      const i2 = Number(cmd[2]);
      if (Number.isInteger(i1) && Number.isInteger(i2)
          && i1 >= 0 && i1 < state.playlist.length
          && i2 >= 0 && i2 <= state.playlist.length && i1 !== i2) {
        const cur = currentTrack();
        const [moved] = state.playlist.splice(i1, 1);
        const dest = i2 > i1 ? i2 - 1 : i2;
        state.playlist.splice(Math.max(0, Math.min(state.playlist.length, dest)), 0, moved);
        if (cur) state.playlistPos = state.playlist.indexOf(cur);
      }
      return { data: null, error: 'success' };
    }
    case 'playlist-shuffle':
      shufflePlaylistInPlace();
      return { data: null, error: 'success' };
    case 'playlist-next':
      if (state.playlistPos + 1 < state.playlist.length) {
        selectTrack(state.playlistPos + 1, true);
      } else if (state.loopPlaylist === 'inf') {
        selectTrack(0, true);
      }
      return { data: null, error: 'success' };
    case 'playlist-prev':
      if (state.playlistPos > 0) {
        selectTrack(state.playlistPos - 1, true);
      }
      return { data: null, error: 'success' };
    case 'seek': {
      const val = Number(cmd[1] || 0);
      const mode = String(cmd[2] || 'relative');
      const base = mode.startsWith('absolute') ? val : effectiveTimePos() + val;
      const clamped = state.duration > 0 ? Math.min(state.duration, Math.max(0, base)) : Math.max(0, base);
      syncClockAnchor(clamped);
      state.eofReached = false;
      state.seekSeq += 1;
      pushMediaState('seek');
      return { data: null, error: 'success' };
    }
    case 'stop':
      state.playlist = [];
      selectTrack(-1, false);
      return { data: null, error: 'success' };
    case 'quit':
      setImmediate(() => shutdown(0));
      return { data: null, error: 'success' };
    default:
      return { data: null, error: 'success' };
  }
}

function shutdown(code = 0) {
  if (gatewayAuthed) {
    try {
      sendGatewayPacket({ op: 'mpv_bye', channel: channelId });
    } catch { /* ignore */ }
  }
  for (const c of ipcClients) {
    try { c.end(); c.destroy(); } catch { /* ignore */ }
  }
  ipcClients.clear();
  if (localIpcServer) {
    try { localIpcServer.close(); } catch { /* ignore */ }
    localIpcServer = null;
  }
  if (ipcServerPath && process.platform !== 'win32') {
    try {
      if (fs.existsSync(ipcServerPath)) fs.unlinkSync(ipcServerPath);
    } catch { /* ignore */ }
  }
  setTimeout(() => process.exit(code), 20).unref();
}

connectGateway();

if (ipcServerPath) {
  if (process.platform !== 'win32') {
    try {
      if (fs.existsSync(ipcServerPath)) fs.unlinkSync(ipcServerPath);
      fs.mkdirSync(path.dirname(ipcServerPath), { recursive: true });
    } catch { /* ignore */ }
  }
  localIpcServer = net.createServer((sock) => {
    ipcClients.add(sock);
    sock.setEncoding('utf8');
    let buf = '';
    sock.on('data', (chunk) => {
      buf += chunk;
      let nl;
      while ((nl = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        if (!line) continue;
        let req;
        try { req = JSON.parse(line); } catch { continue; }
        const res = executeMpvCommand(req.command);
        if (req.request_id !== undefined) {
          res.request_id = req.request_id;
        }
        try { sock.write(JSON.stringify(res) + '\n'); } catch { /* ignore */ }
      }
    });
    sock.on('close', () => ipcClients.delete(sock));
    sock.on('error', () => ipcClients.delete(sock));
  });
  localIpcServer.listen(ipcServerPath, () => {
    if (process.platform !== 'win32') {
      try { fs.chmodSync(ipcServerPath, 0o600); } catch { /* ignore */ }
    }
  });
}

if (positionalFiles.length > 0) {
  state.playlist = positionalFiles.map((f) => ({
    filename: path.isAbsolute(f) || /^https?:\/\//i.test(f) ? f : path.resolve(f),
    title: path.basename(f),
    duration: 0,
  }));
  // Wait briefly for gateway socket connect so initial track pushes immediately
  setTimeout(() => {
    selectTrack(0, true);
  }, gatewayPort ? 35 : 0);
}

// Synthetic fallback EOF timer when no browser tab has reported audio duration yet
setInterval(() => {
  const tr = currentTrack();
  if (!tr || state.paused) return;
  const freshBrowser = state.browserActive && (Date.now() - state.browserReportedAt < 4000);
  if (!freshBrowser && state.duration > 0 && effectiveTimePos() >= state.duration) {
    advanceTrackOnEof();
  }
}, 500).unref();

process.on('SIGINT', () => shutdown(0));
process.on('SIGTERM', () => shutdown(0));
