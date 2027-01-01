// EGAF HiDPI <canvas> 2D Multi-Surface Window Compositor + `EGF1` Binary Bus
// + 0ms Optimistic Scroll + Native IME + Browser Host Capability Bridge.
(() => {
  'use strict';

  const cfg = window.__EGAF_BOOT__ || {};
  const appSlug = cfg.app || '';
  const canvas = document.getElementById('egaf-stage');
  const ctx = canvas.getContext('2d', { alpha: false, desynchronized: false });
  const ime = document.getElementById('egaf-ime');
  const statusEl = document.getElementById('egaf-status');
  const fileInput = document.getElementById('egaf-file-input');
  const fileBar = document.getElementById('egaf-file-bar');
  const filePromptEl = document.getElementById('egaf-file-prompt');
  const filePickBtn = document.getElementById('egaf-file-pick-btn');
  const fileCancelBtn = document.getElementById('egaf-file-cancel-btn');
  const audioPill = document.getElementById('egaf-audio-pill');
  const faviconEl = document.getElementById('egaf-favicon');
  const defaultFaviconHref = faviconEl ? faviconEl.getAttribute('href') : '/_egaf/icon.svg';

  const SANS_FALLBACK = '"PragmataPro", "LXGW WenKai", "霞鹜文楷", "PingFang SC", -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif';
  const MONO_FALLBACK = '"PragmataPro", "LXGW WenKai Mono", "霞鹜文楷等宽", "JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, Consolas, monospace';
  const MONO_RE = /mono|code|consolas|menlo|courier|pragmata|sarasa|iosevka/i;
  const utf8Decoder = new TextDecoder('utf-8');
  const DEVICE_PREFS_KEY = `egaf:device-prefs:${appSlug || 'default'}`;
  const TAB_ID_KEY = 'egaf:tab-id';

  const surfaces = new Map(); // sid (0 = base, 1..255 = floating popups) -> Surface
  const fontSpecCache = new Map();
  const fontCssCache = new Map();
  const colorStrCache = new Map();
  const imageCache = new Map(); // src -> { img, ready, failed }

  let paintScheduled = false;
  let bgColor = window.matchMedia && window.matchMedia('(prefers-color-scheme: light)').matches
    ? '#f6f7f9'
    : '#14171f';

  let vw = Math.max(240, Math.round(window.innerWidth));
  let vh = Math.max(180, Math.round(window.innerHeight));
  let vpOffX = 0;
  let vpOffY = 0;
  let dpr = Math.max(1, window.devicePixelRatio || 1);

  let ws = null;
  let myCid = 0;
  let activeFileReq = null;
  let lastSyncedClipboard = null;
  let reconnectDelay = 250;
  let reconnectTimer = null;
  let composing = false;
  let imeActive = false;
  let pointerDownBtn = null;
  let activePointerId = null;
  let touchState = null;
  let baseDocTitle = document.title || `${appSlug || 'EGAF'} · EGAF`;
  let unreadAlertCount = 0;
  let suppressHashEcho = false;
  let lastKnownHash = location.hash || '';
  let deferredInstallPrompt = null;

  function isStandalonePwa() {
    return Boolean(
      (window.matchMedia && window.matchMedia('(display-mode: standalone)').matches)
      || (window.matchMedia && window.matchMedia('(display-mode: window-controls-overlay)').matches)
      || window.navigator.standalone === true
    );
  }

  function getOrCreateTabId() {
    try {
      let tid = sessionStorage.getItem(TAB_ID_KEY);
      if (tid && /^t_[a-zA-Z0-9_-]{6,40}$/.test(tid)) return tid;
      const bytes = new Uint8Array(8);
      if (window.crypto && window.crypto.getRandomValues) {
        window.crypto.getRandomValues(bytes);
      } else {
        for (let i = 0; i < 8; i++) bytes[i] = Math.floor(Math.random() * 256);
      }
      const hex = Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
      tid = `t_${Date.now().toString(36)}_${hex}`;
      sessionStorage.setItem(TAB_ID_KEY, tid);
      return tid;
    } catch {
      return `t_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 10)}`;
    }
  }

  const tabSessionId = getOrCreateTabId();

  function readDevicePrefs() {
    try {
      const raw = localStorage.getItem(DEVICE_PREFS_KEY);
      if (!raw) return {};
      const parsed = JSON.parse(raw);
      return parsed && typeof parsed === 'object' ? parsed : {};
    } catch {
      return {};
    }
  }

  function writeDevicePrefs(patch) {
    if (!patch || typeof patch !== 'object') return;
    try {
      const cur = readDevicePrefs();
      const next = { ...cur };
      if (typeof patch.theme === 'string') {
        if (patch.theme) next.theme = patch.theme;
        else delete next.theme;
      }
      if (typeof patch.fontPreset === 'string') {
        if (patch.fontPreset) next.fontPreset = patch.fontPreset;
        else delete next.fontPreset;
      }
      if (patch.uiScale === 'auto' || patch.uiScale === null) {
        delete next.uiScale;
      } else if (typeof patch.uiScale === 'number' && patch.uiScale >= 0.5 && patch.uiScale <= 3.0) {
        next.uiScale = Math.round(patch.uiScale * 1000) / 1000;
      }
      localStorage.setItem(DEVICE_PREFS_KEY, JSON.stringify(next));
    } catch { /* private browsing quota */ }
  }

  function makeRootGroup() {
    return {
      gid: 0, parent: 0, z: 0, vis: true, tx: 0, ty: 0, sc: 1, op: 1, clip: null,
      wVis: true, wTx: 0, wTy: 0, wSc: 1, wOp: 1, wClip: null, wZOff: 0, rev: 0,
    };
  }

  function ensureSurface(sid) {
    let s = surfaces.get(sid);
    if (!s) {
      const groups = new Map();
      groups.set(0, makeRootGroup());
      s = {
        sid,
        visible: sid === 0,
        modal: false,
        shadow: sid !== 0,
        z: 0,
        x: 0,
        y: 0,
        w: vw,
        h: vh,
        rad: 0,
        scrim: '',
        bg: bgColor,
        groups,
        items: new Map(),
        drawList: [],
        scrollZones: [],
        optimisticGids: new Map(), // gid -> { tx, ty, until }
        orderDirty: false,
        groupsDirty: true,
        resolveGen: 1,
      };
      surfaces.set(sid, s);
    }
    return s;
  }

  function clearSurfaceScene(s) {
    s.groups.clear();
    s.groups.set(0, makeRootGroup());
    s.items.clear();
    s.drawList.length = 0;
    s.scrollZones.length = 0;
    s.optimisticGids.clear();
    s.orderDirty = false;
    s.groupsDirty = true;
  }

  function resetAllSurfaces() {
    surfaces.clear();
    ensureSurface(0);
  }

  function syncCanvasBackingStore() {
    const vv = window.visualViewport;
    const rawW = vv ? vv.width : window.innerWidth;
    const rawH = vv ? vv.height : window.innerHeight;
    vpOffX = vv ? Math.max(0, Math.round(vv.offsetLeft || 0)) : 0;
    vpOffY = vv ? Math.max(0, Math.round(vv.offsetTop || 0)) : 0;
    vw = Math.max(240, Math.round(rawW));
    vh = Math.max(180, Math.round(rawH));
    dpr = Math.max(1, window.devicePixelRatio || 1);
    canvas.style.left = `${vpOffX}px`;
    canvas.style.top = `${vpOffY}px`;
    canvas.style.width = `${vw}px`;
    canvas.style.height = `${vh}px`;
    const pw = Math.round(vw * dpr);
    const ph = Math.round(vh * dpr);
    const base = ensureSurface(0);
    base.w = vw;
    base.h = vh;
    if (canvas.width !== pw || canvas.height !== ph) {
      canvas.width = pw;
      canvas.height = ph;
      requestPaint();
    }
  }

  function applyDocumentTitle() {
    document.title = unreadAlertCount > 0
      ? `(${unreadAlertCount}) ${baseDocTitle}`
      : baseDocTitle;
  }

  function updateFaviconBadge(count) {
    if (!faviconEl) return;
    if (count <= 0) {
      faviconEl.setAttribute('href', defaultFaviconHref);
      return;
    }
    try {
      const fc = document.createElement('canvas');
      fc.width = 64;
      fc.height = 64;
      const fctx = fc.getContext('2d');
      fctx.fillStyle = '#181f2e';
      fctx.beginPath();
      fctx.roundRect(0, 0, 64, 64, 14);
      fctx.fill();
      fctx.fillStyle = '#3b82f6';
      fctx.fillRect(10, 14, 44, 4);
      fctx.fillStyle = '#eef2f8';
      fctx.font = 'bold 24px -apple-system, BlinkMacSystemFont, sans-serif';
      fctx.textAlign = 'center';
      fctx.textBaseline = 'middle';
      const label = (appSlug || 'EG').replace(/^egaf-/, '').slice(0, 2).toUpperCase() || 'EG';
      fctx.fillText(label, 32, 39);
      fctx.fillStyle = '#ef4444';
      fctx.beginPath();
      fctx.arc(52, 12, 11, 0, Math.PI * 2);
      fctx.fill();
      fctx.fillStyle = '#ffffff';
      fctx.font = 'bold 13px sans-serif';
      fctx.fillText(count > 9 ? '9+' : String(count), 52, 13);
      faviconEl.setAttribute('href', fc.toDataURL('image/png'));
    } catch { /* fallback to title counter */ }
  }

  function setStatus(text) {
    if (!statusEl) return;
    if (!text) {
      statusEl.textContent = '';
      statusEl.style.display = 'none';
    } else {
      statusEl.textContent = text;
      statusEl.style.display = 'block';
    }
  }

  function rgbaCss(r, g, b, aByte, opByte) {
    const effA = opByte === 255 ? aByte : ((aByte * opByte + 127) / 255) | 0;
    if (effA <= 0) return '';
    const key = ((r << 24) | (g << 16) | (b << 8) | effA) >>> 0;
    let hit = colorStrCache.get(key);
    if (hit !== undefined) return hit;
    if (colorStrCache.size > 4096) colorStrCache.clear();
    hit = effA >= 255
      ? `rgb(${r},${g},${b})`
      : `rgba(${r},${g},${b},${(effA / 255).toFixed(3)})`;
    colorStrCache.set(key, hit);
    return hit;
  }

  function resolveFontStack(raw) {
    if (!raw) return SANS_FALLBACK;
    const hit = fontSpecCache.get(raw);
    if (hit) return hit;
    if (raw === 'tabular') {
      fontSpecCache.set(raw, SANS_FALLBACK);
      return SANS_FALLBACK;
    }
    const parts = raw
      .split(',')
      .map((s) => s.trim().replace(/@[0-9.]+$/, '').replace(/^["']|["']$/g, '').trim())
      .filter(Boolean)
      .map((name) => (/^(sans-serif|serif|monospace|system-ui|ui-monospace|-apple-system)$/i.test(name)
        ? name
        : `"${name}"`));
    const isMono = MONO_RE.test(raw);
    const out = parts.length
      ? `${parts.join(', ')}, ${isMono ? MONO_FALLBACK : SANS_FALLBACK}`
      : (isMono ? MONO_FALLBACK : SANS_FALLBACK);
    fontSpecCache.set(raw, out);
    return out;
  }

  function buildCanvasFont(it, wt, sz, rawFont) {
    const qSz = Math.round(sz * 4) / 4;
    const key = `${it ? 'i' : 'n'}|${wt}|${qSz}|${rawFont || ''}`;
    let hit = fontCssCache.get(key);
    if (hit) return hit;
    if (fontCssCache.size > 1024) fontCssCache.clear();
    hit = `${it ? 'italic ' : ''}${wt} ${qSz}px ${resolveFontStack(rawFont)}`;
    fontCssCache.set(key, hit);
    return hit;
  }

  function intersectClip(a, b) {
    if (!a) return b;
    if (!b) return a;
    const x1 = Math.max(a[0], b[0]);
    const y1 = Math.max(a[1], b[1]);
    const x2 = Math.min(a[0] + a[2], b[0] + b[2]);
    const y2 = Math.min(a[1] + a[3], b[1] + b[3]);
    return [x1, y1, Math.max(0, x2 - x1), Math.max(0, y2 - y1)];
  }

  function resolveSurfaceGroupOne(s, g, gen) {
    const root = s.groups.get(0);
    if (!g || g.gid === 0) return root;
    if (g.rev === gen) return g;
    g.rev = gen;
    const p = resolveSurfaceGroupOne(s, s.groups.get(g.parent) || root, gen);
    g.wVis = p.wVis && g.vis && g.op > 0.001;
    let wClip = p.wClip;
    if (g.clip) {
      const scClip = [
        p.wTx + p.wSc * g.clip[0],
        p.wTy + p.wSc * g.clip[1],
        p.wSc * g.clip[2],
        p.wSc * g.clip[3],
      ];
      wClip = intersectClip(wClip, scClip);
    }
    if (wClip && (wClip[2] <= 0.05 || wClip[3] <= 0.05)) g.wVis = false;
    g.wClip = wClip;
    g.wSc = p.wSc * g.sc;
    g.wTx = p.wTx + p.wSc * g.tx;
    g.wTy = p.wTy + p.wSc * g.ty;
    g.wOp = p.wOp * g.op;
    const prevZOff = g.wZOff;
    g.wZOff = p.wZOff + (g.z || 0);
    if (g.wZOff !== prevZOff) s.orderDirty = true;
    return g;
  }

  function resolveSurfaceGroups(s) {
    if (!s.groupsDirty) return;
    s.groupsDirty = false;
    if (!s.groups.has(0)) s.groups.set(0, makeRootGroup());
    const gen = ++s.resolveGen;
    for (const g of s.groups.values()) {
      if (g.gid !== 0) resolveSurfaceGroupOne(s, g, gen);
    }
  }

  function acquireItem(s, id, kind, gid, z, order) {
    let it = s.items.get(id);
    if (!it) {
      it = { id, kind, gid, z, order, sortKey: 0 };
      s.items.set(id, it);
      s.drawList.push(it);
      s.orderDirty = true;
      return it;
    }
    if (it.z !== z || it.order !== order || it.gid !== gid) {
      s.orderDirty = true;
    }
    it.kind = kind;
    it.gid = gid;
    it.z = z;
    it.order = order;
    return it;
  }

  function removeItem(s, id) {
    if (s.items.delete(id)) {
      s.orderDirty = true;
    }
  }

  function getImageRecord(src) {
    if (!src) return null;
    let rec = imageCache.get(src);
    if (rec) return rec;
    const img = new Image();
    img.decoding = 'async';
    rec = { img, ready: false, failed: false };
    img.onload = () => {
      rec.ready = true;
      requestPaint();
    };
    img.onerror = () => {
      rec.failed = true;
    };
    img.src = src;
    imageCache.set(src, rec);
    return rec;
  }

  // Single-pass Multi-Surface `EGF1` binary frame unpacker
  function decodeBinaryFrame(arrayBuf) {
    const u8 = new Uint8Array(arrayBuf);
    if (u8.length < 8) return;
    if (u8[0] !== 0x45 || u8[1] !== 0x47 || u8[2] !== 0x46 || u8[3] !== 0x31) return;

    const dv = new DataView(arrayBuf);
    const strBase = dv.getUint32(4, true);
    const end = Math.min(strBase, u8.length);
    const now = performance.now();
    let p = 8;
    let curSurf = ensureSurface(0);
    let touchedScene = false;

    const q6 = (off) => dv.getInt32(off, true) * 0.015625;
    const q10 = (off) => dv.getInt32(off, true) * 0.0009765625;
    const readClip = (off) => [q6(off), q6(off + 4), q6(off + 8), q6(off + 12)];
    const readStr = (sOff, sLen) => {
      if (!sLen) return '';
      return utf8Decoder.decode(u8.subarray(strBase + sOff, strBase + sOff + sLen));
    };

    while (p < end) {
      const op = u8[p];
      switch (op) {
        case 1: // CLEAR
          clearSurfaceScene(curSurf);
          touchedScene = true;
          p += 1;
          break;
        case 2: { // BG
          const col = rgbaCss(u8[p + 1], u8[p + 2], u8[p + 3], u8[p + 4], 255);
          if (col) {
            curSurf.bg = col;
            if (curSurf.sid === 0) {
              bgColor = col;
              document.body.style.backgroundColor = col;
            }
          }
          touchedScene = true;
          p += 5;
          break;
        }
        case 3: { // RM_GROUP
          const gid = dv.getUint32(p + 1, true);
          if (gid !== 0 && curSurf.groups.delete(gid)) {
            curSurf.optimisticGids.delete(gid);
            curSurf.groupsDirty = true;
            touchedScene = true;
          }
          p += 5;
          break;
        }
        case 4: { // RM_ITEM
          removeItem(curSurf, dv.getUint32(p + 1, true));
          touchedScene = true;
          p += 5;
          break;
        }
        case 5: { // GROUP
          const gid = dv.getUint32(p + 1, true);
          const parent = dv.getUint32(p + 5, true);
          const z = dv.getInt32(p + 9, true);
          const flags = u8[p + 13];
          const tx = q6(p + 14);
          const ty = q6(p + 18);
          const sc = q10(p + 22);
          const opByte = u8[p + 26];
          p += 27;
          const clip = (flags & 2) ? readClip(p) : null;
          if (flags & 2) p += 16;
          if (gid !== 0) {
            let g = curSurf.groups.get(gid);
            if (!g) {
              g = {
                gid, parent, z, vis: true, tx: 0, ty: 0, sc: 1, op: 1, clip: null,
                wVis: true, wTx: 0, wTy: 0, wSc: 1, wOp: 1, wClip: null, wZOff: 0, rev: 0,
              };
              curSurf.groups.set(gid, g);
            }
            if (g.z !== z || g.parent !== parent) curSurf.orderDirty = true;
            g.parent = parent;
            g.z = z;
            g.vis = (flags & 1) !== 0;
            const opt = curSurf.optimisticGids.get(gid);
            if (opt && opt.until > now) {
              g.tx = opt.tx;
              g.ty = opt.ty;
            } else {
              if (opt) curSurf.optimisticGids.delete(gid);
              g.tx = tx;
              g.ty = ty;
            }
            g.sc = sc;
            g.op = opByte / 255;
            g.clip = clip;
            curSurf.groupsDirty = true;
            touchedScene = true;
          }
          break;
        }
        case 6: { // BOX
          const id = dv.getUint32(p + 1, true);
          const gid = dv.getUint32(p + 5, true);
          const z = dv.getInt32(p + 9, true);
          const order = dv.getInt32(p + 13, true);
          const flags = u8[p + 17];
          const x = q6(p + 18);
          const y = q6(p + 22);
          const w = q6(p + 26);
          const h = q6(p + 30);
          const opByte = u8[p + 34];
          p += 35;

          const it = acquireItem(curSurf, id, 6, gid, z, order);
          it.x = x; it.y = y; it.w = w; it.h = h;
          it.fill = ''; it.stroke = ''; it.lw = 0;
          it.rad = null; it.clip = null; it.grad = null;

          if (flags & 1) {
            it.fill = rgbaCss(u8[p], u8[p + 1], u8[p + 2], u8[p + 3], opByte);
            p += 4;
          }
          if (flags & 2) {
            it.stroke = rgbaCss(u8[p], u8[p + 1], u8[p + 2], u8[p + 3], opByte);
            it.lw = q6(p + 4);
            p += 8;
          }
          if (flags & 4) { it.rad = q6(p); p += 4; }
          if (flags & 8) { it.rad = readClip(p); p += 16; }
          if (flags & 16) { it.clip = readClip(p); p += 16; }
          if (flags & 32) {
            const c1 = rgbaCss(u8[p], u8[p + 1], u8[p + 2], u8[p + 3], opByte) || 'transparent';
            const c2 = rgbaCss(u8[p + 4], u8[p + 5], u8[p + 6], u8[p + 7], opByte) || 'transparent';
            it.grad = { k: 1, c1, c2, x1: q6(p + 8), y1: q6(p + 12), x2: q6(p + 16), y2: q6(p + 20) };
            p += 24;
          }
          if (flags & 64) {
            const c1 = rgbaCss(u8[p], u8[p + 1], u8[p + 2], u8[p + 3], opByte) || 'transparent';
            const c2 = rgbaCss(u8[p + 4], u8[p + 5], u8[p + 6], u8[p + 7], opByte) || 'transparent';
            it.grad = { k: 2, c1, c2, px: q6(p + 8), py: q6(p + 12), pr: Math.max(0.5, q6(p + 16)) };
            p += 20;
          }
          touchedScene = true;
          break;
        }
        case 7: { // SHADOW
          const id = dv.getUint32(p + 1, true);
          const gid = dv.getUint32(p + 5, true);
          const z = dv.getInt32(p + 9, true);
          const order = dv.getInt32(p + 13, true);
          const flags = u8[p + 17];
          const x = q6(p + 18), y = q6(p + 22), w = q6(p + 26), h = q6(p + 30);
          const blur = q6(p + 34), spread = q6(p + 38);
          const opByte = u8[p + 46];
          const col = rgbaCss(u8[p + 42], u8[p + 43], u8[p + 44], u8[p + 45], opByte);
          p += 47;

          const it = acquireItem(curSurf, id, 7, gid, z, order);
          it.x = x; it.y = y; it.w = w; it.h = h;
          it.blur = blur; it.spread = spread; it.col = col;
          it.rad = null;
          if (flags & 4) { it.rad = q6(p); p += 4; }
          if (flags & 8) { it.rad = readClip(p); p += 16; }
          touchedScene = true;
          break;
        }
        case 8: { // LINE
          const id = dv.getUint32(p + 1, true);
          const gid = dv.getUint32(p + 5, true);
          const z = dv.getInt32(p + 9, true);
          const order = dv.getInt32(p + 13, true);
          const x1 = q6(p + 17), y1 = q6(p + 21), x2 = q6(p + 25), y2 = q6(p + 29);
          const opByte = u8[p + 41];
          const stroke = rgbaCss(u8[p + 33], u8[p + 34], u8[p + 35], u8[p + 36], opByte);
          const lw = q6(p + 37);
          p += 42;

          const it = acquireItem(curSurf, id, 8, gid, z, order);
          it.x1 = x1; it.y1 = y1; it.x2 = x2; it.y2 = y2;
          it.stroke = stroke; it.lw = lw;
          touchedScene = true;
          break;
        }
        case 9: { // CIRCLE
          const id = dv.getUint32(p + 1, true);
          const gid = dv.getUint32(p + 5, true);
          const z = dv.getInt32(p + 9, true);
          const order = dv.getInt32(p + 13, true);
          const flags = u8[p + 17];
          const cx = q6(p + 18), cy = q6(p + 22), r = q6(p + 26);
          const opByte = u8[p + 30];
          p += 31;

          const it = acquireItem(curSurf, id, 9, gid, z, order);
          it.cx = cx; it.cy = cy; it.r = r;
          it.fill = ''; it.stroke = ''; it.lw = 0;
          if (flags & 1) {
            it.fill = rgbaCss(u8[p], u8[p + 1], u8[p + 2], u8[p + 3], opByte);
            p += 4;
          }
          if (flags & 2) {
            it.stroke = rgbaCss(u8[p], u8[p + 1], u8[p + 2], u8[p + 3], opByte);
            it.lw = q6(p + 4);
            p += 8;
          }
          touchedScene = true;
          break;
        }
        case 10: { // TRIANGLE
          const id = dv.getUint32(p + 1, true);
          const gid = dv.getUint32(p + 5, true);
          const z = dv.getInt32(p + 9, true);
          const order = dv.getInt32(p + 13, true);
          const flags = u8[p + 17];
          const x0 = q6(p + 18), y0 = q6(p + 22);
          const x1 = q6(p + 26), y1 = q6(p + 30);
          const x2 = q6(p + 34), y2 = q6(p + 38);
          const opByte = u8[p + 42];
          p += 43;

          const it = acquireItem(curSurf, id, 10, gid, z, order);
          it.x0 = x0; it.y0 = y0; it.x1 = x1; it.y1 = y1; it.x2 = x2; it.y2 = y2;
          it.fill = ''; it.stroke = ''; it.lw = 0;
          if (flags & 1) {
            it.fill = rgbaCss(u8[p], u8[p + 1], u8[p + 2], u8[p + 3], opByte);
            p += 4;
          }
          if (flags & 2) {
            it.stroke = rgbaCss(u8[p], u8[p + 1], u8[p + 2], u8[p + 3], opByte);
            it.lw = q6(p + 4);
            p += 8;
          }
          touchedScene = true;
          break;
        }
        case 11: { // CURVE
          const id = dv.getUint32(p + 1, true);
          const gid = dv.getUint32(p + 5, true);
          const z = dv.getInt32(p + 9, true);
          const order = dv.getInt32(p + 13, true);
          const x0 = q6(p + 17), y0 = q6(p + 21);
          const x1 = q6(p + 25), y1 = q6(p + 29);
          const x2 = q6(p + 33), y2 = q6(p + 37);
          const x3 = q6(p + 41), y3 = q6(p + 45);
          const opByte = u8[p + 57];
          const stroke = rgbaCss(u8[p + 49], u8[p + 50], u8[p + 51], u8[p + 52], opByte);
          const lw = q6(p + 53);
          p += 58;

          const it = acquireItem(curSurf, id, 11, gid, z, order);
          it.x0 = x0; it.y0 = y0; it.x1 = x1; it.y1 = y1;
          it.x2 = x2; it.y2 = y2; it.x3 = x3; it.y3 = y3;
          it.stroke = stroke; it.lw = lw;
          touchedScene = true;
          break;
        }
        case 12: { // ARC / PIE
          const id = dv.getUint32(p + 1, true);
          const gid = dv.getUint32(p + 5, true);
          const z = dv.getInt32(p + 9, true);
          const order = dv.getInt32(p + 13, true);
          const flags = u8[p + 17];
          const cx = q6(p + 18), cy = q6(p + 22);
          const r = q6(p + 26), ir = q6(p + 30);
          const start = q6(p + 34), sweep = q6(p + 38);
          const opByte = u8[p + 42];
          p += 43;

          const it = acquireItem(curSurf, id, 12, gid, z, order);
          it.cx = cx; it.cy = cy; it.r = r; it.ir = ir;
          it.start = start; it.sweep = sweep;
          it.fill = ''; it.stroke = ''; it.lw = 0;
          if (flags & 1) {
            it.fill = rgbaCss(u8[p], u8[p + 1], u8[p + 2], u8[p + 3], opByte);
            p += 4;
          }
          if (flags & 2) {
            it.stroke = rgbaCss(u8[p], u8[p + 1], u8[p + 2], u8[p + 3], opByte);
            it.lw = q6(p + 4);
            p += 8;
          }
          it.isPie = (flags & 4) !== 0 || (Boolean(it.fill) && ir <= 0.1);
          touchedScene = true;
          break;
        }
        case 13: { // TEXT
          const id = dv.getUint32(p + 1, true);
          const gid = dv.getUint32(p + 5, true);
          const z = dv.getInt32(p + 9, true);
          const order = dv.getInt32(p + 13, true);
          const sflags = u8[p + 17];
          const wt = dv.getUint16(p + 18, true);
          const x = q6(p + 20), y = q6(p + 24), sz = q6(p + 28);
          const opByte = u8[p + 36];
          const col = rgbaCss(u8[p + 32], u8[p + 33], u8[p + 34], u8[p + 35], opByte);
          const fOff = dv.getUint32(p + 37, true);
          const fLen = dv.getUint16(p + 41, true);
          const tOff = dv.getUint32(p + 43, true);
          const tLen = dv.getUint16(p + 47, true);
          p += 49;

          const it = acquireItem(curSurf, id, 13, gid, z, order);
          it.x = x; it.y = y; it.sz = sz; it.col = col;
          it.al = sflags & 3;
          it.val = (sflags >> 2) & 3;
          it.ul = (sflags & 32) !== 0;
          it.st = (sflags & 64) !== 0;
          const rawFont = readStr(fOff, fLen);
          it.cssFont = buildCanvasFont((sflags & 16) !== 0, wt, sz, rawFont);
          it.txt = readStr(tOff, tLen);
          it.clip = (sflags & 128) ? readClip(p) : null;
          if (sflags & 128) p += 16;
          touchedScene = true;
          break;
        }
        case 14: { // IMAGE
          const id = dv.getUint32(p + 1, true);
          const gid = dv.getUint32(p + 5, true);
          const z = dv.getInt32(p + 9, true);
          const order = dv.getInt32(p + 13, true);
          const flags = u8[p + 17];
          const x = q6(p + 18), y = q6(p + 22), w = q6(p + 26), h = q6(p + 30);
          const opByte = u8[p + 34];
          const sOff = dv.getUint32(p + 35, true);
          const sLen = dv.getUint16(p + 39, true);
          p += 41;

          const it = acquireItem(curSurf, id, 14, gid, z, order);
          it.x = x; it.y = y; it.w = w; it.h = h;
          it.op = opByte / 255;
          it.src = readStr(sOff, sLen);
          it.imgRec = getImageRecord(it.src);
          it.rad = null; it.clip = null; it.rot = 0; it.blur = 0;
          if (flags & 4) { it.rad = q6(p); p += 4; }
          if (flags & 8) { it.rad = readClip(p); p += 16; }
          if (flags & 16) { it.clip = readClip(p); p += 16; }
          if (flags & 32) { it.rot = q6(p); p += 4; }
          if (flags & 64) { it.blur = q6(p); p += 4; }
          touchedScene = true;
          break;
        }
        case 16: { // META_CURSOR
          const cOff = dv.getUint32(p + 1, true);
          const cLen = dv.getUint16(p + 5, true);
          p += 7;
          canvas.style.cursor = mapCursor(readStr(cOff, cLen));
          break;
        }
        case 17: { // META_IME
          const act = u8[p + 1];
          if (act) {
            updateImeSpot(readClip(p + 2));
            p += 18;
          } else {
            updateImeSpot(null);
            p += 2;
          }
          break;
        }
        case 18: { // META_TITLE
          const tOff = dv.getUint32(p + 1, true);
          const tLen = dv.getUint16(p + 5, true);
          p += 7;
          const title = readStr(tOff, tLen);
          if (title) {
            baseDocTitle = title;
            applyDocumentTitle();
          }
          break;
        }
        case 19: { // SCROLL_META (`[19][count:u16]` + `count * 37` bytes)
          const count = dv.getUint16(p + 1, true);
          p += 3;
          const zones = [];
          for (let i = 0; i < count && p + 37 <= end; i++) {
            const gid = dv.getUint32(p, true);
            const flags = u8[p + 4];
            const ax = q6(p + 5);
            const ay = q6(p + 9);
            const zw = q6(p + 13);
            const zh = q6(p + 17);
            let sx = q6(p + 21);
            let sy = q6(p + 25);
            const maxSx = q6(p + 29);
            const maxSy = q6(p + 33);
            p += 37;
            const opt = curSurf.optimisticGids.get(gid);
            if (opt && opt.until > now && Math.abs(opt.maxSy - maxSy) < 1 && Math.abs(opt.maxSx - maxSx) < 1) {
              sx = -opt.tx;
              sy = -opt.ty;
            } else if (opt) {
              curSurf.optimisticGids.delete(gid);
              const g = curSurf.groups.get(gid);
              if (g) { g.tx = -sx; g.ty = -sy; curSurf.groupsDirty = true; }
            }
            zones.push({ gid, flags, ax, ay, vw: zw, vh: zh, sx, sy, maxSx, maxSy });
          }
          // Sort smallest-area (innermost nested scrollview) first for scroll chaining
          zones.sort((a, b) => (a.vw * a.vh) - (b.vw * b.vh));
          curSurf.scrollZones = zones;
          break;
        }
        case 20: { // SURFACE_SELECT (`[20][sid:u8]`)
          curSurf = ensureSurface(u8[p + 1]);
          p += 2;
          break;
        }
        case 21: { // SURFACE_CONFIG (`35` bytes)
          const sid = u8[p + 1];
          const flags = u8[p + 2];
          const z = dv.getInt32(p + 3, true);
          const sx = q6(p + 7);
          const sy = q6(p + 11);
          const sw = q6(p + 15);
          const sh = q6(p + 19);
          const srad = q6(p + 23);
          const scrim = rgbaCss(u8[p + 27], u8[p + 28], u8[p + 29], u8[p + 30], 255);
          const bg = rgbaCss(u8[p + 31], u8[p + 32], u8[p + 33], u8[p + 34], 255);
          p += 35;
          const s = ensureSurface(sid);
          s.visible = (flags & 1) !== 0;
          s.modal = (flags & 2) !== 0;
          s.shadow = (flags & 4) !== 0;
          s.z = z;
          s.x = sx;
          s.y = sy;
          s.w = sw;
          s.h = sh;
          s.rad = Math.max(0, srad);
          s.scrim = scrim;
          if (bg) s.bg = bg;
          touchedScene = true;
          break;
        }
        case 22: { // SURFACE_DESTROY (`[22][sid:u8]`)
          const sid = u8[p + 1];
          p += 2;
          if (sid !== 0 && surfaces.delete(sid)) {
            touchedScene = true;
          }
          break;
        }
        default:
          p = end;
          break;
      }
    }

    if (touchedScene) requestPaint();
  }

  function traceRoundedRect(x, y, w, h, rad) {
    ctx.beginPath();
    if (!rad) {
      ctx.rect(x, y, w, h);
    } else if (typeof ctx.roundRect === 'function') {
      ctx.roundRect(x, y, w, h, rad);
    } else {
      const r = Array.isArray(rad) ? rad[0] : rad;
      const cr = Math.min(r, w * 0.5, h * 0.5);
      ctx.moveTo(x + cr, y);
      ctx.arcTo(x + w, y, x + w, y + h, cr);
      ctx.arcTo(x + w, y + h, x, y + h, cr);
      ctx.arcTo(x, y + h, x, y, cr);
      ctx.arcTo(x, y, x + w, y, cr);
      ctx.closePath();
    }
  }

  function traceArcShape(cx, cy, r, ir, startDeg, sweepDeg, isPie) {
    const clamped = Math.max(-359.99, Math.min(359.99, sweepDeg));
    ctx.beginPath();
    if (Math.abs(clamped) < 0.01) return false;
    if (Math.abs(sweepDeg) >= 359.95) {
      ctx.arc(cx, cy, r, 0, Math.PI * 2, false);
      if (ir > 0.1) {
        ctx.moveTo(cx + ir, cy);
        ctx.arc(cx, cy, ir, 0, Math.PI * 2, true);
      }
      return true;
    }
    const a0 = ((sweepDeg >= 0 ? startDeg : startDeg + sweepDeg) * Math.PI) / 180;
    const a1 = a0 + (Math.abs(clamped) * Math.PI) / 180;
    if (ir > 0.1) {
      ctx.arc(cx, cy, r, a0, a1, false);
      ctx.arc(cx, cy, ir, a1, a0, true);
      ctx.closePath();
    } else if (isPie) {
      ctx.moveTo(cx, cy);
      ctx.arc(cx, cy, r, a0, a1, false);
      ctx.closePath();
    } else {
      ctx.arc(cx, cy, r, a0, a1, false);
    }
    return true;
  }

  function requestPaint() {
    if (!paintScheduled) {
      paintScheduled = true;
      requestAnimationFrame(paintFrame);
    }
  }

  function paintSurfaceContent(s, offX, offY) {
    resolveSurfaceGroups(s);
    const rootGroup = s.groups.get(0);

    if (s.orderDirty) {
      s.orderDirty = false;
      const dl = s.drawList;
      let writeIdx = 0;
      for (let i = 0; i < dl.length; i++) {
        const it = dl[i];
        if (s.items.get(it.id) !== it) continue;
        const g = s.groups.get(it.gid) || rootGroup;
        // 65536 stride preserves exact primitive order across 32,767 items per vector chart
        it.sortKey = (g.wZOff + it.z) * 65536 + Math.max(-32767, Math.min(32767, it.order));
        dl[writeIdx++] = it;
      }
      dl.length = writeIdx;
      dl.sort((a, b) => a.sortKey - b.sortKey);
    }

    let curGid = -1;
    let curGroup = null;
    let hasGroupSave = false;
    let curFont = '';

    const dl = s.drawList;
    const n = dl.length;
    for (let i = 0; i < n; i++) {
      const it = dl[i];
      if (it.gid !== curGid) {
        if (hasGroupSave) {
          ctx.restore();
          hasGroupSave = false;
          curFont = '';
        }
        curGid = it.gid;
        curGroup = s.groups.get(curGid) || rootGroup;
        if (curGroup.wVis) {
          ctx.save();
          hasGroupSave = true;
          ctx.setTransform(dpr, 0, 0, dpr, dpr * offX, dpr * offY);
          if (curGroup.wClip) {
            const wc = curGroup.wClip;
            ctx.beginPath();
            ctx.rect(wc[0], wc[1], wc[2], wc[3]);
            ctx.clip();
          }
          ctx.setTransform(
            dpr * curGroup.wSc, 0, 0, dpr * curGroup.wSc,
            dpr * (offX + curGroup.wTx), dpr * (offY + curGroup.wTy)
          );
          ctx.globalAlpha = curGroup.wOp;
        }
      }
      if (!curGroup || !curGroup.wVis) continue;

      switch (it.kind) {
        case 6: { // BOX (fast-batches consecutive unrounded same-fill candlestick/volume rects)
          if (it.w <= 0 || it.h <= 0) break;
          if (!it.rad && !it.grad && !it.clip && !it.stroke) {
            if (it.fill) {
              const fill = it.fill;
              ctx.fillStyle = fill;
              ctx.fillRect(it.x, it.y, it.w, it.h);
              while (i + 1 < n) {
                const nxt = dl[i + 1];
                if (nxt.kind !== 6 || nxt.gid !== curGid || nxt.fill !== fill
                    || nxt.rad || nxt.grad || nxt.clip || nxt.stroke
                    || nxt.w <= 0 || nxt.h <= 0) break;
                i++;
                ctx.fillRect(nxt.x, nxt.y, nxt.w, nxt.h);
              }
            }
            break;
          }
          if (it.clip) {
            ctx.save();
            curFont = '';
            ctx.beginPath();
            ctx.rect(it.clip[0], it.clip[1], it.clip[2], it.clip[3]);
            ctx.clip();
          }
          let fillStyle = it.fill;
          if (it.grad) {
            const gr = it.grad;
            const cg = gr.k === 1
              ? ctx.createLinearGradient(gr.x1, gr.y1, gr.x2, gr.y2)
              : ctx.createRadialGradient(gr.px, gr.py, 0, gr.px, gr.py, gr.pr);
            cg.addColorStop(0, gr.c1);
            cg.addColorStop(1, gr.c2);
            fillStyle = cg;
          }
          traceRoundedRect(it.x, it.y, it.w, it.h, it.rad);
          if (fillStyle) {
            ctx.fillStyle = fillStyle;
            ctx.fill();
          }
          if (it.stroke && it.lw > 0) {
            ctx.strokeStyle = it.stroke;
            ctx.lineWidth = it.lw;
            ctx.stroke();
          }
          if (it.clip) ctx.restore();
          break;
        }
        case 7: { // SHADOW
          if (!it.col || it.w <= 0 || it.h <= 0) break;
          const sp = it.spread || 0;
          const sx = it.x - sp;
          const sy = it.y - sp;
          const sw = it.w + sp * 2;
          const sh = it.h + sp * 2;
          if (sw <= 0 || sh <= 0) break;
          const offShift = 16384;
          ctx.save();
          curFont = '';
          ctx.shadowColor = it.col;
          ctx.shadowBlur = Math.max(0, it.blur) * dpr * curGroup.wSc;
          ctx.shadowOffsetX = offShift * dpr * curGroup.wSc;
          ctx.shadowOffsetY = 0;
          ctx.fillStyle = '#000';
          traceRoundedRect(sx - offShift, sy, sw, sh, it.rad);
          ctx.fill();
          ctx.restore();
          break;
        }
        case 8: { // LINE (batched consecutive same-style strokes)
          if (!it.stroke || it.lw <= 0) break;
          const stroke = it.stroke;
          const lw = it.lw;
          ctx.beginPath();
          ctx.moveTo(it.x1, it.y1);
          ctx.lineTo(it.x2, it.y2);
          while (i + 1 < n) {
            const nxt = dl[i + 1];
            if (nxt.kind !== 8 || nxt.gid !== curGid || nxt.stroke !== stroke || nxt.lw !== lw) break;
            i++;
            ctx.moveTo(nxt.x1, nxt.y1);
            ctx.lineTo(nxt.x2, nxt.y2);
          }
          ctx.strokeStyle = stroke;
          ctx.lineWidth = lw;
          ctx.lineCap = 'round';
          ctx.lineJoin = 'round';
          ctx.stroke();
          break;
        }
        case 9: { // CIRCLE
          if (it.r <= 0) break;
          ctx.beginPath();
          ctx.arc(it.cx, it.cy, it.r, 0, Math.PI * 2);
          if (it.fill) { ctx.fillStyle = it.fill; ctx.fill(); }
          if (it.stroke && it.lw > 0) {
            ctx.strokeStyle = it.stroke;
            ctx.lineWidth = it.lw;
            ctx.stroke();
          }
          break;
        }
        case 10: { // TRIANGLE
          ctx.beginPath();
          ctx.moveTo(it.x0, it.y0);
          ctx.lineTo(it.x1, it.y1);
          ctx.lineTo(it.x2, it.y2);
          ctx.closePath();
          if (it.fill) { ctx.fillStyle = it.fill; ctx.fill(); }
          if (it.stroke && it.lw > 0) {
            ctx.strokeStyle = it.stroke;
            ctx.lineWidth = it.lw;
            ctx.lineJoin = 'round';
            ctx.stroke();
          }
          break;
        }
        case 11: { // CURVE
          if (!it.stroke || it.lw <= 0) break;
          ctx.beginPath();
          ctx.moveTo(it.x0, it.y0);
          ctx.bezierCurveTo(it.x1, it.y1, it.x2, it.y2, it.x3, it.y3);
          ctx.strokeStyle = it.stroke;
          ctx.lineWidth = it.lw;
          ctx.lineCap = 'round';
          ctx.stroke();
          break;
        }
        case 12: { // ARC / PIE
          if (it.r <= 0) break;
          if (!traceArcShape(it.cx, it.cy, it.r, it.ir, it.start, it.sweep, it.isPie)) break;
          if (it.fill) {
            ctx.fillStyle = it.fill;
            if (it.ir > 0.1) ctx.fill('evenodd');
            else ctx.fill();
          }
          if (it.stroke && it.lw > 0) {
            ctx.strokeStyle = it.stroke;
            ctx.lineWidth = it.lw;
            ctx.lineCap = 'round';
            ctx.stroke();
          }
          break;
        }
        case 13: { // TEXT
          if (!it.txt || !it.col) break;
          if (it.clip) {
            ctx.save();
            curFont = '';
            ctx.beginPath();
            ctx.rect(it.clip[0], it.clip[1], it.clip[2], it.clip[3]);
            ctx.clip();
          }
          if (curFont !== it.cssFont) {
            ctx.font = it.cssFont;
            curFont = it.cssFont;
          }
          ctx.fillStyle = it.col;
          ctx.textAlign = it.al === 1 ? 'center' : (it.al === 2 ? 'right' : 'left');
          ctx.textBaseline = 'middle';
          const midY = it.val === 1 ? it.y : (it.val === 2 ? it.y - it.sz * 0.58 : it.y + it.sz * 0.58);
          ctx.fillText(it.txt, it.x, midY);
          if (it.ul || it.st) {
            const tw = ctx.measureText(it.txt).width;
            const lx = it.al === 1 ? it.x - tw * 0.5 : (it.al === 2 ? it.x - tw : it.x);
            ctx.strokeStyle = it.col;
            ctx.lineWidth = Math.max(1, it.sz * 0.075);
            if (it.ul) {
              ctx.beginPath();
              ctx.moveTo(lx, midY + it.sz * 0.48);
              ctx.lineTo(lx + tw, midY + it.sz * 0.48);
              ctx.stroke();
            }
            if (it.st) {
              ctx.beginPath();
              ctx.moveTo(lx, midY);
              ctx.lineTo(lx + tw, midY);
              ctx.stroke();
            }
          }
          if (it.clip) ctx.restore();
          break;
        }
        case 14: { // IMAGE
          const rec = it.imgRec;
          if (!rec || !rec.ready || it.w <= 0 || it.h <= 0) break;
          const needSave = Boolean(it.clip || it.rad || it.rot || it.blur || it.op < 0.999);
          if (needSave) {
            ctx.save();
            curFont = '';
            if (it.op < 0.999) ctx.globalAlpha = curGroup.wOp * it.op;
            if (it.clip) {
              ctx.beginPath();
              ctx.rect(it.clip[0], it.clip[1], it.clip[2], it.clip[3]);
              ctx.clip();
            }
            if (it.rad) {
              traceRoundedRect(it.x, it.y, it.w, it.h, it.rad);
              ctx.clip();
            }
            if (it.blur > 0) ctx.filter = `blur(${it.blur}px)`;
            if (it.rot) {
              const cx = it.x + it.w * 0.5;
              const cy = it.y + it.h * 0.5;
              ctx.translate(cx, cy);
              ctx.rotate((it.rot * Math.PI) / 180);
              ctx.drawImage(rec.img, -it.w * 0.5, -it.h * 0.5, it.w, it.h);
            } else {
              ctx.drawImage(rec.img, it.x, it.y, it.w, it.h);
            }
            ctx.restore();
          } else {
            ctx.drawImage(rec.img, it.x, it.y, it.w, it.h);
          }
          break;
        }
      }
    }

    if (hasGroupSave) ctx.restore();
  }

  function sortedFloatingSurfaces() {
    const out = [];
    for (const s of surfaces.values()) {
      if (s.sid !== 0 && s.visible && s.w > 0 && s.h > 0) {
        out.push(s);
      }
    }
    if (out.length > 1) {
      out.sort((a, b) => ((a.modal ? 100000 : 0) + a.z) - ((b.modal ? 100000 : 0) + b.z));
    }
    return out;
  }

  function paintFrame() {
    paintScheduled = false;

    // 1. Base application viewport (Surface 0)
    const base = ensureSurface(0);
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.globalAlpha = 1;
    ctx.fillStyle = bgColor;
    ctx.fillRect(0, 0, vw, vh);
    paintSurfaceContent(base, 0, 0);

    // 2. Floating `egaf-popup` window surfaces (`sid = 1..255`, modals & modeless floats)
    const floats = sortedFloatingSurfaces();
    for (let i = 0; i < floats.length; i++) {
      const f = floats[i];
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      ctx.globalAlpha = 1;

      if (f.modal && f.scrim) {
        ctx.fillStyle = f.scrim;
        ctx.fillRect(0, 0, vw, vh);
      }

      if (f.shadow) {
        const offShift = 16384;
        ctx.save();
        ctx.shadowColor = 'rgba(0, 0, 0, 0.34)';
        ctx.shadowBlur = 28 * dpr;
        ctx.shadowOffsetX = offShift * dpr;
        ctx.shadowOffsetY = 8 * dpr;
        ctx.fillStyle = '#000';
        traceRoundedRect(f.x - offShift, f.y, f.w, f.h, f.rad || 8);
        ctx.fill();
        ctx.restore();
      }

      ctx.save();
      traceRoundedRect(f.x, f.y, f.w, f.h, f.rad || 6);
      if (f.bg) {
        ctx.fillStyle = f.bg;
        ctx.fill();
      }
      ctx.clip();
      paintSurfaceContent(f, f.x, f.y);
      ctx.restore();
    }
  }

  // Hit-test topmost surface for 0ms client-side optimistic wheel scrolling
  function tryOptimisticWheelScroll(clientX, clientY, rawDx, rawDy, shiftHeld) {
    const floats = sortedFloatingSurfaces();
    let targetSurf = ensureSurface(0);
    for (let i = floats.length - 1; i >= 0; i--) {
      const f = floats[i];
      if (clientX >= f.x && clientX <= f.x + f.w && clientY >= f.y && clientY <= f.y + f.h) {
        targetSurf = f;
        break;
      }
      if (f.modal) {
        return false; // Modal blocks background scrolling
      }
    }

    const lx = (clientX - vpOffX) - (targetSurf.sid === 0 ? 0 : targetSurf.x);
    const ly = (clientY - vpOffY) - (targetSurf.sid === 0 ? 0 : targetSurf.y);
    const dx = (shiftHeld && rawDx === 0) ? rawDy : rawDx;
    const dy = (shiftHeld && rawDx === 0) ? 0 : rawDy;
    const stepX = -dx;
    const stepY = -dy;
    if (stepX === 0 && stepY === 0) return false;

    resolveSurfaceGroups(targetSurf);
    const zones = targetSurf.scrollZones;
    for (let i = 0; i < zones.length; i++) {
      const z = zones[i];
      const g = targetSurf.groups.get(z.gid);
      const p = g ? targetSurf.groups.get(g.parent) : null;
      const sc = (p && p.wSc > 0) ? p.wSc : 1;
      const dpX = lx / sc;
      const dpY = ly / sc;
      if (dpX < z.ax || dpX > z.ax + z.vw || dpY < z.ay || dpY > z.ay + z.vh) continue;
      if ((z.flags & 1) === 0) return false; // Custom `:on-wheel`, sticky, or virtual scroll
      const nextSx = Math.max(0, Math.min(z.maxSx, z.sx + stepX / sc));
      const nextSy = Math.max(0, Math.min(z.maxSy, z.sy + stepY / sc));
      if (Math.abs(nextSx - z.sx) < 0.05 && Math.abs(nextSy - z.sy) < 0.05) {
        continue; // Chain to outer scroll container
      }
      z.sx = nextSx;
      z.sy = nextSy;
      if (g) {
        g.tx = -nextSx;
        g.ty = -nextSy;
        targetSurf.optimisticGids.set(z.gid, {
          tx: -nextSx,
          ty: -nextSy,
          maxSx: z.maxSx,
          maxSy: z.maxSy,
          until: performance.now() + 180,
        });
        targetSurf.groupsDirty = true;
        requestPaint();
        return true;
      }
    }
    return false;
  }

  function updateImeSpot(rect) {
    if (!ime) return;
    if (Array.isArray(rect) && rect.length >= 4) {
      imeActive = true;
      ime.style.left = `${Math.max(0, Number(rect[0]))}px`;
      ime.style.top = `${Math.max(0, Number(rect[1]))}px`;
      ime.style.width = `${Math.max(2, Number(rect[2]))}px`;
      ime.style.height = `${Math.max(14, Number(rect[3]))}px`;
      if (document.activeElement !== ime) {
        try { ime.focus({ preventScroll: true }); } catch { ime.focus(); }
      }
    } else {
      imeActive = false;
      composing = false;
      if (document.activeElement === ime) ime.blur();
    }
  }

  function mapCursor(cur) {
    switch (cur) {
      case 'hand':
      case 'pointer': return 'pointer';
      case 'text':
      case 'ibeam': return 'text';
      case 'crosshair': return 'crosshair';
      case 'ew-resize':
      case 'col-resize': return 'ew-resize';
      case 'ns-resize':
      case 'row-resize': return 'ns-resize';
      case 'nwse-resize': return 'nwse-resize';
      case 'nesw-resize': return 'nesw-resize';
      case 'move':
      case 'grab': return 'grab';
      case 'grabbing': return 'grabbing';
      case 'not-allowed': return 'not-allowed';
      default: return 'default';
    }
  }

  function sendEv(payload) {
    if (ws && ws.readyState === WebSocket.OPEN) {
      ws.send(JSON.stringify(payload));
    }
  }

  // Browser Host Capability Bridge (`clipboard_write`, `open_url`, `file_pick`, `download`)
  function copyTextToBrowserClipboard(text) {
    if (typeof text !== 'string' || !text) return;
    lastSyncedClipboard = text;
    if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
      navigator.clipboard.writeText(text).catch(() => fallbackCopyExecCommand(text));
    } else {
      fallbackCopyExecCommand(text);
    }
  }

  function fallbackCopyExecCommand(text) {
    const ta = document.createElement('textarea');
    ta.value = text;
    ta.setAttribute('readonly', 'readonly');
    ta.style.cssText = 'position:fixed;left:-9999px;top:0;opacity:0;';
    document.body.appendChild(ta);
    ta.select();
    try { document.execCommand('copy'); } catch { /* ignore */ }
    document.body.removeChild(ta);
    if (imeActive && ime) {
      try { ime.focus({ preventScroll: true }); } catch { /* ignore */ }
    }
  }

  function trySyncBrowserClipboardOnFocus() {
    if (!navigator.clipboard || typeof navigator.clipboard.readText !== 'function') return;
    navigator.clipboard.readText().then((txt) => {
      if (typeof txt === 'string' && txt && txt !== lastSyncedClipboard) {
        lastSyncedClipboard = txt;
        sendEv({ t: 'clipboard', text: txt, paste: false });
      }
    }).catch(() => { /* clipboard-read permission not granted; global paste event covers Cmd+V */ });
  }

  window.addEventListener('focus', trySyncBrowserClipboardOnFocus);

  function hideFilePickerBar() {
    activeFileReq = null;
    if (fileBar) fileBar.style.display = 'none';
    if (fileInput) fileInput.value = '';
  }

  function cancelActiveFileReq() {
    if (!activeFileReq) return;
    const reqId = activeFileReq.reqId;
    hideFilePickerBar();
    sendEv({ t: 'file_cancel', reqId });
  }

  function openBrowserFilePicker(msg) {
    if (!fileInput || !fileBar) return;
    if (activeFileReq && activeFileReq.reqId !== msg.reqId) {
      sendEv({ t: 'file_cancel', reqId: activeFileReq.reqId });
    }
    activeFileReq = { reqId: msg.reqId, prompt: msg.prompt || '选择本地文件' };
    fileInput.value = '';
    fileInput.accept = msg.accept || '';
    if (filePromptEl) filePromptEl.textContent = activeFileReq.prompt;
    fileBar.style.display = 'flex';
    if (!navigator.userActivation || navigator.userActivation.isActive) {
      try { fileInput.click(); } catch { /* user can click #egaf-file-pick-btn */ }
    }
  }

  if (filePickBtn && fileInput) {
    filePickBtn.addEventListener('click', () => {
      if (activeFileReq) fileInput.click();
    });
  }
  if (fileCancelBtn) {
    fileCancelBtn.addEventListener('click', cancelActiveFileReq);
  }
  if (fileInput) {
    fileInput.addEventListener('cancel', cancelActiveFileReq);
    fileInput.addEventListener('change', async () => {
      const req = activeFileReq;
      const file = fileInput.files && fileInput.files[0];
      if (!req) return;
      if (!file) {
        cancelActiveFileReq();
        return;
      }
      if (filePromptEl) filePromptEl.textContent = `正在上传 ${file.name}…`;
      try {
        const url = `/_egaf/upload?cid=${encodeURIComponent(myCid)}&reqId=${encodeURIComponent(req.reqId)}&name=${encodeURIComponent(file.name)}`;
        const resp = await fetch(url, {
          method: 'POST',
          headers: { 'Content-Type': 'application/octet-stream' },
          body: file,
        });
        if (!resp.ok) {
          sendEv({ t: 'file_cancel', reqId: req.reqId });
        }
      } catch {
        sendEv({ t: 'file_cancel', reqId: req.reqId });
      } finally {
        hideFilePickerBar();
      }
    });
  }

  function triggerBrowserDownload(url, filename) {
    if (!url) return;
    const a = document.createElement('a');
    a.href = url;
    if (filename) a.download = filename;
    a.rel = 'noopener';
    a.style.display = 'none';
    document.body.appendChild(a);
    a.click();
    setTimeout(() => {
      if (a.parentNode) a.parentNode.removeChild(a);
    }, 500);
  }

  // Browser Media Streaming (`<audio>` + WebAudio Vocal Boost & Tone Chimes + MediaSession)
  let audioCtx = null;
  let audioEl = null;
  let audioSourceNode = null;
  let audioHighpassNode = null;
  let audioCompressorNode = null;
  let audioGainNode = null;
  let audioUnlocked = false;
  let mediaChannel = '';
  let mediaPlaySeq = 0;
  let mediaSeekSeq = 0;
  let mediaVoiceBoost = false;
  let mediaPendingResume = false;
  let mediaReportTimer = 0;

  function ensureAudioContext() {
    if (!audioCtx) {
      const Ctor = window.AudioContext || window.webkitAudioContext;
      if (Ctor) {
        try { audioCtx = new Ctor(); } catch { audioCtx = null; }
      }
    }
    if (audioCtx && audioCtx.state === 'suspended') {
      audioCtx.resume().catch(() => {});
    }
    return audioCtx;
  }

  function ensureMediaAudioElement() {
    if (audioEl) return audioEl;
    audioEl = document.createElement('audio');
    audioEl.preload = 'auto';
    audioEl.style.display = 'none';
    document.body.appendChild(audioEl);

    audioEl.addEventListener('ended', () => {
      if (mediaChannel) {
        sendEv({ t: 'media_ev', channel: mediaChannel, ev: 'ended', playSeq: mediaPlaySeq });
      }
    });
    audioEl.addEventListener('loadedmetadata', () => {
      reportMediaProgress();
    });
    audioEl.addEventListener('timeupdate', () => {
      const now = performance.now();
      if (now - mediaReportTimer >= 240) {
        mediaReportTimer = now;
        reportMediaProgress();
      }
    });
    return audioEl;
  }

  function ensureAudioFilterGraph(enableBoost, gainVal) {
    const el = ensureMediaAudioElement();
    if (!enableBoost && gainVal <= 1.001 && !audioSourceNode) return;
    const actx = ensureAudioContext();
    if (!actx) return;
    if (!audioSourceNode) {
      try {
        audioSourceNode = actx.createMediaElementSource(el);
        audioHighpassNode = actx.createBiquadFilter();
        audioHighpassNode.type = 'highpass';
        audioHighpassNode.frequency.value = 85;
        audioCompressorNode = actx.createDynamicsCompressor();
        audioCompressorNode.threshold.value = -22;
        audioCompressorNode.knee.value = 18;
        audioCompressorNode.ratio.value = 3.5;
        audioCompressorNode.attack.value = 0.005;
        audioCompressorNode.release.value = 0.18;
        audioGainNode = actx.createGain();
      } catch {
        audioSourceNode = null;
        return;
      }
    }
    try {
      audioSourceNode.disconnect();
      audioHighpassNode.disconnect();
      audioCompressorNode.disconnect();
      audioGainNode.disconnect();
    } catch { /* ignore */ }
    audioGainNode.gain.value = Math.max(0, Math.min(2.0, gainVal));
    if (enableBoost) {
      audioSourceNode.connect(audioHighpassNode);
      audioHighpassNode.connect(audioCompressorNode);
      audioCompressorNode.connect(audioGainNode);
    } else {
      audioSourceNode.connect(audioGainNode);
    }
    audioGainNode.connect(actx.destination);
  }

  function unlockBrowserAudioOnGesture() {
    ensureAudioContext();
    if (!audioUnlocked) {
      audioUnlocked = true;
      const el = ensureMediaAudioElement();
      if (mediaPendingResume && el.src) {
        mediaPendingResume = false;
        if (audioPill) audioPill.style.display = 'none';
        el.play().catch(() => {});
      }
    } else if (mediaPendingResume && audioEl && audioEl.src) {
      mediaPendingResume = false;
      if (audioPill) audioPill.style.display = 'none';
      audioEl.play().catch(() => {});
    }
  }

  if (audioPill) {
    audioPill.addEventListener('click', () => {
      unlockBrowserAudioOnGesture();
      if (Notification && Notification.permission === 'default') {
        Notification.requestPermission().catch(() => {});
      }
    });
  }

  function reportMediaProgress() {
    if (!audioEl || !mediaChannel || !audioEl.src) return;
    const dur = Number.isFinite(audioEl.duration) && audioEl.duration > 0 ? audioEl.duration : 0;
    const pos = Number.isFinite(audioEl.currentTime) ? audioEl.currentTime : 0;
    sendEv({
      t: 'media_ev',
      channel: mediaChannel,
      ev: 'progress',
      playSeq: mediaPlaySeq,
      timePos: pos,
      duration: dur,
      paused: audioEl.paused,
    });
    if ('mediaSession' in navigator && typeof navigator.mediaSession.setPositionState === 'function' && dur > 0) {
      try {
        navigator.mediaSession.setPositionState({
          duration: dur,
          playbackRate: audioEl.playbackRate || 1,
          position: Math.min(dur, Math.max(0, pos)),
        });
      } catch { /* ignore */ }
    }
  }

  function installMediaSessionHandlers() {
    if (!('mediaSession' in navigator)) return;
    const bind = (action, fn) => {
      try { navigator.mediaSession.setActionHandler(action, fn); } catch { /* unsupported action */ }
    };
    bind('play', () => {
      if (audioEl) audioEl.play().catch(() => {});
      if (mediaChannel) sendEv({ t: 'media_ev', channel: mediaChannel, ev: 'action', action: 'play' });
    });
    bind('pause', () => {
      if (audioEl) audioEl.pause();
      if (mediaChannel) sendEv({ t: 'media_ev', channel: mediaChannel, ev: 'action', action: 'pause' });
    });
    bind('previoustrack', () => {
      if (mediaChannel) sendEv({ t: 'media_ev', channel: mediaChannel, ev: 'action', action: 'prev' });
    });
    bind('nexttrack', () => {
      if (mediaChannel) sendEv({ t: 'media_ev', channel: mediaChannel, ev: 'action', action: 'next' });
    });
    bind('seekbackward', (det) => {
      if (!audioEl) return;
      const next = Math.max(0, (audioEl.currentTime || 0) - (det.seekOffset || 10));
      audioEl.currentTime = next;
      if (mediaChannel) sendEv({ t: 'media_ev', channel: mediaChannel, ev: 'action', action: 'seek', timePos: next });
    });
    bind('seekforward', (det) => {
      if (!audioEl) return;
      const next = (audioEl.currentTime || 0) + (det.seekOffset || 10);
      audioEl.currentTime = next;
      if (mediaChannel) sendEv({ t: 'media_ev', channel: mediaChannel, ev: 'action', action: 'seek', timePos: next });
    });
    bind('seekto', (det) => {
      if (!audioEl || typeof det.seekTime !== 'number') return;
      audioEl.currentTime = Math.max(0, det.seekTime);
      if (mediaChannel) sendEv({ t: 'media_ev', channel: mediaChannel, ev: 'action', action: 'seek', timePos: det.seekTime });
    });
  }
  installMediaSessionHandlers();

  function applyMediaState(msg) {
    mediaChannel = msg.channel || mediaChannel || 'default';
    if (!msg.active || !msg.streamUrl) {
      if (audioEl) {
        audioEl.pause();
        audioEl.removeAttribute('src');
      }
      mediaPendingResume = false;
      if (audioPill) audioPill.style.display = 'none';
      if ('mediaSession' in navigator) {
        navigator.mediaSession.playbackState = 'none';
      }
      return;
    }

    const el = ensureMediaAudioElement();
    const absStream = new URL(msg.streamUrl, location.origin).toString();
    const trackChanged = el.src !== absStream || (msg.playSeq && msg.playSeq !== mediaPlaySeq);
    mediaPlaySeq = msg.playSeq || mediaPlaySeq;

    const rawVol = Math.max(0, Math.min(130, Number(msg.volume ?? 75)));
    el.muted = Boolean(msg.muted);
    el.volume = Math.min(1, rawVol / 100);
    const boost = /dynaudnorm|highpass/i.test(String(msg.af || ''));
    const extraGain = rawVol > 100 ? rawVol / 100 : (boost ? 1.15 : 1.0);
    if (boost !== mediaVoiceBoost || extraGain > 1.001 || audioSourceNode) {
      mediaVoiceBoost = boost;
      ensureAudioFilterGraph(boost, extraGain);
    }

    const sp = Math.max(0.25, Math.min(4.0, Number(msg.speed || 1.0)));
    if (Math.abs(el.playbackRate - sp) > 0.01) {
      el.playbackRate = sp;
    }

    if (trackChanged) {
      el.src = absStream;
      el.playbackRate = sp;
      if (typeof msg.timePos === 'number' && msg.timePos > 0.5) {
        const startAt = msg.timePos;
        el.addEventListener('loadedmetadata', () => {
          if (Math.abs(el.currentTime - startAt) > 1.0) {
            try { el.currentTime = startAt; } catch { /* ignore */ }
          }
        }, { once: true });
      }
    } else if (msg.seekSeq && msg.seekSeq !== mediaSeekSeq && typeof msg.timePos === 'number') {
      try { el.currentTime = Math.max(0, msg.timePos); } catch { /* ignore */ }
    }
    mediaSeekSeq = msg.seekSeq || mediaSeekSeq;

    if ('mediaSession' in navigator && typeof window.MediaMetadata === 'function') {
      navigator.mediaSession.metadata = new window.MediaMetadata({
        title: msg.title || `${appSlug || 'EGAF'} 音频`,
        artist: appSlug || 'EGAF',
      });
    }

    if (msg.paused) {
      mediaPendingResume = false;
      if (audioPill) audioPill.style.display = 'none';
      if (!el.paused) el.pause();
      if ('mediaSession' in navigator) navigator.mediaSession.playbackState = 'paused';
    } else {
      ensureAudioContext();
      const playPromise = el.play();
      if (playPromise && typeof playPromise.catch === 'function') {
        playPromise.then(() => {
          mediaPendingResume = false;
          if (audioPill) audioPill.style.display = 'none';
          if ('mediaSession' in navigator) navigator.mediaSession.playbackState = 'playing';
        }).catch(() => {
          mediaPendingResume = true;
          if (audioPill) audioPill.style.display = 'block';
        });
      }
    }
  }

  function playSynthesizedTone(opts = {}) {
    const actx = ensureAudioContext();
    if (!actx) return;
    try {
      const now = actx.currentTime;
      const freq = Math.max(80, Math.min(8000, Number(opts.freq || 880)));
      const dur = Math.max(0.03, Math.min(2.0, Number(opts.duration || 0.16)));
      const vol = Math.max(0.01, Math.min(1.0, Number(opts.volume ?? 0.28)));
      const wave = ['sine', 'triangle', 'square', 'sawtooth'].includes(opts.wave) ? opts.wave : 'sine';
      const osc = actx.createOscillator();
      const gain = actx.createGain();
      osc.type = wave;
      osc.frequency.setValueAtTime(freq, now);
      if (opts.chime !== false) {
        osc.frequency.setValueAtTime(freq * 1.25, now + dur * 0.45);
      }
      gain.gain.setValueAtTime(0.0001, now);
      gain.gain.exponentialRampToValueAtTime(vol, now + 0.012);
      gain.gain.exponentialRampToValueAtTime(0.0001, now + dur);
      osc.connect(gain);
      gain.connect(actx.destination);
      osc.start(now);
      osc.stop(now + dur + 0.02);
    } catch { /* AudioContext blocked prior to user gesture */ }
  }

  function showBrowserNotification(msg) {
    const title = String(msg.title || `${appSlug || 'EGAF'} 提醒`);
    const body = String(msg.body || '');
    if (msg.sound) {
      playSynthesizedTone({ freq: 880, duration: 0.18, volume: 0.26, chime: true });
    }
    if (document.hidden) {
      unreadAlertCount += 1;
      applyDocumentTitle();
      updateFaviconBadge(unreadAlertCount);
    }
    if (!('Notification' in window)) return;
    const fire = () => {
      if (Notification.permission !== 'granted') return;
      if (!document.hidden && !msg.forceOs) return;
      try {
        const n = new Notification(title, {
          body,
          tag: msg.tag || `egaf-${appSlug}`,
          icon: `/_egaf/icon.svg?app=${encodeURIComponent(appSlug)}`,
        });
        n.onclick = () => {
          try { window.focus(); } catch { /* ignore */ }
          n.close();
        };
      } catch { /* ignore */ }
    };
    if (Notification.permission === 'granted') {
      fire();
    } else if (Notification.permission === 'default') {
      Notification.requestPermission().then(fire).catch(() => {});
    }
  }

  document.addEventListener('visibilitychange', () => {
    if (!document.hidden && unreadAlertCount > 0) {
      unreadAlertCount = 0;
      applyDocumentTitle();
      updateFaviconBadge(0);
    }
  });
  window.addEventListener('focus', () => {
    if (unreadAlertCount > 0) {
      unreadAlertCount = 0;
      applyDocumentTitle();
      updateFaviconBadge(0);
    }
  });

  function syncUrlRoute(msg) {
    const nextHash = typeof msg.hash === 'string' ? msg.hash : '';
    if (msg.title && typeof msg.title === 'string') {
      baseDocTitle = msg.title;
      applyDocumentTitle();
    }
    if (nextHash === lastKnownHash || nextHash === (location.hash || '')) {
      lastKnownHash = nextHash;
      return;
    }
    lastKnownHash = nextHash;
    suppressHashEcho = true;
    try {
      const targetUrl = location.pathname + location.search + nextHash;
      if (msg.replace) {
        history.replaceState(null, '', targetUrl);
      } else {
        history.pushState(null, '', targetUrl);
      }
    } catch { /* ignore */ }
    setTimeout(() => { suppressHashEcho = false; }, 0);
  }

  window.addEventListener('popstate', () => {
    if (suppressHashEcho) return;
    const h = location.hash || '';
    if (h !== lastKnownHash) {
      lastKnownHash = h;
      sendEv({ t: 'route', hash: h });
    }
  });

  window.addEventListener('hashchange', () => {
    if (suppressHashEcho) return;
    const h = location.hash || '';
    if (h !== lastKnownHash) {
      lastKnownHash = h;
      sendEv({ t: 'route', hash: h });
    }
  });

  function handleHostMessage(rawJson) {
    let msg = null;
    try { msg = JSON.parse(rawJson); } catch { return; }
    if (!msg || typeof msg !== 'object') return;
    switch (msg.op) {
      case 'welcome':
        myCid = Number(msg.cid) || 0;
        trySyncBrowserClipboardOnFocus();
        break;
      case 'clipboard_write':
        copyTextToBrowserClipboard(msg.text || '');
        break;
      case 'open_url':
        if (typeof msg.url === 'string' && /^(https?:|mailto:)/i.test(msg.url)) {
          window.open(msg.url, '_blank', 'noopener,noreferrer');
        }
        break;
      case 'file_pick':
        openBrowserFilePicker(msg);
        break;
      case 'download':
        triggerBrowserDownload(msg.url, msg.filename);
        break;
      case 'device_prefs':
        if (msg.prefs && typeof msg.prefs === 'object') {
          writeDevicePrefs(msg.prefs);
        }
        break;
      case 'route_sync':
        syncUrlRoute(msg);
        break;
      case 'media_state':
        applyMediaState(msg);
        break;
      case 'audio_tone':
        playSynthesizedTone(msg);
        break;
      case 'notify':
        showBrowserNotification(msg);
        break;
    }
  }

  function eventMods(e) {
    return (e.shiftKey ? 1 : 0)
         | (e.ctrlKey ? 2 : 0)
         | (e.altKey ? 4 : 0)
         | (e.metaKey ? 8 : 0);
  }

  function buttonName(b) {
    if (b === 2) return 'right';
    if (b === 1) return 'middle';
    return 'left';
  }

  function translateEmacsKey(e) {
    const special = {
      Enter: 'RET',
      Backspace: '<backspace>',
      Delete: '<deletechar>',
      Tab: e.shiftKey ? '<backtab>' : 'TAB',
      Escape: '<escape>',
      ArrowUp: '<up>',
      ArrowDown: '<down>',
      ArrowLeft: '<left>',
      ArrowRight: '<right>',
      Home: '<home>',
      End: '<end>',
      PageUp: '<prior>',
      PageDown: '<next>',
      F1: '<f1>',
      F2: '<f2>',
      F3: '<f3>',
      F4: '<f4>',
      F5: '<f5>',
      F6: '<f6>',
      F7: '<f7>',
      F8: '<f8>',
      F9: '<f9>',
      F10: '<f10>',
      F11: '<f11>',
      F12: '<f12>',
      ' ': 'SPC',
    };
    if (['Shift', 'Control', 'Alt', 'Meta', 'CapsLock', 'OS'].includes(e.key)) return null;

    const base = special[e.key] || (e.key.length === 1 ? e.key : null);
    if (!base) return null;

    if (e.metaKey && !e.ctrlKey && !e.altKey) {
      const k = e.key.toLowerCase();
      if (!isStandalonePwa() && ['r', 'l', 't', 'w', 'n', 'q', '=', '-', '0'].includes(k)) {
        return null;
      }
      if (isStandalonePwa() && ['q', 'r'].includes(k)) return null;
      if (['a', 'c', 'x', 'z'].includes(k) && imeActive) return `s-${k}`;
      if (k === 'v') return '__PASTE__';
    }
    if (e.ctrlKey && !e.altKey && !e.metaKey && e.key.toLowerCase() === 'v' && imeActive) {
      return '__PASTE__';
    }

    const mods = [];
    if (e.ctrlKey) mods.push('C');
    if (e.altKey) mods.push('M');
    if (e.metaKey) mods.push('s');
    const isNamedSpecial = base.length > 1 && base.startsWith('<') && base !== '<backtab>';
    const isModifiedLetter = base.length === 1 && /^[a-zA-Z]$/.test(base)
                             && (e.ctrlKey || e.altKey || e.metaKey);
    if (e.shiftKey && (isNamedSpecial || isModifiedLetter)) mods.push('S');
    if (!mods.length) {
      if (base === 'SPC') return ' ';
      if (e.shiftKey && base.length === 1 && /^[a-z]$/.test(base)) {
        return base.toUpperCase();
      }
      return base;
    }
    const normBase = isModifiedLetter ? base.toLowerCase() : base;
    return `${mods.join('-')}-${normBase}`;
  }

  let inputTimerId = 0;
  let lastInputFlushTs = 0;
  let pendingMove = null;
  let pendingWheel = null;
  let lastSentX = -1e9;
  let lastSentY = -1e9;
  let lastSentBtn = null;
  let wheelActive = false;
  let wheelEndTimer = null;
  let lastWheelX = 0;
  let lastWheelY = 0;

  function flushPendingInput() {
    if (inputTimerId) {
      clearTimeout(inputTimerId);
      inputTimerId = 0;
    }
    lastInputFlushTs = performance.now();
    if (pendingMove) {
      const mv = pendingMove;
      pendingMove = null;
      lastSentX = mv.x;
      lastSentY = mv.y;
      lastSentBtn = mv.btn;
      sendEv(mv);
    }
    if (pendingWheel) {
      const wh = pendingWheel;
      pendingWheel = null;
      sendEv(wh);
    }
  }

  function scheduleInputFlush() {
    const elapsed = performance.now() - lastInputFlushTs;
    if (elapsed >= 6 && !inputTimerId) {
      flushPendingInput();
    } else if (!inputTimerId) {
      inputTimerId = setTimeout(() => {
        inputTimerId = 0;
        flushPendingInput();
      }, Math.max(2, Math.round(6 - elapsed)));
    }
  }

  canvas.addEventListener('contextmenu', (e) => e.preventDefault());

  canvas.addEventListener('pointerdown', (e) => {
    unlockBrowserAudioOnGesture();
    if (e.pointerType === 'touch') return;
    flushPendingInput();
    const btn = buttonName(e.button);
    pointerDownBtn = btn;
    activePointerId = e.pointerId;
    try { canvas.setPointerCapture(e.pointerId); } catch { /* ignore */ }
    const mods = eventMods(e);
    const cx = e.clientX - vpOffX;
    const cy = e.clientY - vpOffY;
    lastSentX = cx;
    lastSentY = cy;
    lastSentBtn = btn;
    const ev = { t: 'down', x: cx, y: cy, btn, clicks: e.detail || 1 };
    if (mods) ev.mods = mods;
    sendEv(ev);
  });

  window.addEventListener('pointermove', (e) => {
    if (e.pointerType === 'touch') return;
    const x = e.clientX - vpOffX;
    const y = e.clientY - vpOffY;
    if (!pendingMove && pointerDownBtn === lastSentBtn
        && Math.abs(x - lastSentX) < 0.5 && Math.abs(y - lastSentY) < 0.5) {
      return;
    }
    const mods = eventMods(e);
    pendingMove = { t: 'move', x, y, btn: pointerDownBtn };
    if (mods) pendingMove.mods = mods;
    scheduleInputFlush();
  });

  function handlePointerRelease(e) {
    if (e.pointerType === 'touch') return;
    if (!pointerDownBtn && e.target !== canvas) return;
    if (activePointerId != null) {
      try { canvas.releasePointerCapture(activePointerId); } catch { /* ignore */ }
      activePointerId = null;
    }
    const cx = e.clientX - vpOffX;
    const cy = e.clientY - vpOffY;
    if (pendingMove) {
      if (Math.hypot(pendingMove.x - lastSentX, pendingMove.y - lastSentY) >= 2) {
        flushPendingInput();
      } else {
        pendingMove = null;
      }
    }
    const btn = buttonName(e.button);
    pointerDownBtn = null;
    lastSentX = cx;
    lastSentY = cy;
    lastSentBtn = null;
    const mods = eventMods(e);
    const ev = { t: 'up', x: cx, y: cy, btn, clicks: e.detail || 1 };
    if (mods) ev.mods = mods;
    sendEv(ev);
    if (imeActive && ime && document.activeElement !== ime) {
      setTimeout(() => {
        if (imeActive) {
          try { ime.focus({ preventScroll: true }); } catch { ime.focus(); }
        }
      }, 0);
    }
  }

  window.addEventListener('pointerup', handlePointerRelease);
  window.addEventListener('pointercancel', handlePointerRelease);

  document.addEventListener('mouseleave', (e) => {
    if (pointerDownBtn) return;
    pendingMove = null;
    sendEv({ t: 'leave', x: e.clientX || 0, y: e.clientY || 0 });
  });

  canvas.addEventListener('wheel', (e) => {
    e.preventDefault();
    const sx = e.deltaMode === 1 ? 20 : (e.deltaMode === 2 ? window.innerWidth * 0.85 : 1);
    const sy = e.deltaMode === 1 ? 20 : (e.deltaMode === 2 ? window.innerHeight * 0.85 : 1);
    const dx = -e.deltaX * sx;
    const dy = -e.deltaY * sy;
    const mods = eventMods(e);
    const phase = wheelActive ? 'changed' : 'begin';
    wheelActive = true;
    lastWheelX = e.clientX;
    lastWheelY = e.clientY;

    if (!e.ctrlKey && !e.altKey && !e.metaKey) {
      tryOptimisticWheelScroll(e.clientX, e.clientY, dx, dy, e.shiftKey);
    }

    if (pendingWheel && (pendingWheel.mods || 0) === mods) {
      pendingWheel.x = e.clientX;
      pendingWheel.y = e.clientY;
      pendingWheel.dx += dx;
      pendingWheel.dy += dy;
    } else {
      flushPendingInput();
      pendingWheel = { t: 'wheel', x: e.clientX, y: e.clientY, dx, dy, code: 1, phase };
      if (mods) pendingWheel.mods = mods;
    }
    scheduleInputFlush();

    if (wheelEndTimer) clearTimeout(wheelEndTimer);
    wheelEndTimer = setTimeout(() => {
      wheelEndTimer = null;
      if (wheelActive) {
        wheelActive = false;
        flushPendingInput();
        sendEv({ t: 'wheel', x: lastWheelX, y: lastWheelY, dx: 0, dy: 0, code: 1, phase: 'end' });
      }
    }, 140);
  }, { passive: false });

  function clearLongPressTimer() {
    if (touchState && touchState.lpTimer) {
      clearTimeout(touchState.lpTimer);
      touchState.lpTimer = 0;
    }
  }

  canvas.addEventListener('touchstart', (e) => {
    unlockBrowserAudioOnGesture();
    if (e.touches.length === 1) {
      const t0 = e.touches[0];
      const x = t0.clientX - vpOffX;
      const y = t0.clientY - vpOffY;
      clearLongPressTimer();
      touchState = {
        mode: 'single',
        x, y, lx: x, ly: y,
        moved: false, began: false, longPressed: false,
        startMs: performance.now(),
        lpTimer: setTimeout(() => {
          if (touchState && touchState.mode === 'single' && !touchState.moved) {
            touchState.longPressed = true;
            if (navigator.vibrate) { try { navigator.vibrate(12); } catch { /* ignore */ } }
            sendEv({ t: 'down', x: touchState.x, y: touchState.y, btn: 'right', clicks: 1 });
            sendEv({ t: 'up', x: touchState.x, y: touchState.y, btn: 'right', clicks: 1 });
          }
        }, 460),
      };
    } else if (e.touches.length === 2) {
      clearLongPressTimer();
      const t0 = e.touches[0];
      const t1 = e.touches[1];
      const mx = ((t0.clientX + t1.clientX) * 0.5) - vpOffX;
      const my = ((t0.clientY + t1.clientY) * 0.5) - vpOffY;
      const dist = Math.max(8, Math.hypot(t1.clientX - t0.clientX, t1.clientY - t0.clientY));
      touchState = {
        mode: 'pinch',
        mx, my,
        initDist: dist,
        lastDist: dist,
        pinched: false,
        startMs: performance.now(),
      };
    }
  }, { passive: true });

  canvas.addEventListener('touchmove', (e) => {
    if (!touchState) return;
    if (touchState.mode === 'single' && e.touches.length === 1) {
      if (touchState.longPressed) return;
      e.preventDefault();
      const t0 = e.touches[0];
      const cx = t0.clientX - vpOffX;
      const cy = t0.clientY - vpOffY;
      const dx = cx - touchState.lx;
      const dy = cy - touchState.ly;
      if (!touchState.moved && Math.hypot(cx - touchState.x, cy - touchState.y) >= 6) {
        touchState.moved = true;
        clearLongPressTimer();
      }
      if (touchState.moved) {
        touchState.lx = cx;
        touchState.ly = cy;
        tryOptimisticWheelScroll(t0.clientX, t0.clientY, dx, dy, false);
        const phase = touchState.began ? 'changed' : 'begin';
        touchState.began = true;
        sendEv({ t: 'wheel', x: touchState.x, y: touchState.y, dx, dy, code: 1, phase });
      }
    } else if (touchState.mode === 'pinch' && e.touches.length === 2) {
      e.preventDefault();
      const t0 = e.touches[0];
      const t1 = e.touches[1];
      const mx = ((t0.clientX + t1.clientX) * 0.5) - vpOffX;
      const my = ((t0.clientY + t1.clientY) * 0.5) - vpOffY;
      const dist = Math.max(8, Math.hypot(t1.clientX - t0.clientX, t1.clientY - t0.clientY));
      const deltaDist = dist - touchState.lastDist;
      if (Math.abs(dist - touchState.initDist) >= 10) {
        touchState.pinched = true;
      }
      if (touchState.pinched && Math.abs(deltaDist) >= 2) {
        const phase = touchState.began ? 'changed' : 'begin';
        touchState.began = true;
        touchState.lastDist = dist;
        touchState.mx = mx;
        touchState.my = my;
        // Positive dy zooms in K-lines & charts; Mods=2 (`C-wheel`) zooms standard views
        sendEv({
          t: 'wheel',
          x: mx,
          y: my,
          dx: 0,
          dy: deltaDist * 1.6,
          code: 1,
          phase,
          pinch: true,
        });
      }
    }
  }, { passive: false });

  canvas.addEventListener('touchend', (e) => {
    unlockBrowserAudioOnGesture();
    if (!touchState) return;
    clearLongPressTimer();
    if (touchState.mode === 'single') {
      if (!touchState.moved && !touchState.longPressed) {
        e.preventDefault();
        sendEv({ t: 'down', x: touchState.x, y: touchState.y, btn: 'left', clicks: 1 });
        sendEv({ t: 'up', x: touchState.x, y: touchState.y, btn: 'left', clicks: 1 });
      } else if (touchState.began) {
        sendEv({ t: 'wheel', x: touchState.x, y: touchState.y, dx: 0, dy: 0, code: 1, phase: 'end' });
      }
      touchState = null;
    } else if (touchState.mode === 'pinch' && e.touches.length === 0) {
      if (!touchState.pinched && (performance.now() - touchState.startMs) < 260) {
        e.preventDefault();
        sendEv({ t: 'down', x: touchState.mx, y: touchState.my, btn: 'right', clicks: 1 });
        sendEv({ t: 'up', x: touchState.mx, y: touchState.my, btn: 'right', clicks: 1 });
      } else if (touchState.began) {
        sendEv({ t: 'wheel', x: touchState.mx, y: touchState.my, dx: 0, dy: 0, code: 1, phase: 'end', pinch: true });
      }
      touchState = null;
    }
  }, { passive: false });

  canvas.addEventListener('touchcancel', () => {
    clearLongPressTimer();
    touchState = null;
  }, { passive: true });

  window.addEventListener('keydown', (e) => {
    unlockBrowserAudioOnGesture();
    if (activeFileReq && e.key === 'Escape') {
      e.preventDefault();
      cancelActiveFileReq();
      return;
    }
    if (composing || e.isComposing || e.keyCode === 229) return;
    const key = translateEmacsKey(e);
    if (!key || key === '__PASTE__') return;
    if (imeActive && document.activeElement === ime && key.length === 1 && !e.ctrlKey && !e.altKey && !e.metaKey) {
      return;
    }
    e.preventDefault();
    flushPendingInput();
    sendEv(e.repeat ? { t: 'key', key, repeat: true } : { t: 'key', key });
  });

  window.addEventListener('paste', (e) => {
    const text = e.clipboardData ? e.clipboardData.getData('text/plain') : '';
    if (!text) return;
    e.preventDefault();
    lastSyncedClipboard = text;
    if (ime) ime.value = '';
    flushPendingInput();
    sendEv({ t: 'clipboard', text, paste: Boolean(imeActive) });
  });

  if (ime) {
    ime.addEventListener('compositionstart', () => {
      composing = true;
    });
    ime.addEventListener('compositionupdate', (e) => {
      composing = true;
      const text = e.data || '';
      sendEv({ t: 'ime', code: text ? 1 : 0, text, caret: text.length });
    });
    ime.addEventListener('compositionend', (e) => {
      composing = false;
      const text = e.data || ime.value || '';
      ime.value = '';
      if (text) {
        sendEv({ t: 'text', text });
      } else {
        sendEv({ t: 'ime', code: 0, text: '', caret: 0 });
      }
    });
    ime.addEventListener('input', (e) => {
      if (composing || e.isComposing) return;
      const text = ime.value;
      ime.value = '';
      if (text) sendEv({ t: 'text', text });
    });
  }

  let resizeTimer = null;
  function notifyResize() {
    syncCanvasBackingStore();
    if (resizeTimer) clearTimeout(resizeTimer);
    resizeTimer = setTimeout(() => {
      sendEv({ t: 'resize', w: vw, h: vh, dpr });
    }, 12);
  }
  window.addEventListener('resize', notifyResize);
  if (window.visualViewport) {
    window.visualViewport.addEventListener('resize', notifyResize);
    window.visualViewport.addEventListener('scroll', syncCanvasBackingStore);
  }

  if (window.matchMedia) {
    const mq = window.matchMedia('(prefers-color-scheme: light)');
    const onSchemeChange = (ev) => {
      const next = ev.matches ? 'light' : 'dark';
      bgColor = ev.matches ? '#f6f7f9' : '#14171f';
      sendEv({ t: 'scheme', scheme: next });
    };
    if (typeof mq.addEventListener === 'function') {
      mq.addEventListener('change', onSchemeChange);
    }
  }

  async function hydrateOpenSourceWebFonts() {
    if (!document.fonts || typeof window.FontFace !== 'function') return;
    // Detect whether the client OS already provides a local CJK/code font family
    const hasLocalFont = (fam) => {
      try {
        const probe = document.createElement('canvas').getContext('2d');
        const sample = '永MW0123456789';
        probe.font = `16px monospace`;
        const wMono = probe.measureText(sample).width;
        probe.font = `16px sans-serif`;
        const wSans = probe.measureText(sample).width;
        probe.font = `16px "${fam}", monospace`;
        const w1 = probe.measureText(sample).width;
        probe.font = `16px "${fam}", sans-serif`;
        const w2 = probe.measureText(sample).width;
        return Math.abs(w1 - wMono) > 0.1 && Math.abs(w2 - wSans) > 0.1 && Math.abs(w1 - w2) < 0.1;
      } catch {
        return false;
      }
    };
    try {
      const resp = await fetch('/_egaf/fonts.json', { credentials: 'same-origin' });
      if (!resp.ok) return;
      const list = await resp.json();
      if (!Array.isArray(list) || !list.length) return;
      let loadedAny = false;
      for (const f of list) {
        if (!f || !f.family || !f.url || /pragmata/i.test(f.family)) continue;
        // Skip HTTP download when client OS already has this font installed locally!
        if (hasLocalFont(f.family)) continue;
        // Only pull WOFF2/WOFF over network automatically (desktop merged TTFs can fail Chromium OTS)
        if (f.format !== 'woff2' && f.format !== 'woff') continue;
        try {
          const face = new window.FontFace(
            f.family,
            `local("${f.family}"), url("${f.url}") format("${f.format}")`,
            { weight: f.weight || 'normal', style: f.style || 'normal', display: 'swap' }
          );
          const readyFace = await face.load();
          document.fonts.add(readyFace);
          loadedAny = true;
        } catch { /* ignore OTS rejection without poisoning document.fonts */ }
      }
      if (loadedAny) {
        fontCssCache.clear();
        requestPaint();
      }
    } catch { /* offline / cached */ }
  }
  hydrateOpenSourceWebFonts();

  if ('serviceWorker' in navigator) {
    window.addEventListener('load', () => {
      navigator.serviceWorker.register('/_egaf/sw.js', { scope: '/' }).catch(() => {});
    });
  }

  window.addEventListener('beforeinstallprompt', (e) => {
    deferredInstallPrompt = e;
  });

  if (isStandalonePwa() && navigator.keyboard && typeof navigator.keyboard.lock === 'function') {
    navigator.keyboard.lock(['KeyN', 'KeyW', 'KeyT']).catch(() => {});
  }

  function connect() {
    if (reconnectTimer) {
      clearTimeout(reconnectTimer);
      reconnectTimer = null;
    }
    syncCanvasBackingStore();
    const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    const scheme = window.matchMedia && window.matchMedia('(prefers-color-scheme: light)').matches ? 'light' : 'dark';
    const prefs = readDevicePrefs();
    const qs = new URLSearchParams({
      app: appSlug,
      tab: tabSessionId,
      vw: String(vw),
      vh: String(vh),
      dpr: String(dpr),
      scheme,
    });
    if (location.hash) qs.set('route', location.hash);
    if (prefs.theme) qs.set('theme', prefs.theme);
    if (prefs.fontPreset) qs.set('font', prefs.fontPreset);
    if (typeof prefs.uiScale === 'number') qs.set('scale', String(prefs.uiScale));
    if (isStandalonePwa()) qs.set('standalone', '1');
    const url = `${proto}//${location.host}/_egaf/ws?${qs.toString()}`;

    ws = new WebSocket(url);
    ws.binaryType = 'arraybuffer';

    ws.addEventListener('open', () => {
      reconnectDelay = 250;
      setStatus('');
      hideFilePickerBar();
      resetAllSurfaces();
      requestPaint();
    });

    ws.addEventListener('message', (ev) => {
      if (ev.data instanceof ArrayBuffer) {
        decodeBinaryFrame(ev.data);
      } else if (typeof ev.data === 'string') {
        handleHostMessage(ev.data);
      }
    });

    ws.addEventListener('close', () => {
      hideFilePickerBar();
      setStatus('连接已断开，正在重连…');
      reconnectTimer = setTimeout(() => {
        reconnectDelay = Math.min(3000, Math.round(reconnectDelay * 1.5));
        connect();
      }, reconnectDelay);
    });

    ws.addEventListener('error', () => {
      try { ws.close(); } catch { /* ignore */ }
    });
  }

  // Read-only diagnostics hook (`window.__EGAF_STATS__`)
  window.__EGAF_STATS__ = () => {
    const base = ensureSurface(0);
    const floats = sortedFloatingSurfaces();
    return {
      items: base.items.size,
      groups: base.groups.size,
      drawList: base.drawList.length,
      scrollZones: base.scrollZones.length,
      floatingSurfaces: floats.map((f) => ({
        sid: f.sid, x: f.x, y: f.y, w: f.w, h: f.h, z: f.z,
        modal: f.modal, items: f.items.size,
      })),
      vw,
      vh,
      dpr,
      tabId: tabSessionId,
      route: location.hash || '',
      devicePrefs: readDevicePrefs(),
      standalone: isStandalonePwa(),
      mediaActive: Boolean(audioEl && audioEl.src && !audioEl.paused),
      cursor: canvas.style.cursor || 'default',
    };
  };

  window.__EGAF_INSTALL_PWA__ = async () => {
    if (!deferredInstallPrompt) return false;
    deferredInstallPrompt.prompt();
    const res = await deferredInstallPrompt.userChoice;
    deferredInstallPrompt = null;
    return res && res.outcome === 'accepted';
  };

  resetAllSurfaces();
  syncCanvasBackingStore();
  connect();
})();
