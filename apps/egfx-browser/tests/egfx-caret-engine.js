// Run the caret engine against small jsdom pages.
// Usage: node egfx-caret-engine.js ASSET-FILE
// Prints one JSON object with a result per case; exits 3 when jsdom
// can't be loaded.
'use strict';
const fs = require('fs');
let JSDOM;
try { ({ JSDOM } = require('jsdom')); } catch (e) { process.exit(3); }
const asset = fs.readFileSync(process.argv[2], 'utf8');

// jsdom has no layout: each element's rect comes from its data-rect
// attribute, "left top width height", and a range's rects are those of
// its start container's element.  jsdom has no Selection.modify either:
// the fake moves the focus one character and records each call.
function rectOf(el) {
  const r = ((el && el.getAttribute && el.getAttribute('data-rect')) || '0 0 0 0')
    .split(' ').map(Number);
  return { left: r[0], top: r[1], width: r[2], height: r[3],
           right: r[0] + r[2], bottom: r[1] + r[3], x: r[0], y: r[1] };
}

function stubLayout(win, log) {
  win.HTMLElement.prototype.getBoundingClientRect = function () { return rectOf(this); };
  const elementOf = range => {
    const n = range.startContainer;
    return n.nodeType === 1 ? n : n.parentElement;
  };
  win.Range.prototype.getBoundingClientRect = function () { return rectOf(elementOf(this)); };
  // A collapsed range between elements has no box, as in a browser; nor
  // has one in the text of a data-norect element (a line end).  A range
  // within such text gets 10px per character, 5px in from the element's
  // left edge, so the marker shows which character was measured.
  win.Range.prototype.getClientRects = function () {
    const n = this.startContainer, el = elementOf(this);
    if (this.collapsed && n.nodeType === 1) return [];
    const r = rectOf(el);
    if (n.nodeType === 3 && el.hasAttribute('data-norect')) {
      if (this.collapsed || this.endContainer !== n) return [];
      const left = r.left + 5 + this.startOffset * 10;
      const right = r.left + 5 + this.endOffset * 10;
      return [{ left, right, top: r.top, bottom: r.bottom,
                width: right - left, height: r.height }];
    }
    return r.width || r.height ? [r] : [];
  };
  win.Selection.prototype.modify = function (alter, direction, granularity) {
    log.modify.push([alter, direction, granularity]);
    const n = this.focusNode;
    const len = n.nodeType === 3 ? n.nodeValue.length : n.childNodes.length;
    const o = Math.max(0, Math.min(len, this.focusOffset + (direction === 'forward' ? 1 : -1)));
    if (alter === 'move') this.collapse(n, o); else this.extend(n, o);
  };
  win.scrollBy = function (x, y) { log.scroll.push([x, y]); };
}

function page(html) {
  const dom = new JSDOM('<!doctype html><html><head></head><body>' + html + '</body></html>',
                        { url: 'https://example.com/', runScripts: 'outside-only',
                          pretendToBeVisual: true });
  const win = dom.window;
  const log = { modify: [], scroll: [], sync: 0, syncAt: [], sent: [] };
  stubLayout(win, log);
  // Each sync records the focus offset it saw, so a test can tell a sync
  // after the step from one before it.
  win.__egfxBridge = { syncSelection() {
                         log.sync++;
                         log.syncAt.push(win.getSelection().focusOffset);
                         return true; },
                       send(m) { log.sent.push(m); } };
  win.eval(asset);
  return { win, log, C: win.__egfxCaret };
}

const markers = win => win.document.querySelectorAll('#__egfx_caret_marker').length;
const styles = win => win.document.querySelectorAll('#__egfx_caret_css').length;
const click = win => win.document.body.dispatchEvent(
  new win.MouseEvent('mousedown', { bubbles: true }));

function selectText(win, el, from, to) {
  const s = win.getSelection();
  s.removeAllRanges();
  const r = win.document.createRange();
  r.setStart(el.firstChild, from);
  r.setEnd(el.firstChild, to);
  s.addRange(r);
}

