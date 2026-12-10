// Runs the Edit with Emacs pick and push scripts against a small fake DOM.
// Plain node, no jsdom: CodeMirror 5 and 6 editors are stubs that record
// the calls the scripts make on them.
//
// Usage: node egfx-browser-edit.js PICK.js PUSH-FOCUS.js PUSH-SYNC.js
// PUSH-FOCUS writes "new text" to target "T" with focus and cleanup;
// PUSH-SYNC writes it without either.  Prints one JSON object keyed by
// case name; exits 1 when a case threw.

'use strict';
const fs = require('fs');
const vm = require('vm');

const [pickSrc, pushFocusSrc, pushSyncSrc] =
  process.argv.slice(2, 5).map((f) => fs.readFileSync(f, 'utf8'));

function lines(n) {
  const out = [];
  for (let i = 1; i <= n; i++) out.push('line ' + i);
  return out.join('\n');
}

// One page per case: a fake DOM plus the log its stubs write to.
function makePage() {
  const log = [];

  class Element {
    constructor(tag, attrs, rect) {
      this.nodeType = 1;
      this.tagName = tag.toUpperCase();
      this.attrs = Object.assign({}, attrs || {});
      this.className = this.attrs.class || '';
      this.rect = rect || { width: 400, height: 200 };
      this.parentNode = null;
      this.children = [];
      this.innerText = '';
      this.name = this.attrs.name || '';
      this.id = this.attrs.id || '';
      this.placeholder = this.attrs.placeholder || '';
      this.type = this.attrs.type || '';
    }
    append(...kids) {
      for (const k of kids) { k.parentNode = this; this.children.push(k); }
      return this;
    }
    get isContentEditable() {
      const v = this.attrs.contenteditable;
      if (v === 'true' || v === '') return true;
      if (v === 'false') return false;
      return !!(this.parentNode && this.parentNode.isContentEditable);
    }
    getAttribute(n) { return n in this.attrs ? this.attrs[n] : null; }
    matches(sel) {
      if (sel[0] === '.') return this.className.split(/\s+/).includes(sel.slice(1));
      let m = /^\[([a-z-]+)="([^"]*)"\]$/.exec(sel);
      if (m) return this.getAttribute(m[1]) === m[2];
      m = /^([a-z]+)(?::not\(\[type="([a-z]+)"\]\))?$/.exec(sel);
      if (m) return this.tagName === m[1].toUpperCase() && (!m[2] || this.type !== m[2]);
      throw new Error('fake DOM: unsupported selector ' + sel);
    }
    closest(sel) {
      for (let n = this; n && n.nodeType === 1; n = n.parentNode) if (n.matches(sel)) return n;
      return null;
    }
    querySelector(sel) {
      for (const k of this.children) {
        if (k.matches(sel)) return k;
        const d = k.querySelector(sel);
        if (d) return d;
      }
      return null;
    }
    // Under a `display:none' ancestor a real element has an empty box.
    getBoundingClientRect() {
      for (let n = this; n && n.nodeType === 1; n = n.parentNode)
        if (n.hidden) return { width: 0, height: 0 };
      return this.rect;
    }
    dispatchEvent(ev) { log.push('event:' + ev.type + ':' + (this.attrs.class || this.tagName)); return true; }
    focus() { document.activeElement = this; log.push('focus:' + (this.attrs.class || this.tagName)); }
    scrollIntoView() {}
    setSelectionRange(a, b) { log.push('select:' + a + ',' + b); }
  }

  // Native value setters, as the push script reaches them through the prototype.
  function valueProto(name) {
    const P = function () {};
    P.prototype = Object.create(Element.prototype);
    Object.defineProperty(P.prototype, 'value', {
      configurable: true,
      get() { return this._value || ''; },
      set(v) { log.push('write:' + v); this._value = v; },
    });
    P.displayName = name;
    return P;
  }
  const HTMLTextAreaElement = valueProto('HTMLTextAreaElement');
  const HTMLInputElement = valueProto('HTMLInputElement');

  function el(tag, attrs, rect) {
    const e = new Element(tag, attrs, rect);
    if (e.tagName === 'TEXTAREA') Object.setPrototypeOf(e, HTMLTextAreaElement.prototype);
    if (e.tagName === 'INPUT') Object.setPrototypeOf(e, HTMLInputElement.prototype);
    return e;
  }

  const body = el('body');
  const document = {
    body,
    activeElement: body,
    contains(n) {
      for (; n; n = n.parentNode) if (n === body) return true;
      return false;
    },
    querySelectorAll(sel) {
      const parts = sel.split(',');
      const out = [];
      (function walk(n) {
        for (const k of n.children) {
          if (parts.some((p) => k.matches(p))) out.push(k);
          walk(k);
        }
      })(body);
      return out;
    },
  };

  // CodeMirror 5: `.CodeMirror` wrapper carrying the instance.  opts:
  // readOnly (the `readOnly' option), codeEditable (keep the code div
  // contenteditable even when read-only), throws (getValue/setValue throw).
  function cm5(text, opts) {
    opts = opts || {};
    let value = text;
    const wrapper = el('div', { class: 'CodeMirror' }, { width: 600, height: 400 });
    wrapper.CodeMirror = {
      getValue() { log.push('getValue'); if (opts.throws) throw new Error('cm5 get'); return value; },
      setValue(v) { log.push('setValue:' + v); if (opts.throws) throw new Error('cm5 set'); value = v; },
      getOption(k) { return k === 'readOnly' ? !!opts.readOnly : undefined; },
      focus() { log.push('cm5.focus'); },
      lineCount() { return value.split('\n').length; },
      setCursor(l, c) { log.push('setCursor:' + l + ',' + c); },
    };
    const input = el('textarea', { class: 'cm5-input' }, { width: 1, height: 1 });
    const code = el('div', { class: 'CodeMirror-code',
                             contenteditable: opts.readOnly && !opts.codeEditable ? 'false' : 'true' },
                    { width: 580, height: 380 });
    code.innerText = text.split('\n').slice(0, 20).join('\n');
    wrapper.append(el('div').append(input), code);
    return { wrapper, input, code };
  }

  // CodeMirror 6: `.cm-editor` > `.cm-scroller` > `.cm-content`, the view on
  // `.cm-content`'s `cmView`.  opts: readOnlyState (`state.readOnly' only,
  // as EditorState.readOnly leaves it), readOnlyAttr (contenteditable false
  // only, as EditorView.editable leaves it), noView, rect.
  function cm6(text, opts) {
    opts = opts || {};
    const r = opts.rect || { width: 700, height: 500 };
    const editor = el('div', { class: 'cm-editor' }, r);
    const content = el('div', { class: 'cm-content',
                                contenteditable: opts.readOnlyAttr ? 'false' : 'true' },
                       { width: r.width - 20, height: r.height - 20 });
    content.innerText = text.split('\n').slice(0, 13).join('\n');
    if (!opts.noView) {
      const view = {
        state: makeState(text, !!opts.readOnlyState),
        dispatch(tr) {
          log.push('dispatch:' + JSON.stringify(tr));
          if (tr.changes) {
            const d = this.state.doc.text;
            this.state = makeState(d.slice(0, tr.changes.from) + tr.changes.insert
                                   + d.slice(tr.changes.to), this.state.readOnly);
          }
        },
        focus() { log.push('cm6.focus'); },
      };
      content.cmView = { view };
    }
    editor.append(el('div', { class: 'cm-scroller' }).append(content));
    return { editor, content };
  }
  function makeState(text, readOnly) {
    return {
      readOnly,
      doc: { text, length: text.length, toString() { log.push('toString'); return text; } },
    };
  }

  const window = {
    document,
    HTMLTextAreaElement,
    HTMLInputElement,
    location: { href: 'https://github.example/gist/' },
    getComputedStyle(e) {
      return e.hidden ? { display: 'none', visibility: 'visible' }
                      : { display: 'block', visibility: 'visible' };
    },
  };
  return { log, el, body, document, window, cm5, cm6 };
}

