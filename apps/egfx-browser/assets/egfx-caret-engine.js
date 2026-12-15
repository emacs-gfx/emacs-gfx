/* egfx-caret-engine.js: the page side of egfx-browser's caret mode.
 *
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * window.__egfxCaret:
 *   version        2; Emacs checks it before every call
 *   enter(opts)    start a session: keep a non-collapsed selection
 *                  ({ok:true, visual:true}), or collapse the selection
 *                  at the first text in the viewport ({ok:true,
 *                  visual:false}).  {ok:false, reason:'editable'} when
 *                  focus is in a page field, {ok:false, reason:'empty'}
 *                  when the page has no text.  Idempotent.  With
 *                  opts.nativeScroll the engine never scrolls itself:
 *                  steps add the scroll they need to takeScroll().
 *   move(alter, direction, granularity)
 *                  one Selection.modify step: ALTER 'move' collapses,
 *                  'extend' grows the selection from its anchor.
 *                  Returns {ok:true, collapsed}, or {ok:false, reason}
 *                  with 'lost' (no selection) or 'unsupported'.
 *   collapse()     collapse to the focus end; returns as move
 *   takeScroll()   the CSS pixels the steps since the last call want
 *                  scrolled (nativeScroll only), and reset it to 0
 *   exit()         remove the marker and listeners, keep the selection
 *
 * A collapsed selection draws no caret on a page that is not editable,
 * so the engine draws its own marker at the focus end, fixed over the
 * viewport and click-through, and scrolls the page when a step leaves
 * the viewport.  In WKWebView a scroll from JavaScript leaves the
 * highlight and marker unpainted, so there Emacs passes nativeScroll and
 * scrolls with a wheel event.  Every step ends with __egfxBridge.syncSelection(): the
 * bridge otherwise restores the last non-collapsed range 25 ms after a
 * collapse it did not see coming.  A mousedown in the page sends
 * egfx:caret:click, which ends the session in Emacs.  Loading the script
 * again keeps the live session.
 */
