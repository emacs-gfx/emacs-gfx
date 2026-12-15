// Run the clip engine's code extractor against a fixture page in jsdom.
// Usage: node egfx-clip-engine.js ASSET-FILE FIXTURE
//        node egfx-clip-engine.js ASSET-FILE FIXTURE run DEFUDDLE-FILE
//        node egfx-clip-engine.js ASSET-FILE FIXTURE hints SCRIPT-FILE [VARIANT]
// The first form prints one JSON object comparing `codeText' with the
// code text `prepareWorkDocument' preserves for each data-case block; the
// second prints the Markdown and Org that `run' clips from the fixture,
// for diffing two engine versions; the third evaluates a `code' Link
// Hints script (what `egfx-browser--hints-start' sends) on the fixture
// without the engine loaded, and reports the badged elements and what
// activating one returns.  VARIANT picks another run of the third form:
// `follow' (tags a `follow' script badges), `throwing' (an engine whose
// calls throw), `skips' (a CodeMirror 5 block and a blank pre added) or
// `raw' (the script's value on a page without, then with, the engine).
// Exits 3 when jsdom can't be loaded.
'use strict';
const fs = require('fs');
let JSDOM;
try { ({ JSDOM } = require('jsdom')); } catch (e) { process.exit(3); }
const asset = fs.readFileSync(process.argv[2], 'utf8');
const fixture = fs.readFileSync(process.argv[3], 'utf8');

// jsdom has no layout, so the extractor never takes its innerText fast
// path: this covers the structural walk only.
function page(extra, bare) {
  const dom = new JSDOM(fixture, { url: 'https://example.com/code-blocks', runScripts: 'outside-only',
                                   pretendToBeVisual: true });
  const win = dom.window;
  if (extra) win.eval(extra);
  if (!bare) win.eval(asset);
  return { win, doc: win.document, E: win.__egfxClipEngine };
}

// Give every fixture element its own box, one per 7px row, inside a tall
// viewport, so the hint script's visibility test and rect dedupe pass.
function stubRects(win) {
  const index = new Map();
  win.document.querySelectorAll('*').forEach((el, i) => index.set(el, i));
  Object.defineProperty(win, 'innerHeight', { value: 100000 });
  win.Element.prototype.getClientRects = function () {
    const i = index.get(this);
    if (i === undefined) return [];
    return [{ left: 0, top: i * 7, width: 100, height: 6, right: 100, bottom: i * 7 + 6 }];
  };
}

const THROWING_ENGINE = 'window.__egfxClipEngine={version:3,'
  + 'codeText:function(){throw new Error("codeText");},'
  + 'isGutterCode:function(){throw new Error("isGutterCode");}};';

const EXTRA_BLOCKS = '<div class="CodeMirror"><div class="CodeMirror-code" data-case="cm5">'
  + '<div><pre class="CodeMirror-line" data-case="cm5-line">let r = 1;</pre></div></div></div>'
  + '<pre data-case="blank">   \n  </pre>';

function hintsMode(scriptFile, variant) {
  const script = fs.readFileSync(scriptFile, 'utf8');
  const run = (strip, extra, prep) => {
    const p = page(extra, true);
    if (strip) p.doc.querySelectorAll('pre, .cm-content').forEach(el => el.remove());
    if (prep) prep(p);
    stubRects(p.win);
    const items = JSON.parse(p.win.eval(script));
    const H = p.win.__egfxHints;
    const name = el => el.getAttribute('data-case')
      || (el.hasAttribute('data-gutter') ? 'gutter:' + el.getAttribute('data-gutter') : '')
      || el.tagName.toLowerCase();
    return { p, items, H, badged: items.map(it => name(H.map[it.label].el)) };
  };
  const out = {};
  if (variant === 'follow') {
    const f = run(false);
    return { tags: f.items.map(it => f.H.map[it.label].el.tagName.toLowerCase()) };
  }
  if (variant === 'throwing') {
    const t = run(false, THROWING_ENGINE);
    const hl = t.items[t.badged.indexOf('hljs')];
    return { badged: t.badged, hljs: JSON.parse(t.H.activate(hl.label, 'code')) };
  }
  if (variant === 'skips') {
    const s = run(false, null, q => q.doc.querySelector('article').insertAdjacentHTML('beforeend', EXTRA_BLOCKS));
    return { badged: s.badged };
  }
  if (variant === 'raw') {
    const bare = page(null, true);
    stubRects(bare.win);
    const loaded = page(null, false);
    stubRects(loaded.win);
    const v = loaded.win.eval(script);
    return { bare: bare.win.eval(script), loadedItems: JSON.parse(v).length };
  }
  let r = run(false);
  const act = lb => JSON.parse(r.H.activate(r.items[r.badged.indexOf(lb)].label, 'code'));
  out.engineLoaded = !!r.p.win.__egfxClipEngine;
  out.badged = r.badged;
  out.badges = r.p.doc.querySelectorAll('.__egfx_hint_badge').length;
  out.hljs = act('hljs');
  out.layerGone = !r.p.doc.getElementById('__egfx_hints_layer');
  r = run(false);
  out.rouge = act('rouge');
  r = run(true);
  out.empty = { items: r.items, layer: !!r.p.doc.getElementById('__egfx_hints_layer') };
  return out;
}