function run(page, src) {
  const sandbox = page.window;
  sandbox.window = sandbox;
  sandbox.Event = function Event(type) { this.type = type; };
  const raw = vm.runInNewContext(src, sandbox);
  return JSON.parse(raw);
}

// Pick: result, the registered target's class (or tag) and the log.
function pick(setup) {
  const page = makePage();
  setup(page);
  const result = run(page, pickSrc);
  const t = result.found && page.window.__egfxEditTargets[result.editId];
  return { result, target: t ? (t.attrs.class || t.tagName) : null, log: page.log };
}

// Push: register the target as "T", run the script, report result and log.
function push(src, setup) {
  const page = makePage();
  const target = setup(page);
  page.window.__egfxEditTargets = { T: target };
  const result = run(page, src);
  return { result, log: page.log, text: target.innerText,
           left: Object.keys(page.window.__egfxEditTargets) };
}

const cases = {
  // Pick.
  cm5Code: () => pick((p) => {
    const c = p.cm5(lines(300)); p.body.append(c.wrapper); p.document.activeElement = c.code;
  }),
  cm5Input: () => pick((p) => {
    const c = p.cm5(lines(300)); p.body.append(c.wrapper); p.document.activeElement = c.input;
  }),
  cm6Content: () => pick((p) => {
    const c = p.cm6(lines(293)); p.body.append(c.editor); p.document.activeElement = c.content;
  }),
  cm6Scan: () => pick((p) => {
    const c = p.cm6(lines(293));
    p.body.append(p.el('input', { type: 'text', name: 'q' }, { width: 100, height: 20 }), c.editor);
  }),
  cm6LastEditable: () => pick((p) => {
    const c = p.cm6(lines(293)); p.body.append(c.editor); p.window.__egfxLastEditable = c.content;
  }),
  cm6NoView: () => pick((p) => {
    const c = p.cm6(lines(5), { noView: true }); p.body.append(c.editor);
    p.document.activeElement = c.content;
  }),
  cm5ReadOnly: () => pick((p) => { p.body.append(p.cm5(lines(5), { readOnly: true }).wrapper); }),
  cm5ReadOnlyInputFocused: () => pick((p) => {
    const c = p.cm5(lines(5), { readOnly: true }); p.body.append(c.wrapper);
    p.document.activeElement = c.input;
  }),
  cm5ReadOnlyCodeFocused: () => pick((p) => {
    const c = p.cm5(lines(5), { readOnly: true, codeEditable: true }); p.body.append(c.wrapper);
    p.document.activeElement = c.code;
  }),
  cm6ReadOnlyState: () => pick((p) => {
    const c = p.cm6(lines(5), { readOnlyState: true }); p.body.append(c.editor);
    p.document.activeElement = c.content;
  }),
  cm6ReadOnlyAttr: () => pick((p) => { p.body.append(p.cm6(lines(5), { readOnlyAttr: true }).editor); }),
  cm6NoViewScan: () => pick((p) => {
    const t = p.el('textarea', { name: 'comment' }, { width: 300, height: 100 }); t._value = 'beside';
    p.body.append(p.cm6(lines(5), { noView: true }).editor, t);
  }),
  hiddenEditorScan: () => pick((p) => {
    const h = p.cm6(lines(5), { rect: { width: 900, height: 700 } }); h.editor.hidden = true;
    p.body.append(h.editor, p.cm5(lines(300)).wrapper);
  }),
  textareaBeatsSmallEditor: () => pick((p) => {
    const t = p.el('textarea', { name: 'body' }, { width: 800, height: 600 }); t._value = 'big';
    p.body.append(p.cm6(lines(5), { rect: { width: 300, height: 200 } }).editor, t);
  }),
  editorThrows: () => pick((p) => {
    const c = p.cm5(lines(5), { throws: true }); p.body.append(c.wrapper); p.document.activeElement = c.code;
  }),
  textarea: () => pick((p) => {
    const t = p.el('textarea', { name: 'body' }); t._value = 'hello'; p.body.append(t);
    p.document.activeElement = t;
  }),
  input: () => pick((p) => {
    const t = p.el('input', { type: 'text', name: 'title' }); t._value = 'title'; p.body.append(t);
    p.document.activeElement = t;
  }),
  contenteditable: () => pick((p) => {
    const d = p.el('div', { contenteditable: 'true', 'aria-label': 'Note' }); d.innerText = 'note';
    p.body.append(d); p.document.activeElement = d;
  }),

  // Push.
  cm5Commit: () => push(pushFocusSrc, (p) => { const c = p.cm5('old'); p.body.append(c.wrapper); return c.wrapper; }),
  cm5Sync: () => push(pushSyncSrc, (p) => { const c = p.cm5('old'); p.body.append(c.wrapper); return c.wrapper; }),
  cm6Commit: () => push(pushFocusSrc, (p) => { const c = p.cm6('old text'); p.body.append(c.editor); return c.content; }),
  cm6Sync: () => push(pushSyncSrc, (p) => { const c = p.cm6('old text'); p.body.append(c.editor); return c.content; }),
  cm6NoViewPush: () => push(pushSyncSrc, (p) => {
    const c = p.cm6('old text'); p.body.append(c.editor); delete c.content.cmView; return c.content;
  }),
  cm6ReadOnlyAtPush: () => push(pushSyncSrc, (p) => {
    const c = p.cm6('old text'); p.body.append(c.editor);
    c.content.cmView.view.state.readOnly = true; return c.content;
  }),
  cm5ReadOnlyAtPush: () => push(pushFocusSrc, (p) => {
    const c = p.cm5('old', { readOnly: true }); p.body.append(c.wrapper); return c.wrapper;
  }),
  cm5SetThrows: () => push(pushFocusSrc, (p) => {
    const c = p.cm5('old', { throws: true }); p.body.append(c.wrapper); return c.wrapper;
  }),
  missing: () => push(pushFocusSrc, (p) => p.el('textarea')),
  textareaCommit: () => push(pushFocusSrc, (p) => { const t = p.el('textarea', { class: 'ta' }); p.body.append(t); return t; }),
  contenteditableCommit: () => push(pushFocusSrc, (p) => {
    const d = p.el('div', { class: 'ce', contenteditable: 'true' }); p.body.append(d); return d;
  }),
};

const out = {};
let failed = false;
for (const [name, fn] of Object.entries(cases)) {
  try {
    out[name] = fn();
  } catch (e) {
    failed = true;
    out[name] = { error: String(e && e.stack || e) };
  }
}
process.stdout.write(JSON.stringify(out));
process.exit(failed ? 1 : 0);