(function () {
  'use strict';
  if (window.__egfxCaret && window.__egfxCaret.version === 2) return;

  var MARKER_ID = '__egfx_caret_marker';
  var STYLE_ID = '__egfx_caret_css';
  var MARGIN = 40;
  /* Text nodes the start-position fallback measures before it gives up
     looking for a visible one. */
  var START_SCAN = 2000;
  var ALTERS = ['move', 'extend'];
  var DIRECTIONS = ['forward', 'backward'];
  var GRANULARITIES = ['character', 'word', 'line', 'lineboundary', 'documentboundary'];
  var onDown = null;
  var onScroll = null;
  /* nativeScroll state: the scroll owed to Emacs, and the scroll position
     asked for and not yet reached, with when it was asked for. */
  var nativeScroll = false;
  var owed = 0;
  var target = null;
  var targetAt = 0;
  /* How long a scroll asked of Emacs counts as on its way. */
  var TARGET_MS = 1000;

  function bridge() { return window.__egfxBridge || null; }

  function sync() {
    var b = bridge();
    if (b && typeof b.syncSelection === 'function') b.syncSelection();
  }

  function deepActive() {
    var el = document.activeElement;
    while (el && el.shadowRoot && el.shadowRoot.activeElement && el.shadowRoot.activeElement !== el) {
      el = el.shadowRoot.activeElement;
    }
    return el;
  }

  function isEditable(el) {
    if (!el || el.nodeType !== 1 || el.disabled || el.readOnly) return false;
    var t = el.localName;
    if (t === 'textarea' || t === 'select') return true;
    if (t === 'input') {
      var ty = (el.type || 'text').toLowerCase();
      return ['button', 'submit', 'reset', 'checkbox', 'radio', 'range', 'file',
              'image', 'color', 'hidden'].indexOf(ty) < 0;
    }
    if (el.isContentEditable) return true;
    var ce = el.closest && el.closest('[contenteditable]');
    return !!(ce && ce.getAttribute('contenteditable') !== 'false');
  }

  function isText(node) {
    if (!node || node.nodeType !== 3 || !/\S/.test(node.nodeValue)) return false;
    var p = node.parentElement;
    if (!p || p.id === MARKER_ID) return false;
    var t = p.localName;
    return t !== 'script' && t !== 'style' && t !== 'noscript' && t !== 'template';
  }

  function visible(r) {
    return r && (r.width > 0 || r.height > 0)
      && r.bottom > 0 && r.top < window.innerHeight;
  }

  /* The text position under a point, or null when there is no text. */
  function pointPosition(x, y) {
    var node = null, offset = 0;
    if (document.caretPositionFromPoint) {
      var cp = document.caretPositionFromPoint(x, y);
      if (cp) { node = cp.offsetNode; offset = cp.offset; }
    } else if (document.caretRangeFromPoint) {
      var cr = document.caretRangeFromPoint(x, y);
      if (cr) { node = cr.startContainer; offset = cr.startOffset; }
    }
    return isText(node) ? { node: node, offset: offset } : null;
  }

  /* Where a fresh caret starts: the first text in the viewport, else the
     first text with a box, else the first text at all, looking at no
     more than START_SCAN text nodes. */
  function startPosition() {
    var w = window.innerWidth, h = window.innerHeight;
    var ys = [8, MARGIN, h * 0.15, h * 0.3], xs = [w * 0.33, w * 0.5];
    for (var i = 0; i < ys.length; i++) {
      for (var j = 0; j < xs.length; j++) {
        var hit = pointPosition(xs[j], ys[i]);
        if (hit) return hit;
      }
    }
    var root = document.body || document.documentElement;
    if (!root) return null;
    var walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    var first = null, boxed = null, range = document.createRange(), seen = 0;
    for (var n = walker.nextNode(); n && seen < START_SCAN; n = walker.nextNode()) {
      if (!isText(n)) continue;
      seen++;
      if (!first) first = n;
      range.selectNodeContents(n);
      var r = range.getBoundingClientRect();
      if (visible(r)) return { node: n, offset: 0 };
      if (!boxed && r && (r.width > 0 || r.height > 0)) boxed = n;
    }
    var pick = boxed || first;
    return pick ? { node: pick, offset: 0 } : null;
  }

  /* The deepest text node with visible text at the end (or, with FIRST,
     the start) of NODE, or null. */
  function edgeText(node, first) {
    if (isText(node)) return node;
    var kids = node && node.childNodes;
    if (!kids) return null;
    for (var i = 0; i < kids.length; i++) {
      var t = edgeText(kids[first ? i : kids.length - 1 - i], first);
      if (t) return t;
    }
    return null;
  }

  /* A zero-width rect at the end (or, with AT-START, the start) of the
     character of text node N at OFFSET, or null when it has no box. */
  function charEdge(n, offset, atStart) {
    var r = document.createRange();
    r.setStart(n, offset);
    r.setEnd(n, offset + 1);
    var rects = r.getClientRects();
    if (!rects || !rects.length) return null;
    var b = rects[atStart ? 0 : rects.length - 1];
    var x = atStart ? b.left : b.right;
    return { left: x, right: x, top: b.top, bottom: b.bottom, width: 0, height: b.height };
  }

  /* The client rect of the selection's focus end, or null.  A collapsed
     range between elements (a document boundary step leaves the focus on
     the body) has no box: the caret is then the end of the text before
     it, or else the start of the text after it. */
  function focusRect() {
    var s = window.getSelection();
    if (!s || s.rangeCount === 0 || !s.focusNode) return null;
    var n = s.focusNode, o = s.focusOffset, r = document.createRange();
    try { r.setStart(n, o); } catch (e) { return null; }
    r.collapse(true);
    var rects = r.getClientRects();
    if (rects && rects.length) return rects[rects.length - 1];
    var before = null, after = null, t;
    if (n.nodeType === 3) {
      if (o > 0) before = charEdge(n, o - 1, false);
      if (!before && o < n.nodeValue.length) after = charEdge(n, o, true);
    } else {
      for (var i = o - 1; i >= 0 && !before; i--) {
        t = edgeText(n.childNodes[i], false);
        if (t) before = charEdge(t, t.nodeValue.length - 1, false);
      }
      for (var j = o; j < n.childNodes.length && !before && !after; j++) {
        t = edgeText(n.childNodes[j], true);
        if (t) after = charEdge(t, 0, true);
      }
    }
    if (before || after) return before || after;
    var el = n.nodeType === 1 ? n : n.parentElement;
    return el ? el.getBoundingClientRect() : null;
  }

  function ensureMarker() {
    if (!document.getElementById(STYLE_ID)) {
      var st = document.createElement('style');
      st.id = STYLE_ID;
      /* Dark Reader leaves styles of this class alone. */
      st.className = 'darkreader';
      st.textContent = '#' + MARKER_ID + '{position:fixed;pointer-events:none;'
        + 'user-select:none;-webkit-user-select:none;'
        + 'z-index:2147483647;width:2px;background:#3884ff;'
        + 'box-shadow:0 0 0 1px rgba(255,255,255,0.6);}';
      (document.head || document.documentElement).appendChild(st);
    }
    var m = document.getElementById(MARKER_ID);
    if (!m) {
      m = document.createElement('div');
      m.id = MARKER_ID;
      m.setAttribute('aria-hidden', 'true');
      /* Inline copies of the stylesheet's rules, which a page rule can
         beat.  The marker is the document's last node: without
         user-select a document boundary step puts the caret inside it. */
      m.style.position = 'fixed';
      m.style.pointerEvents = 'none';
      m.style.setProperty('user-select', 'none');
      m.style.setProperty('-webkit-user-select', 'none');
      document.documentElement.appendChild(m);
    }
    return m;
  }

  /* Draw the marker at R, the focus end's rect, measured when omitted. */
  function draw(r) {
    if (r === undefined) r = focusRect();
    var m = ensureMarker();
    if (!r) { m.style.display = 'none'; return; }
    m.style.display = '';
    m.style.left = r.left + 'px';
    m.style.top = r.top + 'px';
    m.style.height = Math.max(r.height, 12) + 'px';
  }

  /* Pixels between the scroll position asked of Emacs and the one now:
     a scroll on its way that the next step must count as done. */
  function lag() {
    if (target === null) return 0;
    var d = target - window.scrollY;
    if (Math.abs(d) < 1 || Date.now() - targetAt > TARGET_MS) { target = null; return 0; }
    return d;
  }

  /* Scroll by the overshoot plus MARGIN when the focus end has left the
     viewport, then draw the marker where it now is.  With nativeScroll,
     owe the scroll to Emacs instead, clamped to the page; the scroll
     listener redraws the marker once it lands. */
  function reveal() {
    var r = focusRect();
    if (r) {
      var h = window.innerHeight, d = lag(), dy = 0;
      if (r.bottom - d > h) dy = r.bottom - d - h + MARGIN;
      else if (r.top - d < 0) dy = r.top - d - MARGIN;
      if (dy && nativeScroll) {
        var root = document.scrollingElement || document.documentElement;
        var from = window.scrollY + d;
        var to = Math.max(0, Math.min(from + dy, root.scrollHeight - h));
        if (to !== from) {
          owed += to - from;
          target = to;
          targetAt = Date.now();
        }
      } else if (dy) {
        window.scrollBy(0, dy);
        r = undefined;
      }
    }
    draw(r);
  }

  function takeScroll() {
    var d = owed;
    owed = 0;
    return d;
  }

  function listen() {
    if (onDown) return;
    onDown = function () {
      var b = bridge();
      if (b && typeof b.send === 'function') b.send('egfx:caret:click');
    };
    var pending = false;
    onScroll = function () {
      if (pending || !document.getElementById(MARKER_ID)) return;
      if (!window.requestAnimationFrame) { draw(); return; }
      pending = true;
      window.requestAnimationFrame(function () {
        pending = false;
        if (document.getElementById(MARKER_ID)) draw();
      });
    };
    window.addEventListener('mousedown', onDown, true);
    window.addEventListener('scroll', onScroll, true);
  }

  function enter(opts) {
    if (isEditable(deepActive())) return { ok: false, reason: 'editable' };
    nativeScroll = !!(opts && opts.nativeScroll);
    var s = window.getSelection();
    var visual = !!(s && s.rangeCount > 0 && !s.isCollapsed);
    if (!visual) {
      var at = startPosition();
      if (!at) return { ok: false, reason: 'empty' };
      s.collapse(at.node, at.offset);
    }
    sync();
    listen();
    reveal();
    return { ok: true, visual: visual };
  }

  function check(value, allowed, what) {
    if (allowed.indexOf(value) < 0) throw new Error('egfx-caret: bad ' + what + ' ' + value);
  }

  function move(alter, direction, granularity) {
    check(alter, ALTERS, 'alter');
    check(direction, DIRECTIONS, 'direction');
    check(granularity, GRANULARITIES, 'granularity');
    var s = window.getSelection();
    if (!s || s.rangeCount === 0) return { ok: false, reason: 'lost' };
    if (typeof s.modify !== 'function') return { ok: false, reason: 'unsupported' };
    s.modify(alter, direction, granularity);
    sync();
    reveal();
    return { ok: true, collapsed: s.isCollapsed };
  }

  function collapse() {
    var s = window.getSelection();
    if (!s || s.rangeCount === 0) return { ok: false, reason: 'lost' };
    s.collapse(s.focusNode, s.focusOffset);
    sync();
    reveal();
    return { ok: true, collapsed: true };
  }

  function exit() {
    if (onDown) {
      window.removeEventListener('mousedown', onDown, true);
      window.removeEventListener('scroll', onScroll, true);
      onDown = onScroll = null;
    }
    owed = 0;
    target = null;
    [MARKER_ID, STYLE_ID].forEach(function (id) {
      var el = document.getElementById(id);
      if (el) el.remove();
    });
    return true;
  }

  window.__egfxCaret = { version: 2, enter: enter, move: move,
                         collapse: collapse, takeScroll: takeScroll, exit: exit };
})();