function runMode(defuddleFile) {
  const p = page(fs.readFileSync(defuddleFile, 'utf8'));
  const md = JSON.parse(p.E.run({ mode: 'clip-markdown', fullPage: true, doc: p.doc }));
  const org = JSON.parse(p.E.run({ mode: 'clip-org', fullPage: true, doc: p.doc }));
  return { markdown: md.markdown, org: org.org };
}

function main() {
  if (process.argv[4] === 'run') return runMode(process.argv[5]);
  if (process.argv[4] === 'hints') return hintsMode(process.argv[5], process.argv[6]);
  const p = page();
  const out = { version: p.E.version, cases: {}, gutter: {}, errors: {}, cmApi: {} };
  const blocks = Array.from(p.doc.querySelectorAll('[data-case]'));
  const before = p.doc.body.innerHTML;
  const has = typeof p.E.codeText === 'function';
  // Markers are numbered in the order the clip's code-block pass walks
  // the document, which skips gutter pres: the Nth marker is the Nth
  // data-case block.
  const preserved = p.E.prepareWorkDocument(p.doc).preservedCodeMap;
  blocks.forEach((el, i) => {
    const entry = preserved['__EGFX_CODE_BLOCK_' + i + '__'];
    out.cases[el.getAttribute('data-case')] = {
      codeText: has ? p.E.codeText(el) : null,
      preserved: entry ? entry.text : null
    };
  });
  out.preservedCount = Object.keys(preserved).length;
  // The rouge table itself goes to its code pre.
  out.tableCodeText = has ? p.E.codeText(p.doc.querySelector('table.rouge-table')) : null;
  out.unchanged = p.doc.body.innerHTML === before;
  if (typeof p.E.isGutterCode === 'function') {
    out.gutter.rougeGutter = p.E.isGutterCode(p.doc.querySelector('[data-gutter="rouge"]'));
    out.gutter.rougeCode = p.E.isGutterCode(p.doc.querySelector('[data-case="rouge"]'));
    out.gutter.plain = p.E.isGutterCode(p.doc.querySelector('[data-case="plain"]'));
  }
  if (has) {
    const detached = p.doc.createElement('pre');
    detached.textContent = 'not on the page';
    out.errors.nullArg = p.E.codeText(null);
    out.errors.detached = p.E.codeText(detached);
    // Virtualized CodeMirror 5/6 editor APIs return full document.
    const pCm = page();
    const cm5Wrap = pCm.doc.createElement('div');
    cm5Wrap.className = 'CodeMirror';
    cm5Wrap.CodeMirror = { getValue: () => 'full cm5 line 1\nfull cm5 line 2' };
    const cm5Code = pCm.doc.createElement('div');
    cm5Code.className = 'CodeMirror-code';
    cm5Code.textContent = 'only visible line';
    cm5Wrap.appendChild(cm5Code);
    pCm.doc.body.appendChild(cm5Wrap);
    out.cmApi.cm5 = pCm.E.codeText(cm5Code);
    const cm6El = pCm.doc.querySelector('.cm-content');
    cm6El.cmView = { view: { state: { doc: { toString: () => 'full cm6 line 1\nfull cm6 line 2' } } } };
    out.cmApi.cm6 = pCm.E.codeText(cm6El);
  }
  // Loading the engine again keeps the live object.
  const first = p.E;
  p.win.eval(asset);
  out.reloadSame = p.win.__egfxClipEngine === first;
  return out;
}

try {
  process.stdout.write(JSON.stringify(main()));
  process.exit(0);
} catch (e) { process.stderr.write(String(e && e.stack || e)); process.exit(1); }