function main() {
  const out = {};
  let p;

  // No selection: the caret starts in the first paragraph inside the
  // viewport, collapsed, with one marker drawn on it.
  p = page('<p id="above" data-rect="0 -200 300 20">Above the view</p>'
           + '<p id="first" data-rect="10 30 300 20">First visible</p>'
           + '<p data-rect="10 60 300 20">Second</p>');
  let r = p.C.enter();
  let s = p.win.getSelection();
  let m = p.win.document.getElementById('__egfx_caret_marker');
  out.enter = { result: r, collapsed: s.isCollapsed,
                inFirst: s.focusNode.parentElement.id === 'first',
                markers: markers(p.win), sync: p.log.sync,
                markerTop: m && m.style.top, markerLeft: m && m.style.left,
                pointerEvents: m && m.style.pointerEvents,
                position: m && m.style.position,
                markerStyle: m && m.getAttribute('style'),
                styleIsDarkreader: !!p.win.document.querySelector('style#__egfx_caret_css.darkreader') };

  // Extending twice calls modify with those arguments and syncs after
  // each step; moving collapses again.
  p.log.sync = 0;
  p.log.syncAt = [];
  const offsets = [];
  const e1 = p.C.move('extend', 'forward', 'character');
  offsets.push(p.win.getSelection().focusOffset);
  const e2 = p.C.move('extend', 'forward', 'character');
  offsets.push(p.win.getSelection().focusOffset);
  out.extend = { results: [e1, e2], modify: p.log.modify.slice(), sync: p.log.sync,
                 text: String(p.win.getSelection()), syncAt: p.log.syncAt.slice(),
                 offsets };
  const mv = p.C.move('move', 'backward', 'word');
  out.move = { result: mv, last: p.log.modify[p.log.modify.length - 1],
               collapsed: p.win.getSelection().isCollapsed, sync: p.log.sync };

  // Collapse drops the extent to the focus end and syncs.
  p.C.move('extend', 'forward', 'character');
  p.C.move('extend', 'forward', 'character');
  const syncBefore = p.log.sync;
  const col = p.C.collapse();
  s = p.win.getSelection();
  out.collapse = { result: col, collapsed: s.isCollapsed, offset: s.focusOffset,
                   synced: p.log.sync - syncBefore };

  // Bad arguments throw and change nothing.
  const bad = [['jump', 'forward', 'character'], ['move', 'up', 'character'],
               ['move', 'forward', 'sentence']].map(a => {
    try { p.C.move(a[0], a[1], a[2]); return null; } catch (err) { return String(err.message); }
  });
  out.badArgs = { errors: bad };

  // An existing selection is kept and starts visual state.
  p = page('<p id="t" data-rect="0 10 300 20">Hello brave world</p>');
  selectText(p.win, p.win.document.getElementById('t'), 6, 11);
  r = p.C.enter();
  out.visual = { result: r, text: String(p.win.getSelection()), markers: markers(p.win) };

  // Entering twice adds no second marker, style or listener.
  p = page('<p data-rect="0 10 300 20">Text</p>');
  p.C.enter();
  p.C.enter();
  click(p.win);
  out.twice = { markers: markers(p.win), styles: styles(p.win), sent: p.log.sent.slice() };

  // Focus in a field (including inside Shadow DOM) refuses and draws nothing.
  p = page('<input id="i" value="x"><p data-rect="0 10 300 20">Text</p>');
  p.win.document.getElementById('i').focus();
  out.editable = { result: p.C.enter(), markers: markers(p.win) };
  p = page('<div id="ce" contenteditable="true" tabindex="0">Edit</div>');
  p.win.document.getElementById('ce').focus();
  out.contentEditable = { result: p.C.enter(), markers: markers(p.win) };
  p = page('<div id="host"></div><p data-rect="0 10 300 20">Text</p>');
  const host = p.win.document.getElementById('host');
  const shadow = host.attachShadow({ mode: 'open' });
  const sInput = p.win.document.createElement('input');
  shadow.appendChild(sInput);
  sInput.focus();
  out.shadowEditable = { result: p.C.enter(), markers: markers(p.win) };

  // No text at all refuses too.
  p = page('');
  out.empty = { result: p.C.enter(), markers: markers(p.win) };

  // Text with no visible box is still a place to start.
  p = page('<p id="h">Hidden layout</p>');
  r = p.C.enter();
  out.noLayout = { result: r, inH: p.win.getSelection().focusNode.parentElement.id === 'h' };

  // A caret below the viewport scrolls down by the overshoot plus the
  // margin; above, up; inside, not at all.
  const h = 768;
  p = page('<p id="a" data-rect="0 10 300 20">Inside</p>');
  p.C.enter();
  p.C.move('move', 'forward', 'character');
  const inside = p.log.scroll.slice();
  p.win.document.getElementById('a').setAttribute('data-rect', '0 ' + (h + 100) + ' 300 20');
  p.C.move('move', 'forward', 'character');
  const below = p.log.scroll.slice();
  p.log.scroll = [];
  p.win.document.getElementById('a').setAttribute('data-rect', '0 -50 300 20');
  p.C.move('move', 'forward', 'character');
  out.scroll = { inside, below, above: p.log.scroll.slice(), innerHeight: p.win.innerHeight };

  // A caret between elements (a document boundary step lands on the
  // body) is drawn at the end of the text before it, which scrolls into
  // view; with nothing before it, at the start of the text after it.
  p = page('<p id="a" data-rect="0 10 100 20">Top</p>'
           + '<div><p id="b" data-rect="0 900 200 20">Last <b data-rect="50 900 30 20">words</b></p></div>');
  p.C.enter();
  const body = p.win.document.body;
  p.win.getSelection().collapse(body, body.childNodes.length);
  p.log.scroll = [];
  p.C.move('move', 'forward', 'documentboundary');
  m = p.win.document.getElementById('__egfx_caret_marker');
  const atEnd = { scroll: p.log.scroll.slice(), left: m.style.left, top: m.style.top };
  p.win.getSelection().collapse(body, 0);
  p.log.scroll = [];
  p.C.move('move', 'backward', 'documentboundary');
  out.boundary = { atEnd, atStart: { scroll: p.log.scroll.slice(), left: m.style.left,
                                     top: m.style.top } };

  // A mousedown in the page reports the click once.
  p = page('<p data-rect="0 10 300 20">Text</p>');
  p.C.enter();
  click(p.win);
  out.click = { sent: p.log.sent.slice() };

  // Exit removes marker, style and listener and keeps the selection.
  p = page('<p id="t" data-rect="0 10 300 20">Hello brave world</p>');
  p.C.enter();
  p.C.move('extend', 'forward', 'character');
  p.C.move('extend', 'forward', 'character');
  const kept = String(p.win.getSelection());
  const ex = p.C.exit();
  click(p.win);
  out.exit = { result: ex, markers: markers(p.win), styles: styles(p.win),
               sent: p.log.sent.slice(), text: String(p.win.getSelection()), kept };

  // A caret at a line end with no box of its own is drawn at the end of
  // the character before it; at the start of the text, at the start of
  // the character after it.
  p = page('<p id="n" data-norect data-rect="20 40 200 20">Line</p>');
  p.C.enter();
  const line = p.win.document.getElementById('n').firstChild;
  m = p.win.document.getElementById('__egfx_caret_marker');
  p.win.getSelection().collapse(line, 4);
  p.C.collapse();
  const lineEnd = { left: m.style.left, top: m.style.top };
  p.win.getSelection().collapse(line, 0);
  p.C.collapse();
  out.noRect = { atEnd: lineEnd, atStart: { left: m.style.left, top: m.style.top } };

  // A WebView without Selection.modify refuses the step.
  p = page('<p data-rect="0 10 300 20">Text</p>');
  p.C.enter();
  delete p.win.Selection.prototype.modify;
  out.unsupported = { result: p.C.move('move', 'forward', 'character') };

  // Without the bridge the engine still enters and steps.
  p = page('<p data-rect="0 10 300 20">Text</p>');
  delete p.win.__egfxBridge;
  out.noBridge = { enter: p.C.enter(), move: p.C.move('move', 'forward', 'character') };

  // With nativeScroll the engine scrolls nothing itself: a step past the
  // viewport owes the overshoot plus the margin, which takeScroll hands
  // over once.  A second step before that scroll lands counts it as done:
  // ending 60px past the scrolled viewport it owes 60 + 40, not the 260
  // it would from scrollY 0;
  // with no scroll owed, nothing.  The owed scroll stops at the page end.
  p = page('<p id="a" data-rect="0 10 300 20">Inside</p>');
  Object.defineProperty(p.win.document.documentElement, 'scrollHeight', { value: 10000 });
  p.C.enter({ nativeScroll: true });
  const owed = [];
  const el = p.win.document.getElementById('a');
  el.setAttribute('data-rect', '0 ' + (h + 100) + ' 300 20');
  p.C.move('move', 'forward', 'character');
  owed.push(p.C.takeScroll());
  el.setAttribute('data-rect', '0 ' + (h + 200) + ' 300 20');
  p.C.move('move', 'forward', 'character');
  owed.push(p.C.takeScroll());
  owed.push(p.C.takeScroll());
  const scrolledByJs = p.log.scroll.length > 0;
  p = page('<p id="a" data-rect="0 10 300 20">Inside</p>');
  Object.defineProperty(p.win.document.documentElement, 'scrollHeight', { value: h + 20 });
  p.C.enter({ nativeScroll: true });
  p.win.document.getElementById('a').setAttribute('data-rect', '0 ' + (h + 100) + ' 300 20');
  p.C.move('move', 'forward', 'character');
  out.nativeScroll = { scrollBy: scrolledByJs, owed, clamped: p.C.takeScroll() };

  // The start-position walk gives up after 2000 text nodes: past them a
  // visible paragraph is not reached, and the first text is used.
  p = page('<p id="f">x</p>' + '<p>x</p>'.repeat(2000)
           + '<p id="v" data-rect="0 10 300 20">Visible</p>');
  p.C.enter();
  out.scanCap = { inFirst: p.win.getSelection().focusNode.parentElement.id === 'f' };

  // A step after the page lost its selection reports it.
  p = page('<p data-rect="0 10 300 20">Text</p>');
  p.C.enter();
  p.win.getSelection().removeAllRanges();
  out.lost = { result: p.C.move('move', 'forward', 'character') };

  // Loading the engine again keeps the live object.
  p = page('<p data-rect="0 10 300 20">Text</p>');
  const firstApi = p.C;
  p.C.enter();
  p.win.eval(asset);
  out.reload = { same: p.win.__egfxCaret === firstApi, version: p.win.__egfxCaret.version,
                 markers: markers(p.win) };

  process.stdout.write(JSON.stringify(out));
  process.exit(0);
}

try { main(); } catch (e) { process.stderr.write(String(e && e.stack || e)); process.exit(1); }
