// Run the login fill script against small jsdom pages.
// Usage: node egfx-browser-login-fill.js SCRIPT-FILE
// SCRIPT-FILE holds the script built for user "alice", password "s3cret",
// protocol "https:" and host "example.com".  Prints one JSON object with a
// result per case; exits 3 when jsdom can't be loaded.
'use strict';
const fs = require('fs');
let JSDOM;
try { ({ JSDOM } = require('jsdom')); } catch (e) { process.exit(3); }
const script = fs.readFileSync(process.argv[2], 'utf8');

// jsdom has no layout: make visibility follow `display:none' only.
function stubLayout(win) {
  Object.defineProperty(win.HTMLElement.prototype, 'offsetParent',
                        { configurable: true, get() { return null; } });
  win.HTMLElement.prototype.getClientRects = function () {
    return this.style.display === 'none' ? [] : [{}];
  };
}

function run(url, html, setup) {
  const dom = new JSDOM(html, { url, runScripts: 'outside-only' });
  const win = dom.window;
  stubLayout(win);
  const events = [];
  win.document.addEventListener('input', e => events.push('input:' + e.target.id), true);
  win.document.addEventListener('change', e => events.push('change:' + e.target.id), true);
  win.document.addEventListener('submit', () => events.push('submit'), true);
  if (setup) setup(win);
  const result = win.eval(script);
  const value = id => {
    const doc = win.document.getElementById(id) ? win.document
      : win.document.querySelector('iframe').contentDocument;
    const el = doc.getElementById(id);
    return el ? Object.getOwnPropertyDescriptor(
      el.ownerDocument.defaultView.HTMLInputElement.prototype, 'value').get.call(el) : null;
  };
  const active = win.document.activeElement && win.document.activeElement.id;
  return { result, value, events, active };
}

const out = {};
const form = '<form><input id="u" type="text"><input id="p" type="password">'
      + '<button type="submit">Go</button></form>';

let r = run('https://example.com/login', form);
out.both = { result: r.result, user: r.value('u'), pass: r.value('p'),
             events: r.events, active: r.active };

r = run('https://example.com/password', '<input id="p" type="password">');
out.passOnly = { result: r.result, pass: r.value('p') };

r = run('https://example.com/start',
        '<input id="u" type="email" autocomplete="username"><input id="q" type="search">');
out.userOnly = { result: r.result, user: r.value('u'), other: r.value('q') };

r = run('https://example.com/login',
        '<input id="decoy" type="password" style="display:none">'
        + '<input id="u" type="text"><input id="p" type="password">');
out.hiddenDecoy = { result: r.result, decoy: r.value('decoy'), pass: r.value('p') };

r = run('https://example.com/frame', '<iframe></iframe>', win => {
  const f = win.document.querySelector('iframe');
  stubLayout(f.contentWindow);
  f.contentDocument.body.innerHTML = '<input id="fu" type="text"><input id="fp" type="password">';
});
out.sameOriginFrame = { result: r.result, user: r.value('fu'), pass: r.value('fp') };

r = run('https://other.example/login', form);
out.moved = { result: r.result, user: r.value('u'), pass: r.value('p'), events: r.events };

r = run('http://example.com/login', form);
out.downgraded = { result: r.result, pass: r.value('p') };

// A framework-style instance setter that swallows `el.value = x'.
r = run('https://example.com/login', form, win => {
  const p = win.document.getElementById('p');
  Object.defineProperty(p, 'value', { configurable: true, set() {}, get() { return ''; } });
});
out.shadowedSetter = { result: r.result, pass: r.value('p') };

process.stdout.write(JSON.stringify(out));
