/* egfx-io-bus.js --- L2 Web Structured I/O Bus (doc_out, net_trace, act_in, gate_probe)
 *
 * Shared zero-idle-overhead in-page runtime injected on demand into both
 * local GUI WebViews and headless `egfx-browser-host` instances.
 *
 * Copyright (C) 2026 Emacs GFX contributors
 * SPDX-License-Identifier: GPL-3.0-or-later
 */
(function () {
  "use strict";

  if (window.__egfxIoBus && window.__egfxIoBus.version === 2) {
    return;
  }

  var STATIC_NOISE_RE = /\.(?:png|jpe?g|gif|webp|avif|svg|ico|woff2?|ttf|otf|eot|css|mp4|webm|mp3|wav|map)(?:[?#]|$)/i;
  var TELEMETRY_HOST_RE = /(?:google-analytics\.com|googletagmanager\.com|doubleclick\.net|sentry\.io|hm\.baidu\.com|clarity\.ms|hotjar\.com|mixpanel\.com|segment\.io|datadoghq\.com)/i;
  var HASH_CLASS_RE = /^(?:css|sc|jsx|svelte|tw|_[a-z0-9])[-_][a-z0-9_-]{4,}$/i;

  function isVisible(el) {
    if (!el || el.nodeType !== 1) return false;
    if (el.hidden || el.getAttribute("aria-hidden") === "true") return false;
    var tag = el.tagName;
    if (tag === "SCRIPT" || tag === "STYLE" || tag === "NOSCRIPT" || tag === "TEMPLATE") {
      return false;
    }
    var st = window.getComputedStyle(el);
    if (!st || st.display === "none" || st.visibility === "hidden" || st.opacity === "0") {
      return false;
    }
    return true;
  }

  function cleanText(s) {
    return String(s || "").replace(/\s+/g, " ").trim();
  }

  function stableClasses(el) {
    if (!el || !el.classList) return [];
    var out = [];
    for (var i = 0; i < el.classList.length && out.length < 3; i++) {
      var c = el.classList[i];
      if (!c || c.length > 36 || HASH_CLASS_RE.test(c) || /\d{4,}/.test(c)) continue;
      out.push(c);
    }
    return out;
  }

  function buildCssHint(el) {
    if (!el || el.nodeType !== 1) return "";
    var id = el.getAttribute("id");
    if (id && !/\d{5,}/.test(id)) {
      return "#" + CSS.escape(id);
    }
    var tid = el.getAttribute("data-testid") || el.getAttribute("data-test") || el.getAttribute("data-qa");
    if (tid) {
      return "[data-testid=\"" + tid.replace(/"/g, "\\\"") + "\"]";
    }
    var name = el.getAttribute("name");
    if (name) {
      return el.tagName.toLowerCase() + "[name=\"" + name.replace(/"/g, "\\\"") + "\"]";
    }
    var aria = el.getAttribute("aria-label");
    if (aria && aria.length <= 48) {
      return el.tagName.toLowerCase() + "[aria-label=\"" + aria.replace(/"/g, "\\\"") + "\"]";
    }
    var cls = stableClasses(el);
    if (cls.length > 0) {
      return el.tagName.toLowerCase() + "." + cls.map(function (c) { return CSS.escape(c); }).join(".");
    }
    return el.tagName.toLowerCase();
  }

  function buildSkeletonSig(el) {
    if (!el || el.nodeType !== 1) return "";
    var tag = el.tagName.toLowerCase();
    var kids = [];
    for (var i = 0; i < el.children.length && kids.length < 6; i++) {
      var ch = el.children[i];
      if (!isVisible(ch)) continue;
      kids.push(ch.tagName.toLowerCase());
    }
    return kids.length ? (tag + ">" + kids.join("+")) : tag;
  }

  function nearestHeadingPath(el) {
    var path = [];
    var cur = el;
    while (cur && cur !== document.body && path.length < 3) {
      if (/^H[1-6]$/.test(cur.tagName)) {
        var ht = cleanText(cur.textContent);
        if (ht && path.indexOf(ht) === -1) path.unshift(ht.slice(0, 64));
      } else {
        var prev = cur.previousElementSibling;
        var steps = 0;
        while (prev && steps < 5) {
          if (/^H[1-6]$/.test(prev.tagName)) {
            var pt = cleanText(prev.textContent);
            if (pt && path.indexOf(pt) === -1) path.unshift(pt.slice(0, 64));
            break;
          }
          prev = prev.previousElementSibling;
          steps++;
        }
      }
      cur = cur.parentElement;
    }
    return path;
  }

  function extractKeyLabel(el, text) {
    var aria = el.getAttribute("aria-label") || el.getAttribute("title") || "";
    if (aria && aria.length <= 48) return cleanText(aria);
    var m = text.match(/^([^:：\n]{1,32})[:：]\s*/);
    if (m) return cleanText(m[1]);
    if (el.tagName === "TR" && el.cells && el.cells.length >= 2) {
      var c0 = cleanText(el.cells[0].textContent);
      if (c0 && c0.length <= 40) return c0;
    }
    return "";
  }

  function computeQuadrant(el) {
    try {
      var r = el.getBoundingClientRect();
      var vw = Math.max(window.innerWidth || 1280, 1);
      var vh = Math.max(window.innerHeight || 800, 1);
      var cx = (r.left + r.width * 0.5) / vw;
      var cy = (r.top + window.scrollY) / Math.max(document.documentElement.scrollHeight || vh, 1);
      return (cy >= 0.5 ? 2 : 0) + (cx >= 0.5 ? 1 : 0);
    } catch (_e) {
      return 0;
    }
  }

  function extractSemanticBlocks(maxBlocks) {
    var limit = maxBlocks || 160;
    var root = document.querySelector("main, article, [role='main']") || document.body;
    if (!root) return [];

    var selectors = "h1, h2, h3, h4, p, li, tr, pre, blockquote, section, article, [role='status'], [role='alert'], [role='region'], [data-testid]";
    var nodes = root.querySelectorAll(selectors);
    var blocks = [];
    var seenTexts = Object.create(null);

    for (var i = 0; i < nodes.length && blocks.length < limit; i++) {
      var el = nodes[i];
      if (!isVisible(el)) continue;
      var tag = el.tagName.toLowerCase();
      // Skip large wrapper sections if they contain many block children; keep leaf-ish semantic cards.
      if ((tag === "section" || tag === "article" || tag === "div") && el.querySelectorAll("p, tr, li, h2, h3").length > 6) {
        continue;
      }
      var txt = cleanText(el.textContent);
      if (!txt || txt.length < 2) continue;
      if (txt.length > 2400) txt = txt.slice(0, 2400);
      var dedupKey = tag + "|" + txt.slice(0, 160);
      if (seenTexts[dedupKey]) continue;
      seenTexts[dedupKey] = true;

      var role = el.getAttribute("role") || (
        /^h[1-6]$/.test(tag) ? "heading" :
        tag === "tr" ? "row" :
        tag === "pre" ? "code" :
        tag === "li" ? "listitem" : "block"
      );
      blocks.push({
        index: blocks.length,
        anchor: {
          heading_path: nearestHeadingPath(el),
          aria_role: role,
          skeleton_sig: buildSkeletonSig(el),
          key_label: extractKeyLabel(el, txt),
          quadrant: computeQuadrant(el),
          css_hint: buildCssHint(el)
        },
        text: txt
      });
    }

    // Fallback for sparse SPAs with only generic `<div>`/`<span>` metrics
    if (blocks.length === 0 && document.body && isVisible(document.body)) {
      var bodyTxt = cleanText(document.body.innerText || document.body.textContent);
      if (bodyTxt) {
        blocks.push({
          index: 0,
          anchor: {
            heading_path: [cleanText(document.title).slice(0, 64)].filter(Boolean),
            aria_role: "document",
            skeleton_sig: buildSkeletonSig(document.body),
            key_label: "",
            quadrant: 0,
            css_hint: "body"
          },
          text: bodyTxt.slice(0, 4000)
        });
      }
    }
    return blocks;
  }

  function docOut(opts) {
    opts = opts || {};
    var md = "";
    if (window.__egfxClipEngine && typeof window.__egfxClipEngine.run === "function") {
      try {
        var raw = window.__egfxClipEngine.run({ mode: "clip-md", fullPage: true });
        var parsed = typeof raw === "string" ? JSON.parse(raw) : raw;
        if (parsed && parsed.markdown) md = parsed.markdown;
      } catch (_e) {}
    }
    var blocks = extractSemanticBlocks(opts.maxBlocks || 160);
    if (!md) {
      md = blocks.map(function (b) { return b.text; }).join("\n\n");
    }
    return JSON.stringify({
      ok: true,
      url: String(location.href || ""),
      origin: String(location.origin || ""),
      title: cleanText(document.title),
      markdown: md,
      blocks: blocks,
      gate: probeGateObj()
    });
  }

  // -------------------------------------------------------------------------
  // Passive Human-Gate Probe (strictly detection-only, never bypasses!)
  // -------------------------------------------------------------------------

  function probeGateObj() {
    var url = String(location.href || "").toLowerCase();
    var title = cleanText(document.title);
    var bodySample = "";
    try {
      bodySample = cleanText((document.body && document.body.innerText) || "").slice(0, 1600);
    } catch (_e) {}

    // 1. Bot / Human verification challenge gates
    if (
      document.querySelector("iframe[src*='turnstile'], iframe[src*='recaptcha'], iframe[src*='hcaptcha'], #challenge-running, #cf-challenge-running") ||
      /verify you are human|完成安全验证|请完成验证|人机验证|security check/i.test(title + " " + bodySample)
    ) {
      return { blocked: true, kind: "human_challenge", message: "Page requires human verification" };
    }

    // 2. Two-Factor / SMS / OTP prompt
    if (
      document.querySelector("input[autocomplete='one-time-code'], input[name*='otp' i], input[name*='totp' i]") ||
      /two-factor|2fa|verification code|动态口令|短信验证码|二次验证/i.test(title + " " + bodySample.slice(0, 600))
    ) {
      return { blocked: true, kind: "two_factor", message: "Two-factor verification code required" };
    }

    // 3. QR-code scan login gate
    if (
      (/login|signin|passport|auth|sso/i.test(url) || /扫码登录|二维码登录|scan qr/i.test(bodySample.slice(0, 600))) &&
      /扫码|二维码|qr\s*code/i.test(bodySample.slice(0, 800)) &&
      document.querySelector("canvas, img[src*='qr' i], [class*='qrcode' i]")
    ) {
      return { blocked: true, kind: "qr_login", message: "QR code scan required" };
    }

    // 4. Password login wall (distinguish real sign-in gates from public
    // content pages that embed a small header/sidebar/comment login form)
    var pws = document.querySelectorAll("input[type='password']");
    var anyVisPw = false;
    var mainPw = false;
    for (var pi = 0; pi < pws.length; pi++) {
      if (!isVisible(pws[pi])) continue;
      anyVisPw = true;
      if (
        !pws[pi].closest ||
        !pws[pi].closest(
          "nav, header, footer, aside, [role='navigation'], [role='banner'], [role='complementary'], [role='contentinfo']"
        )
      ) {
        mainPw = true;
      }
    }
    if (anyVisPw) {
      var authUrlOrTitle =
        /(?:^|[/?&=#_-])(login|signin|sign-in|log-in|auth|sso|passport)(?:$|[/?&=#_-])/i.test(url) ||
        /^(?:log\s*in|sign\s*in|登录|账号登录|用户登录)\b/i.test(title);
      if (authUrlOrTitle) {
        return { blocked: true, kind: "login_wall", message: "Password sign-in required" };
      }
      if (mainPw) {
        var proseLen = 0;
        try {
          var contentRoot =
            document.querySelector("main, article, [role='main']") || document.body;
          if (contentRoot) {
            var proseNodes = contentRoot.querySelectorAll("p, pre, blockquote, li, td");
            for (var bi = 0; bi < proseNodes.length && proseLen < 500; bi++) {
              var bel = proseNodes[bi];
              if (
                bel.closest &&
                bel.closest(
                  "form, nav, header, footer, aside, [role='navigation'], [role='dialog']"
                )
              ) {
                continue;
              }
              if (!isVisible(bel)) continue;
              proseLen += cleanText(bel.textContent).length;
            }
          }
        } catch (_e2) {}
        if (proseLen < 420) {
          return { blocked: true, kind: "login_wall", message: "Password sign-in required" };
        }
      }
    }

    return { blocked: false, kind: "none", message: "" };
  }

  // -------------------------------------------------------------------------
  // On-Demand Causal Network Trace (`net_trace` — 0 overhead when stopped!)
  // -------------------------------------------------------------------------

  var traceState = null;

  function shouldSkipTraceUrl(u) {
    if (!u || u.indexOf("data:") === 0 || u.indexOf("blob:") === 0) return true;
    if (STATIC_NOISE_RE.test(u)) return true;
    try {
      var parsed = new URL(u, location.href);
      if (TELEMETRY_HOST_RE.test(parsed.hostname)) return true;
    } catch (_e) {}
    return false;
  }

  function recordInputSnapshot(el) {
    if (!traceState || !el || !el.tagName) return;
    if (el.type === "password" || el.type === "hidden" || el.type === "file") return;
    var val = typeof el.value === "string" ? el.value.trim() : "";
    if (!val || val.length > 512) return;
    var key = el.getAttribute("name") || el.getAttribute("id") || el.getAttribute("placeholder") || el.getAttribute("aria-label") || "input";
    traceState.inputs.push({
      epoch: traceState.epoch,
      key: cleanText(key).slice(0, 48),
      value: val,
      ts: Date.now() / 1000
    });
    if (traceState.inputs.length > 48) traceState.inputs.shift();
  }

  function startTrace() {
    if (traceState && traceState.active) {
      return JSON.stringify({ ok: true, status: "already_active", epoch: traceState.epoch });
    }
    var origFetch = window.fetch;
    var origOpen = XMLHttpRequest.prototype.open;
    var origSend = XMLHttpRequest.prototype.send;
    var origSetHdr = XMLHttpRequest.prototype.setRequestHeader;

    var st = {
      active: true,
      started_at: Date.now() / 1000,
      page_url: String(location.href || ""),
      page_title: cleanText(document.title),
      origin: String(location.origin || ""),
      epoch: 1,
      last_gesture: "init",
      inputs: [],
      entries: [],
      seq: 0,
      origFetch: origFetch,
      origOpen: origOpen,
      origSend: origSend,
      origSetHdr: origSetHdr,
      onInput: null,
      onClick: null,
      onSubmit: null
    };

    st.onInput = function (ev) {
      recordInputSnapshot(ev.target);
    };
    st.onClick = function (ev) {
      st.epoch += 1;
      var t = ev.target;
      var lbl = cleanText((t && (t.innerText || t.value || t.getAttribute("aria-label"))) || "").slice(0, 32);
      st.last_gesture = "click:" + (lbl || buildCssHint(t));
      var activeEl = document.activeElement;
      if (activeEl) recordInputSnapshot(activeEl);
    };
    st.onSubmit = function (ev) {
      st.epoch += 1;
      st.last_gesture = "submit:" + buildCssHint(ev.target);
      if (ev.target && ev.target.elements) {
        for (var i = 0; i < ev.target.elements.length; i++) {
          recordInputSnapshot(ev.target.elements[i]);
        }
      }
    };

    document.addEventListener("change", st.onInput, true);
    document.addEventListener("input", st.onInput, true);
    document.addEventListener("click", st.onClick, true);
    document.addEventListener("submit", st.onSubmit, true);

    if (typeof origFetch === "function") {
      window.fetch = function (input, init) {
        var rawUrl = (typeof input === "string") ? input : ((input && input.url) || String(input));
        var absUrl = rawUrl;
        try { absUrl = new URL(rawUrl, location.href).href; } catch (_e) {}
        if (!st.active || shouldSkipTraceUrl(absUrl)) {
          return origFetch.apply(this, arguments);
        }
        var method = ((init && init.method) || (input && input.method) || "GET").toUpperCase();
        var hdrs = {};
        try {
          var hsrc = (init && init.headers) || (input && input.headers);
          if (hsrc) {
            if (typeof hsrc.forEach === "function") {
              hsrc.forEach(function (v, k) { hdrs[String(k)] = String(v); });
            } else if (Array.isArray(hsrc)) {
              hsrc.forEach(function (p) { if (p && p.length >= 2) hdrs[String(p[0])] = String(p[1]); });
            } else if (typeof hsrc === "object") {
              Object.keys(hsrc).forEach(function (k) { hdrs[k] = String(hsrc[k]); });
            }
          }
        } catch (_e) {}
        var reqBody = "";
        if (init && typeof init.body === "string") {
          reqBody = init.body.slice(0, 65536);
        } else if (init && init.body && typeof URLSearchParams !== "undefined" && init.body instanceof URLSearchParams) {
          reqBody = init.body.toString().slice(0, 65536);
        }
        var curEpoch = st.epoch;
        var curGesture = st.last_gesture;
        st.seq += 1;
        var mySeq = st.seq;
        var t0 = Date.now() / 1000;

        return origFetch.apply(this, arguments).then(function (resp) {
          try {
            var ctype = String((resp.headers && resp.headers.get("content-type")) || "");
            var clone = resp.clone();
            clone.text().then(function (txt) {
              if (st.entries.length < 120) {
                st.entries.push({
                  seq: mySeq,
                  gesture_epoch: curEpoch,
                  trigger_gesture: curGesture,
                  method: method,
                  url: absUrl,
                  req_headers: hdrs,
                  req_body: reqBody,
                  status: resp.status,
                  resp_content_type: ctype,
                  resp_body: String(txt || "").slice(0, 196608),
                  ts: t0
                });
              }
            }).catch(function () {});
          } catch (_e) {}
          return resp;
        });
      };
    }

    XMLHttpRequest.prototype.open = function (method, url) {
      this.__egfxTrace = {
        method: String(method || "GET").toUpperCase(),
        url: String(url || ""),
        headers: {}
      };
      return origOpen.apply(this, arguments);
    };
    XMLHttpRequest.prototype.setRequestHeader = function (k, v) {
      if (this.__egfxTrace && k) {
        this.__egfxTrace.headers[String(k)] = String(v || "");
      }
      return origSetHdr.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function (body) {
      var meta = this.__egfxTrace;
      if (st.active && meta) {
        var absUrl = meta.url;
        try { absUrl = new URL(meta.url, location.href).href; } catch (_e) {}
        if (!shouldSkipTraceUrl(absUrl)) {
          var curEpoch = st.epoch;
          var curGesture = st.last_gesture;
          st.seq += 1;
          var mySeq = st.seq;
          var reqBody = typeof body === "string" ? body.slice(0, 65536) : "";
          var t0 = Date.now() / 1000;
          var xhr = this;
          xhr.addEventListener("loadend", function () {
            try {
              if (st.entries.length < 120) {
                var ctype = String(xhr.getResponseHeader("content-type") || "");
                var rtxt = (xhr.responseType === "" || xhr.responseType === "text")
                  ? String(xhr.responseText || "")
                  : (xhr.responseType === "json" ? JSON.stringify(xhr.response) : "");
                st.entries.push({
                  seq: mySeq,
                  gesture_epoch: curEpoch,
                  trigger_gesture: curGesture,
                  method: meta.method,
                  url: absUrl,
                  req_headers: meta.headers,
                  req_body: reqBody,
                  status: xhr.status || 0,
                  resp_content_type: ctype,
                  resp_body: rtxt.slice(0, 196608),
                  ts: t0
                });
              }
            } catch (_e) {}
          });
        }
      }
      return origSend.apply(this, arguments);
    };

    traceState = st;
    return JSON.stringify({ ok: true, status: "recording", page_url: st.page_url });
  }

  function stopTrace() {
    if (!traceState) {
      return JSON.stringify({ ok: true, status: "idle", inputs: [], entries: [] });
    }
    var st = traceState;
    st.active = false;
    traceState = null;

    if (st.origFetch) window.fetch = st.origFetch;
    if (st.origOpen) XMLHttpRequest.prototype.open = st.origOpen;
    if (st.origSend) XMLHttpRequest.prototype.send = st.origSend;
    if (st.origSetHdr) XMLHttpRequest.prototype.setRequestHeader = st.origSetHdr;
    document.removeEventListener("change", st.onInput, true);
    document.removeEventListener("input", st.onInput, true);
    document.removeEventListener("click", st.onClick, true);
    document.removeEventListener("submit", st.onSubmit, true);

    st.entries.sort(function (a, b) { return a.seq - b.seq; });
    return JSON.stringify({
      ok: true,
      status: "stopped",
      started_at: st.started_at,
      page_url: String(location.href || st.page_url),
      page_title: cleanText(document.title) || st.page_title,
      origin: String(location.origin || st.origin),
      inputs: st.inputs,
      entries: st.entries
    });
  }

  // -------------------------------------------------------------------------
  // Semantic Target Locator & Framework-Safe Actuator (`act_in`)
  // -------------------------------------------------------------------------

  function scoreElementAgainstAnchor(el, anchor) {
    if (!el || !isVisible(el)) return -1;
    var score = 0;
    if (anchor.css_hint) {
      try {
        if (el.matches(anchor.css_hint)) score += 45;
      } catch (_e) {}
    }
    var txt = cleanText(el.textContent);
    if (anchor.key_label) {
      var kl = extractKeyLabel(el, txt);
      if (kl && kl === anchor.key_label) score += 40;
      else if (txt.indexOf(anchor.key_label) !== -1) score += 22;
    }
    if (anchor.skeleton_sig && buildSkeletonSig(el) === anchor.skeleton_sig) {
      score += 18;
    }
    if (anchor.aria_role) {
      var r = el.getAttribute("role") || "";
      if (r === anchor.aria_role) score += 12;
    }
    if (Array.isArray(anchor.heading_path) && anchor.heading_path.length > 0) {
      var hp = nearestHeadingPath(el);
      var lastH = anchor.heading_path[anchor.heading_path.length - 1];
      if (hp.indexOf(lastH) !== -1) score += 25;
    }
    if (typeof anchor.quadrant === "number" && computeQuadrant(el) === anchor.quadrant) {
      score += 6;
    }
    return score;
  }

  function resolveTarget(target) {
    if (!target) return null;
    if (typeof target === "string") {
      try { return document.querySelector(target); } catch (_e) { return null; }
    }
    if (target.selector) {
      try {
        var direct = document.querySelector(target.selector);
        if (direct && isVisible(direct)) return direct;
      } catch (_e) {}
    }
    var anchor = target.anchor || target;
    if (anchor.css_hint) {
      try {
        var matches = document.querySelectorAll(anchor.css_hint);
        if (matches.length === 1 && isVisible(matches[0])) return matches[0];
      } catch (_e) {}
    }
    var all = document.querySelectorAll("h1,h2,h3,h4,p,li,tr,pre,section,article,div,span,button,a,input,textarea,select,[role]");
    var best = null;
    var bestScore = 15; // minimum confidence threshold
    for (var i = 0; i < all.length && i < 2500; i++) {
      var sc = scoreElementAgainstAnchor(all[i], anchor);
      if (sc > bestScore) {
        bestScore = sc;
        best = all[i];
      }
    }
    return best;
  }

  function setControlledValue(el, val) {
    var proto = el.tagName === "TEXTAREA"
      ? window.HTMLTextAreaElement && window.HTMLTextAreaElement.prototype
      : window.HTMLInputElement && window.HTMLInputElement.prototype;
    var desc = proto && Object.getOwnPropertyDescriptor(proto, "value");
    if (desc && typeof desc.set === "function") {
      desc.set.call(el, val);
    } else {
      el.value = val;
    }
    el.dispatchEvent(new Event("input", { bubbles: true }));
    el.dispatchEvent(new Event("change", { bubbles: true }));
  }

  function actIn(cmd) {
    cmd = cmd || {};
    var kind = cmd.kind || "extract_region";
    var el = resolveTarget(cmd.target);
    if (!el) {
      return JSON.stringify({ ok: false, error: "target_not_found" });
    }
    if (kind === "click") {
      recordInputSnapshot(document.activeElement);
      el.click();
      return JSON.stringify({ ok: true, kind: "click", tag: el.tagName.toLowerCase() });
    }
    if (kind === "fill") {
      var val = String(cmd.value == null ? "" : cmd.value);
      setControlledValue(el, val);
      recordInputSnapshot(el);
      return JSON.stringify({ ok: true, kind: "fill", tag: el.tagName.toLowerCase() });
    }
    // `extract_region`: extract current text & updated SemanticAnchor for L3 `SemanticDiff`!
    var txt = cleanText(el.textContent).slice(0, 4000);
    return JSON.stringify({
      ok: true,
      kind: "extract_region",
      text: txt,
      anchor: {
        heading_path: nearestHeadingPath(el),
        aria_role: el.getAttribute("role") || el.tagName.toLowerCase(),
        skeleton_sig: buildSkeletonSig(el),
        key_label: extractKeyLabel(el, txt),
        quadrant: computeQuadrant(el),
        css_hint: buildCssHint(el)
      }
    });
  }

  window.__egfxIoBus = {
    version: 2,
    docOut: docOut,
    probeGate: function () { return JSON.stringify(probeGateObj()); },
    startTrace: startTrace,
    stopTrace: stopTrace,
    traceStatus: function () {
      return JSON.stringify({
        ok: true,
        active: !!(traceState && traceState.active),
        entries: traceState ? traceState.entries.length : 0,
        inputs: traceState ? traceState.inputs.length : 0
      });
    },
    actIn: actIn
  };
})();
