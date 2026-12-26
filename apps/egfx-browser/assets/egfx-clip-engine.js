/* egfx-clip-engine.js --- Live-DOM pre-pass, Defuddle integration, Markdown/Org/Reader serializers.
 * SPDX-License-Identifier: GPL-3.0-or-later
 */
(function (root) {
  'use strict';

  if (root.__egfxClipEngine && root.__egfxClipEngine.version === 4) {
    return;
  }

  var BLOCK_TAGS = {
    DIV: 1, P: 1, PRE: 1, BLOCKQUOTE: 1, LI: 1, TR: 1,
    H1: 1, H2: 1, H3: 1, H4: 1, H5: 1, H6: 1,
    SECTION: 1, ARTICLE: 1, MAIN: 1, ASIDE: 1, NAV: 1,
    HEADER: 1, FOOTER: 1, ADDRESS: 1, HGROUP: 1, SEARCH: 1,
    FIELDSET: 1, DIALOG: 1, FORM: 1,
    FIGURE: 1, FIGCAPTION: 1, DT: 1, DD: 1, HR: 1,
    TABLE: 1, UL: 1, OL: 1, DL: 1, DETAILS: 1, SUMMARY: 1
  };

  var BLOCK_DESCENDANT_SEL = 'h1,h2,h3,h4,h5,h6,p,pre,table,ul,ol,dl,blockquote,hr,figure,details,div,section,article,main,aside';

  function isBlockOrContainsBlock(el) {
    if (!el || el.nodeType !== 1) return false;
    if (BLOCK_TAGS[el.tagName]) return true;
    var tag = el.tagName.toLowerCase();
    if (tag === 'a' || tag === 'math' || tag === 'svg' || tag === 'code') return false;
    return !!(el.querySelector && el.querySelector(BLOCK_DESCENDANT_SEL));
  }

  var LANG_SKIP = {
    none: 1, nohighlight: 1, 'no-highlight': 1, 'default': 1, undefined: 1,
    'null': 1, notranslate: 1, code: 1, pre: 1, wrap: 1, block: 1,
    line: 1, lines: 1, source: 1, highlight: 1, frame: 1, terminal: 1,
    plaintext: 1, text: 1, plain: 1
  };

  var CODE_LANG_WORDS = {
    bash: 1, c: 1, clojure: 1, cmake: 1, cpp: 1, 'c++': 1, csharp: 1, css: 1,
    dart: 1, diff: 1, dockerfile: 1, elisp: 1, elixir: 1, elm: 1, erlang: 1,
    go: 1, golang: 1, graphql: 1, groovy: 1, haskell: 1, html: 1, ini: 1,
    java: 1, javascript: 1, js: 1, json: 1, jsx: 1, julia: 1, kotlin: 1,
    latex: 1, lean: 1, lisp: 1, lua: 1, makefile: 1, markdown: 1, md: 1,
    nix: 1, objc: 1, ocaml: 1, perl: 1, php: 1, powershell: 1, python: 1,
    py: 1, r: 1, ruby: 1, rb: 1, rust: 1, rs: 1, scala: 1, scheme: 1,
    scss: 1, sh: 1, shell: 1, sql: 1, swift: 1, tex: 1, toml: 1, ts: 1,
    tsx: 1, typescript: 1, vim: 1, wasm: 1, xml: 1, yaml: 1, yml: 1, zig: 1
  };

  var WIDTH_DESC_RE = /^(\d+)w,?$/;
  var DENSITY_DESC_RE = /^\d+(?:\.\d+)?x,?$/;

  function isDangerousUrl(url) {
    if (!url) return true;
    var s = String(url).replace(/[\u0000-\u0020]+/g, '').toLowerCase();
    return s.indexOf('javascript:') === 0 ||
      s.indexOf('vbscript:') === 0 ||
      s.indexOf('data:text/html') === 0;
  }

  function resolveUrl(raw, baseUrl) {
    if (!raw) return '';
    var s = String(raw).trim();
    if (!s || isDangerousUrl(s)) return '';
    if (/^(?:https?:|mailto:|ftp:)/i.test(s)) return s;
    if (s.charAt(0) === '#') return s;
    if (!baseUrl) return s;
    try {
      var u = new URL(s, baseUrl).href;
      return isDangerousUrl(u) ? '' : u;
    } catch (_e) {
      return s;
    }
  }

  function getBestImageSrc(img, baseUrl) {
    if (!img || !img.getAttribute) return '';
    var srcset = img.getAttribute('srcset') || img.getAttribute('data-srcset') || '';
    if (srcset) {
      var bestUrl = '';
      var bestWidth = 0;
      var tokens = srcset.trim().split(/\s+/);
      var urlParts = [];
      for (var i = 0; i < tokens.length; i++) {
        var tok = tokens[i];
        var wm = tok.match(WIDTH_DESC_RE);
        if (wm) {
          var w = parseInt(wm[1], 10);
          if (urlParts.length > 0 && w > bestWidth) {
            var cand = urlParts.join(' ').replace(/^,\s*/, '');
            if (cand && !isDangerousUrl(cand)) {
              bestWidth = w;
              bestUrl = cand;
            }
          }
          urlParts = [];
        } else if (DENSITY_DESC_RE.test(tok)) {
          urlParts = [];
        } else {
          urlParts.push(tok);
        }
      }
      if (bestUrl) return resolveUrl(bestUrl, baseUrl);
    }
    var src = img.getAttribute('src') ||
      img.getAttribute('data-src') ||
      img.getAttribute('data-original') ||
      img.getAttribute('data-lazy-src') || '';
    return resolveUrl(src, baseUrl);
  }

  function trimCode(s) {
    return String(s || '')
      .replace(/\r\n?/g, '\n')
      .replace(/\u00a0/g, ' ')
      .replace(/[\u200b\ufeff]/g, '')
      .replace(/^(?:[ \t]*\n)+/, '')
      .replace(/[ \t\n]+$/, '');
  }

  function cleanLang(raw) {
    var s = String(raw || '').trim().toLowerCase();
    if (!s || LANG_SKIP[s] || !/^[a-z0-9_+.#-]+$/.test(s)) return '';
    return s;
  }

  function langFromEl(el) {
    if (!el || el.nodeType !== 1 || !el.getAttribute) return '';
    var a = el.getAttribute('data-language') ||
      el.getAttribute('data-lang') ||
      el.getAttribute('data-code-language') ||
      el.getAttribute('language');
    if (a) {
      var ca = cleanLang(a);
      if (ca) return ca;
    }
    var cls = typeof el.className === 'string' ? el.className : '';
    if (!cls) return '';
    var m = cls.match(/(?:^|\s)(?:language|lang)-([A-Za-z0-9_+.#-]+)/i) ||
      cls.match(/(?:^|\s)highlight-source-([A-Za-z0-9_+.#-]+)/i) ||
      cls.match(/(?:^|\s)code-snippet__([A-Za-z0-9_+.#-]+)/i) ||
      cls.match(/(?:^|\s)sourceCode\s+([A-Za-z0-9_+.#-]+)/i) ||
      cls.match(/brush:\s*([A-Za-z0-9_+.#-]+)/i);
    if (m) {
      var cm = cleanLang(m[1]);
      if (cm) return cm;
    }
    var hm = cls.match(/(?:^|\s)highlight-([A-Za-z0-9_+.#-]+)/i);
    if (hm) {
      var ch = cleanLang(hm[1]);
      if (ch) return ch;
    }
    return '';
  }

  function detectCodeLang(el) {
    if (!el || el.nodeType !== 1) return '';
    var cand = langFromEl(el);
    if (cand) return cand;
    var cd = el.querySelector && (el.querySelector('code[data-lang], code[data-language], code[class*="language-"]') || el.querySelector('code'));
    if (cd) {
      cand = langFromEl(cd);
      if (cand) return cand;
    }
    var p = el.parentElement;
    for (var d = 0; d < 5 && p; d++, p = p.parentElement) {
      if (p.tagName === 'ARTICLE' || p.tagName === 'MAIN' || p.tagName === 'BODY' || p.tagName === 'SECTION') break;
      cand = langFromEl(p);
      if (cand) return cand;
    }
    // Check CodeMirror / fenced-card header label siblings (e.g. ChatGPT)
    if (el.matches && el.matches('.cm-content, .CodeMirror-code')) {
      var container = el.parentElement;
      for (var c = 0; c < 4 && container && container.tagName !== 'BODY'; c++, container = container.parentElement) {
        if (container.children && container.children.length <= 4) {
          var divs = container.querySelectorAll('div, span');
          for (var j = 0; j < divs.length; j++) {
            var dv = divs[j];
            if (dv.contains(el) || el.contains(dv)) continue;
            var lbl = (dv.textContent || '').trim().toLowerCase();
            if (lbl && CODE_LANG_WORDS[lbl]) return lbl;
          }
        }
      }
    }
    return '';
  }

  function longestBacktickRun(text) {
    var maxRun = 0;
    var re = /`+/g;
    var m;
    while ((m = re.exec(text)) !== null) {
      if (m[0].length > maxRun) maxRun = m[0].length;
    }
    return maxRun;
  }

  function formatFencedCodeMd(code, lang) {
    var clean = trimCode(code);
    var safeLang = cleanLang(lang);
    var fence = '`'.repeat(Math.max(3, longestBacktickRun(clean) + 1));
    return '\n\n' + fence + safeLang + '\n' + clean + '\n' + fence + '\n\n';
  }

  function parseHtmlFragment(doc, html) {
    if (root.DOMParser) {
      try {
        var parsed = new root.DOMParser().parseFromString('<div id="__egfx_frag_root">' + html + '</div>', 'text/html');
        var holder = parsed && parsed.getElementById('__egfx_frag_root');
        if (holder) return holder;
      } catch (_e) {}
    }
    var div = doc.createElement('div');
    div.innerHTML = html;
    return div;
  }

  function serializeChildren(el) {
    if (!el) return '';
    if (typeof el.innerHTML === 'string') return el.innerHTML;
    var out = '';
    for (var i = 0; i < el.childNodes.length; i++) {
      var ch = el.childNodes[i];
      if (ch.nodeType === 3) out += ch.nodeValue || '';
      else if (ch.nodeType === 1 && typeof ch.outerHTML === 'string') out += ch.outerHTML;
    }
    return out;
  }

  function transformOutsideCodeFences(text, fn) {
    var lines = String(text || '').split('\n');
    var out = [];
    var buf = [];
    var fenceChar = '';
    var fenceLen = 0;
    function flush() {
      if (buf.length) {
        out.push(fn(buf.join('\n')));
        buf = [];
      }
    }
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i];
      if (!fenceChar) {
        var open = line.match(/^[ \t]*(`{3,}|~{3,})/);
        if (open) {
          flush();
          fenceChar = open[1].charAt(0);
          fenceLen = open[1].length;
          out.push(line);
        } else {
          buf.push(line);
        }
      } else {
        out.push(line);
        var closeRe = new RegExp('^[ \\t]*' + fenceChar + '{' + fenceLen + ',}[ \\t]*$');
        if (closeRe.test(line)) {
          fenceChar = '';
          fenceLen = 0;
        }
      }
    }
    flush();
    return out.join('\n');
  }

  var CLUTTER_IMAGE_WRAPPER_RE = /(?:^|[\s_-])(?:ad|ads|advert|advertisement|sponsor|sponsored|promo|promotion|newsletter|subscribe|signup|sidebar|related|recommend|recommended|trending|popular|share|social|author|avatar|byline|profile|comment|comments|cta|banner|outbrain|taboola|cookie|consent|popup|modal|toast|nav|menu|footer|header)(?:$|[\s_-])/i;
  var IMAGE_URL_RE = /\.(?:png|jpe?g|gif|webp|avif|svg|bmp|ico)(?:[?#].*)?$/i;
  var FOUC_EXCLUDED_ANCESTOR_SEL = 'nav,header,footer,aside,dialog,form,[role="dialog"],[role="menu"],[role="navigation"],[role="complementary"],[aria-modal="true"]';
  var METADATA_CLUTTER_ANCESTOR_SEL = [
    'aside', 'nav', 'footer', 'cite',
    '[role="complementary"]', '[role="navigation"]', '[role="contentinfo"]',
    '.related', '.recommend', '.recommended', '.more-stories', '.read-next',
    '[class*="related-"]', '[class*="-related"]', '[class*="recommend"]', '[id*="related"]',
    '.comments', '#comments', '.comment-list', '[class*="comment-"]', '[id*="comment"]',
    '.footnotes', '#footnotes', '.endnotes', '.references', '#references', '.bibliography', '.reflist',
    '[class*="footnote"]', '[id^="fn"]', '[id^="cite_note"]'
  ].join(',');

  function measureProseChars(rootEl) {
    if (!rootEl || !rootEl.cloneNode) return 0;
    var cl = rootEl.cloneNode(true);
    if (cl.querySelectorAll) {
      var junk = cl.querySelectorAll('script,style,noscript,template,svg,button,nav,header,footer,aside,dialog,form');
      for (var i = 0; i < junk.length; i++) {
        if (junk[i].parentNode) junk[i].parentNode.removeChild(junk[i]);
      }
    }
    return ((cl.textContent || '').replace(/\s+/g, ' ').trim()).length;
  }

  function promoteAriaTables(container, doc, getCSFn) {
    if (!container || !container.querySelectorAll) return;
    var ownerDoc = doc || container.ownerDocument || (typeof document !== 'undefined' ? document : null);
    if (!ownerDoc) return;
    var found = [];
    if (container.nodeType === 1) {
      var selfRole = (container.getAttribute('role') || '').trim().toLowerCase();
      if (container.tagName !== 'TABLE' && (selfRole === 'table' || selfRole === 'grid')) {
        found.push(container);
      }
    }
    var sub = container.querySelectorAll('[role="table"], [role="grid"]');
    for (var fi = 0; fi < sub.length; fi++) found.push(sub[fi]);
    if (!found.length) return;

    function closestTableOwner(node, target) {
      var p = node.parentElement;
      while (p) {
        if (p === target) return target;
        var pr = (p.getAttribute('role') || '').trim().toLowerCase();
        if (p.tagName === 'TABLE' || pr === 'table' || pr === 'grid') return p;
        if (p === container) break;
        p = p.parentElement;
      }
      return null;
    }

    function closestRowOwner(node, targetRow, stopAt) {
      var p = node.parentElement;
      while (p && p !== stopAt) {
        if (p === targetRow) return targetRow;
        var pr = (p.getAttribute('role') || '').trim().toLowerCase();
        if (p.tagName === 'TR' || pr === 'row') return p;
        p = p.parentElement;
      }
      return null;
    }

    for (var ti = found.length - 1; ti >= 0; ti--) {
      var cand = found[ti];
      if (!cand || cand.tagName === 'TABLE' || !cand.parentNode) continue;
      if (cand.closest && cand.closest('nav,[role="menu"],[role="listbox"],[role="combobox"]')) continue;
      if (cand.querySelector('input:not([type="checkbox"]):not([type="hidden"]),textarea,select,[contenteditable="true"]')) {
        continue;
      }

      var rawRows = cand.querySelectorAll('[role="row"]');
      var rows = [];
      var maxCols = 0;
      var multiColRows = 0;
      var buttonOnlyCells = 0;
      var totalDataCells = 0;

      for (var ri = 0; ri < rawRows.length; ri++) {
        var rEl = rawRows[ri];
        if (rEl.hasAttribute('hidden') || rEl.getAttribute('aria-hidden') === 'true') continue;
        if (closestTableOwner(rEl, cand) !== cand) continue;
        var rawCells = rEl.querySelectorAll('[role="columnheader"],[role="rowheader"],[role="cell"],[role="gridcell"]');
        var cells = [];
        var colSum = 0;
        var allColHeaders = true;
        for (var ci = 0; ci < rawCells.length; ci++) {
          var cEl = rawCells[ci];
          if (cEl.hasAttribute('hidden') || cEl.getAttribute('aria-hidden') === 'true') continue;
          if (closestRowOwner(cEl, rEl, cand) !== rEl) continue;
          var cRole = (cEl.getAttribute('role') || '').trim().toLowerCase();
          if (cRole !== 'columnheader') allColHeaders = false;
          var span = parseInt(cEl.getAttribute('aria-colspan') || cEl.getAttribute('colspan') || '1', 10);
          if (!span || span < 1) span = 1;
          if (span > 64) span = 64;
          colSum += span;
          if (cRole !== 'columnheader') {
            totalDataCells++;
            var cTxt = (cEl.textContent || '').replace(/\s+/g, ' ').trim();
            if (cEl.querySelector('button') && /^\d{1,2}$/.test(cTxt)) {
              buttonOnlyCells++;
            }
          }
          cells.push({ el: cEl, role: cRole, colspan: span });
        }
        if (!cells.length) continue;
        if (colSum > maxCols) maxCols = colSum;
        if (colSum >= 2) multiColRows++;
        rows.push({ el: rEl, cells: cells, allColHeaders: allColHeaders });
      }

      if (rows.length < 2 || maxCols < 2 || multiColRows < 2) continue;
      // Reject ARIA calendar datepicker grids (cells are clickable day-number buttons)
      if (totalDataCells >= 7 && buttonOnlyCells / totalDataCells > 0.7) continue;

      var tbl = ownerDoc.createElement('table');
      tbl.setAttribute('data-egfx-aria-table', '1');

      var capNodes = cand.querySelectorAll('[role="caption"]');
      for (var k = 0; k < capNodes.length; k++) {
        if (closestTableOwner(capNodes[k], cand) === cand) {
          var capTxt = (capNodes[k].textContent || '').replace(/\s+/g, ' ').trim();
          if (capTxt) {
            var capOut = ownerDoc.createElement('caption');
            capOut.textContent = capTxt;
            tbl.appendChild(capOut);
          }
          break;
        }
      }

      var headerEnd = 0;
      while (headerEnd < rows.length && rows[headerEnd].allColHeaders) {
        headerEnd++;
      }
      if (headerEnd === rows.length) headerEnd = 1;

      var thead = headerEnd > 0 ? ownerDoc.createElement('thead') : null;
      var tbody = ownerDoc.createElement('tbody');

      for (var rIdx = 0; rIdx < rows.length; rIdx++) {
        var rInfo = rows[rIdx];
        var tr = ownerDoc.createElement('tr');
        for (var cIdx = 0; cIdx < rInfo.cells.length; cIdx++) {
          var cInfo = rInfo.cells[cIdx];
          var srcCell = cInfo.el;
          var isHdr = (cInfo.role === 'columnheader' || cInfo.role === 'rowheader');
          var outCell = ownerDoc.createElement(isHdr ? 'th' : 'td');
          if (cInfo.role === 'columnheader') outCell.setAttribute('scope', 'col');
          else if (cInfo.role === 'rowheader') outCell.setAttribute('scope', 'row');

          if (cInfo.colspan > 1) outCell.setAttribute('colspan', String(cInfo.colspan));
          var rSpan = parseInt(srcCell.getAttribute('aria-rowspan') || srcCell.getAttribute('rowspan') || '1', 10);
          if (rSpan > 1 && rSpan <= 256) outCell.setAttribute('rowspan', String(rSpan));

          var align = (srcCell.getAttribute('align') || '').toLowerCase().trim();
          if (!align && srcCell.style && srcCell.style.textAlign) {
            align = String(srcCell.style.textAlign).toLowerCase().trim();
          }
          if (!align && getCSFn) {
            var ccs = getCSFn(srcCell);
            var cta = ccs && ccs.textAlign ? String(ccs.textAlign).toLowerCase().trim() : '';
            if (cta === 'center' || cta === 'right') align = cta;
          }
          if (align === 'left' || align === 'center' || align === 'right') {
            outCell.setAttribute('align', align);
          }

          for (var chIdx = 0; chIdx < srcCell.childNodes.length; chIdx++) {
            outCell.appendChild(srcCell.childNodes[chIdx].cloneNode(true));
          }
          // Unwrap sortable header <button> labels so downstream serializers don't drop header text
          if (isHdr && outCell.querySelectorAll) {
            var btns = outCell.querySelectorAll('button');
            for (var bi = 0; bi < btns.length; bi++) {
              var btn = btns[bi];
              if (!btn.parentNode) continue;
              var spanWrap = ownerDoc.createElement('span');
              while (btn.firstChild) spanWrap.appendChild(btn.firstChild);
              btn.parentNode.replaceChild(spanWrap, btn);
            }
          }
          // Recover accessible label on icon-only / checkmark cells (e.g. SVG pricing matrices)
          if (!(outCell.textContent || '').replace(/\s+/g, '').trim() && !outCell.querySelector('img')) {
            var lbl = (srcCell.getAttribute('aria-label') || '').trim();
            if (!lbl && srcCell.querySelector) {
              var lblEl = srcCell.querySelector('[aria-label]');
              if (lblEl) lbl = (lblEl.getAttribute('aria-label') || '').trim();
              if (!lbl) {
                var svgTitle = srcCell.querySelector('svg title');
                if (svgTitle) lbl = (svgTitle.textContent || '').trim();
              }
            }
            if (lbl && lbl.length <= 80) {
              outCell.textContent = lbl;
            }
          }
          tr.appendChild(outCell);
        }
        if (rIdx < headerEnd && thead) thead.appendChild(tr);
        else tbody.appendChild(tr);
      }

      if (thead && thead.children.length) tbl.appendChild(thead);
      if (tbody.children.length) tbl.appendChild(tbody);
      cand.parentNode.replaceChild(tbl, cand);
    }
  }

  function sanitizeOrderedListStarts(rootNode) {
    if (!rootNode || !rootNode.querySelectorAll) return;
    var ols = rootNode.querySelectorAll('ol[start]');
    for (var i = 0; i < ols.length; i++) {
      var raw = (ols[i].getAttribute('start') || '').trim();
      if (!/^-?\d+$/.test(raw)) {
        ols[i].removeAttribute('start');
      } else if (raw !== ols[i].getAttribute('start')) {
        ols[i].setAttribute('start', raw);
      }
    }
  }

  function isContentImageEl(cloneImg, origImg, baseUrl) {
    if (!cloneImg || cloneImg.tagName !== 'IMG') return false;
    var src = getBestImageSrc(cloneImg, baseUrl);
    if (!src) return false;
    var alt = (cloneImg.getAttribute('alt') || '').trim();
    var cls = typeof cloneImg.className === 'string' ? cloneImg.className : '';
    var w = 0, h = 0;
    if (origImg) {
      w = Math.max(origImg.naturalWidth || 0,
        typeof origImg.getBoundingClientRect === 'function' ? Math.round(origImg.getBoundingClientRect().width || 0) : 0);
      h = Math.max(origImg.naturalHeight || 0,
        typeof origImg.getBoundingClientRect === 'function' ? Math.round(origImg.getBoundingClientRect().height || 0) : 0);
    }
    if (!w) w = parseInt(cloneImg.getAttribute('width') || '0', 10) || 0;
    if (!h) h = parseInt(cloneImg.getAttribute('height') || '0', 10) || 0;
    if (w < 150 || h < 80) return false;
    if (w <= 160 && h <= 160 && /(?:avatar|author|profile|logo|icon|badge|emoji)/i.test(cls + ' ' + alt + ' ' + src)) {
      return false;
    }
    return true;
  }

  function promoteDiagramContainers(workDoc, origMap, baseUrl) {
    if (!workDoc || !workDoc.body || !workDoc.body.querySelectorAll) return;
    var imgs = Array.from(workDoc.body.querySelectorAll('img'));
    var promoted = new WeakSet();
    for (var i = 0; i < imgs.length; i++) {
      var img = imgs[i];
      if (!img.parentNode || !workDoc.body.contains(img)) continue;
      if (img.closest && img.closest('figure, picture, pre, code, table, nav, aside, header, footer, form, ul, ol')) continue;
      if (!isContentImageEl(img, origMap.get(img), baseUrl)) continue;
      // Reject images wrapped in a non-image hyperlink (promo / related-post card)
      var imgLink = img.closest && img.closest('a[href]');
      if (imgLink) {
        var lHref = (imgLink.getAttribute('href') || '').trim();
        if (!IMAGE_URL_RE.test(lHref)) continue;
      }

      var best = null;
      var cur = img.parentElement;
      for (var depth = 0; depth < 4 && cur && cur !== workDoc.body; depth++, cur = cur.parentElement) {
        var ctag = cur.tagName;
        if (ctag !== 'DIV' && ctag !== 'SPAN') break;
        if (promoted.has(cur)) break;
        var idCls = ((cur.getAttribute('id') || '') + ' ' + (typeof cur.className === 'string' ? cur.className : '')).trim();
        if (idCls && CLUTTER_IMAGE_WRAPPER_RE.test(idCls)) break;
        if (cur.querySelector('h1,h2,h3,h4,h5,h6,ul,ol,pre,table,blockquote,form,input,textarea,select,iframe,figure,picture')) break;
        if (cur.querySelectorAll('img').length !== 1) break;
        var ps = cur.querySelectorAll('p');
        if (ps.length > 1) break;
        // Measure non-button caption text and link density
        var cloneForMeasure = cur.cloneNode(true);
        var rmNodes = cloneForMeasure.querySelectorAll('button, script, style, noscript, img, svg');
        for (var r = 0; r < rmNodes.length; r++) {
          if (rmNodes[r].parentNode) rmNodes[r].parentNode.removeChild(rmNodes[r]);
        }
        var capText = (cloneForMeasure.textContent || '').replace(/\s+/g, ' ').trim();
        if (capText.length > 280) break;
        var links = cloneForMeasure.querySelectorAll('a[href]');
        if (links.length > 2) break;
        if (links.length > 0 && capText.length > 0) {
          var linkChars = 0;
          for (var li = 0; li < links.length; li++) {
            linkChars += ((links[li].textContent || '').replace(/\s+/g, ' ').trim()).length;
          }
          if (linkChars / capText.length > 0.5) break;
        }
        best = cur;
      }
      if (!best || !best.parentNode) continue;

      var fig = workDoc.createElement('figure');
      var imgClone = img.cloneNode(true);
      fig.appendChild(imgClone);

      var capWork = best.cloneNode(true);
      var capStrip = capWork.querySelectorAll('img, button, script, style, noscript, svg');
      for (var csIdx = 0; csIdx < capStrip.length; csIdx++) {
        if (capStrip[csIdx].parentNode) capStrip[csIdx].parentNode.removeChild(capStrip[csIdx]);
      }
      var capEmpties = capWork.querySelectorAll('div, span, p');
      for (var ceIdx = capEmpties.length - 1; ceIdx >= 0; ceIdx--) {
        if (!(capEmpties[ceIdx].textContent || '').trim() && capEmpties[ceIdx].parentNode) {
          capEmpties[ceIdx].parentNode.removeChild(capEmpties[ceIdx]);
        }
      }
      var finalCapText = (capWork.textContent || '').replace(/\s+/g, ' ').trim();
      if (finalCapText) {
        var figcap = workDoc.createElement('figcaption');
        while (capWork.firstChild) {
          figcap.appendChild(capWork.firstChild);
        }
        fig.appendChild(figcap);
      }

      promoted.add(best);
      best.parentNode.replaceChild(fig, best);
    }
  }

  // -------------------------------------------------------------------------
  // 1. Live-DOM Pre-Pass (Zero Mutation of Live Document)
  // -------------------------------------------------------------------------

  // Gutter-aware code text extraction, shared by the clip's code-block pass
  // and `codeText'.  ORIGOF maps an element to its live counterpart (the
  // clone-to-live map in the clip, identity on the live page); DIRTYSET
  // holds elements whose live innerText would no longer match, and
  // EXCLUDEDSET the nodes left out of the text.
  function createCodeExtractor(view, origOf, dirtySet, excludedSet) {
    function markDirty(el) {
      var p = el;
      while (p && !dirtySet.has(p)) {
        dirtySet.add(p);
        p = p.parentNode;
      }
    }

    function getCS(el) {
      var oe = origOf(el);
      if (!oe || oe.nodeType !== 1) return null;
      if (!view || typeof view.getComputedStyle !== 'function') return null;
      try {
        return view.getComputedStyle(oe);
      } catch (_e) {
        return null;
      }
    }

    function isRendered(oe) {
      return !!(oe && oe.isConnected && typeof oe.getClientRects === 'function' && oe.getClientRects().length > 0);
    }

    function isUnselectable(el) {
      var cs = getCS(el);
      if (!cs) return false;
      var us = cs.userSelect || cs.webkitUserSelect || '';
      return us === 'none';
    }

    function hasSelectableText(node) {
      if (!node || excludedSet.has(node)) return false;
      if (node.nodeType === 3) {
        return !!(node.nodeValue && /\S/.test(node.nodeValue) && !isUnselectable(node.parentElement));
      }
      if (node.nodeType !== 1) return false;
      for (var i = 0; i < node.childNodes.length; i++) {
        if (hasSelectableText(node.childNodes[i])) return true;
      }
      return false;
    }

    function markUnselectableInCode(codeRoot) {
      var sel = hasSelectableText(codeRoot);
      var els = codeRoot.querySelectorAll('*');
      for (var k = 0; k < els.length; k++) {
        var el = els[k];
        if (excludedSet.has(el)) continue;
        var tag = el.tagName;
        if (tag === 'BUTTON' || tag === 'STYLE' || tag === 'SCRIPT') {
          excludedSet.add(el);
          markDirty(el.parentNode);
          continue;
        }
        var cls = typeof el.className === 'string' ? el.className : '';
        if (/(?:^|[\s_-])(gutter|linenos?|line-numbers?-rows?|hljs-ln-numbers|rouge-gutter|react-syntax-highlighter-line-number|lnt)(?:$|[\s_-])/i.test(cls)) {
          excludedSet.add(el);
          markDirty(el.parentNode);
          continue;
        }
        if (sel && isUnselectable(el) && !hasSelectableText(el)) {
          excludedSet.add(el);
          markDirty(el.parentNode);
          continue;
        }
        var ecs = getCS(el);
        if (ecs && (ecs.display === 'flex' || ecs.display === 'inline-flex') &&
            ecs.flexDirection !== 'column' && ecs.flexDirection !== 'column-reverse' &&
            el.children && el.children.length > 1) {
          markDirty(el);
        }
      }
    }

    function isGutterCodeNode(n) {
      var selfCls = typeof n.className === 'string' ? n.className : '';
      if (/(?:^|[\s_-])(gutter|linenos?|line-numbers-rows|hljs-ln-numbers|rouge-gutter)(?:$|[\s_-])/i.test(selfCls)) {
        return true;
      }
      var cell = n.closest && n.closest('td,th');
      if (cell) {
        var cellCls = typeof cell.className === 'string' ? cell.className : '';
        if (/(?:^|[\s_-])(gutter|linenos?|line-numbers?|hljs-ln-numbers|rouge-gutter)(?:$|[\s_-])/i.test(cellCls)) {
          return true;
        }
      }
      if (!hasSelectableText(n)) {
        var tbl = n.closest && n.closest('table');
        if (tbl) {
          var sibs = tbl.querySelectorAll('pre');
          for (var si = 0; si < sibs.length; si++) {
            if (sibs[si] !== n && hasSelectableText(sibs[si])) return true;
          }
        }
      }
      return false;
    }

    function isBlockDisplay(el, pcs) {
      var cs = getCS(el);
      if (cs) {
        var d = cs.display || '';
        if (d === 'none') return false;
        if (d === 'contents' || d === 'table-cell' || d === 'table-column' ||
            d === 'table-column-group' || d.indexOf('inline') === 0 || d.indexOf('ruby') === 0) {
          return false;
        }
        if (pcs) {
          var pd = pcs.display || '';
          if ((pd === 'flex' || pd === 'inline-flex') &&
              pcs.flexDirection !== 'column' && pcs.flexDirection !== 'column-reverse') {
            return false;
          }
        }
        return true;
      }
      // Structural fallback when live computed style is unavailable (e.g. headless DOM tests)
      if (BLOCK_TAGS[el.tagName]) return true;
      if (el.tagName === 'CODE' && el.parentElement && el.parentElement.tagName === 'PRE') {
        // WeChat multi-<code> inside <pre>
        var codeSibs = 0;
        for (var i = 0; i < el.parentElement.children.length; i++) {
          if (el.parentElement.children[i].tagName === 'CODE') codeSibs++;
        }
        if (codeSibs > 1) return true;
      }
      if (el.matches && el.matches('.line, .ec-line, .cm-line, .CodeMirror-line, [data-line], [data-line-number]')) {
        return true;
      }
      return false;
    }

    function sameVisualRow(prevEl, curEl) {
      var po = origOf(prevEl);
      var co = origOf(curEl);
      if (!isRendered(po) || !isRendered(co)) return false;
      var pr = po.getBoundingClientRect();
      var cr = co.getBoundingClientRect();
      if (pr.height <= 0 || cr.height <= 0) return false;
      return cr.top < pr.bottom - 1 && pr.top < cr.bottom - 1;
    }

    function visibleText(node, isPre) {
      if (!node || excludedSet.has(node)) return '';
      if (node.nodeType === 3) {
        var val = node.nodeValue || '';
        var pcs = getCS(node.parentNode);
        var ws = pcs ? pcs.whiteSpace : (isPre ? 'pre' : 'normal');
        if (ws === 'pre' || ws === 'pre-wrap' || ws === 'break-spaces') return val;
        if (ws === 'pre-line') return val.replace(/[ \t\f\v]+/g, ' ');
        return val.replace(/\s+/g, ' ');
      }
      if (node.nodeType !== 1) return '';
      if (node.tagName === 'BR') return '\n';
      var orig = origOf(node);
      if (!dirtySet.has(node) && isRendered(orig) && typeof orig.innerText === 'string') {
        return orig.innerText.replace(/\r\n?/g, '\n');
      }
      var ncs = getCS(node);
      var pws = ncs ? ncs.whiteSpace : (isPre ? 'pre' : 'normal');
      var preWS = (pws === 'pre' || pws === 'pre-wrap' || pws === 'break-spaces');
      var out = '';
      var needNL = false;
      var prevEl = null;
      var prevCell = false;
      for (var ci = 0; ci < node.childNodes.length; ci++) {
        var ch = node.childNodes[ci];
        if (excludedSet.has(ch)) continue;
        if (ch.nodeType === 3) {
          var sv = visibleText(ch, isPre);
          if (!sv) continue;
          if (!preWS && !/\S/.test(sv)) {
            if (out && !out.endsWith('\n') && !out.endsWith(' ') && !needNL) {
              var nxt = ch.nextSibling;
              while (nxt && (excludedSet.has(nxt) || (nxt.nodeType === 3 && !/\S/.test(nxt.nodeValue || '')))) {
                nxt = nxt.nextSibling;
              }
              if (nxt && (nxt.nodeType !== 1 || !isBlockDisplay(nxt, ncs))) out += ' ';
            }
            continue;
          }
          if (isPre && needNL && sv.charAt(0) === '\n') {
            out += sv;
            needNL = false;
            continue;
          }
          if (needNL) {
            if (!out.endsWith('\n')) out += '\n';
            needNL = false;
          }
          out += sv;
          prevEl = null;
          prevCell = false;
          continue;
        }
        if (ch.nodeType !== 1) continue;
        if (ch.tagName === 'BR') {
          if (needNL) {
            if (!out.endsWith('\n')) out += '\n';
            needNL = false;
          }
          out += '\n';
          prevEl = ch;
          prevCell = false;
          continue;
        }
        var ccs = getCS(ch);
        var cdisp = ccs ? ccs.display : '';
        var isCell = (cdisp === 'table-cell' || ch.tagName === 'TD' || ch.tagName === 'TH');
        var isBlk = !isCell && isBlockDisplay(ch, ncs);
        if (prevEl && isBlk && sameVisualRow(prevEl, ch)) {
          isBlk = false;
        }
        var ct = visibleText(ch, isPre);
        var chOrig = origOf(ch);
        var emptyLine = false;
        if (!ct && isPre && isBlk && isRendered(chOrig) && chOrig.getBoundingClientRect().height > 0) {
          ct = '\n';
          emptyLine = true;
        }
        if (!ct && !emptyLine) continue;
        if (isCell && prevCell && out && !out.endsWith('\n') && !out.endsWith('\t')) {
          out += '\t';
        } else if ((isBlk || needNL) && out) {
          if (!out.endsWith('\n')) out += '\n';
        }
        needNL = false;
        out += ct;
        if (isBlk && !ct.endsWith('\n')) needNL = true;
        prevEl = ch;
        prevCell = isCell;
      }
      return out;
    }

    return {
      markDirty: markDirty,
      getCS: getCS,
      markUnselectableInCode: markUnselectableInCode,
      isGutterCodeNode: isGutterCodeNode,
      visibleText: visibleText
    };
  }

  function liveCodeExtractor(el) {
    var view = el.ownerDocument && el.ownerDocument.defaultView;
    return createCodeExtractor(view, function (n) { return n; }, new WeakSet(), new WeakSet());
  }

  // Return the text of the live code block EL as the clipper keeps it:
  // gutters, buttons and unselectable decorations left out, surrounding
  // blank lines trimmed.  Virtualized CodeMirror 5/6 editors return the
  // full document via their editor API when attached.  A table is read
  // through its code pre.  The page is not modified.
  function codeText(el) {
    if (!el || el.nodeType !== 1 || !el.isConnected) return '';
    try {
      var cm5 = el.closest && el.closest('.CodeMirror');
      if (cm5 && cm5.CodeMirror && typeof cm5.CodeMirror.getValue === 'function') {
        return trimCode(String(cm5.CodeMirror.getValue()).replace(/\r\n?/g, '\n'));
      }
      var cm6 = (el.classList && el.classList.contains('cm-content'))
        ? el
        : (el.closest && el.closest('.cm-content'));
      if (cm6 && cm6.cmView && cm6.cmView.view && cm6.cmView.view.state && cm6.cmView.view.state.doc) {
        return trimCode(String(cm6.cmView.view.state.doc.toString()).replace(/\r\n?/g, '\n'));
      }
    } catch (_e) {}
    var cx = liveCodeExtractor(el);
    if (el.tagName === 'TABLE') {
      var pres = el.querySelectorAll('pre');
      var code = null;
      for (var i = 0; i < pres.length && !code; i++) {
        if (!cx.isGutterCodeNode(pres[i])) code = pres[i];
      }
      if (!code) return '';
      el = code;
    }
    cx.markUnselectableInCode(el);
    return trimCode(cx.visibleText(el, true));
  }

  // Return true when the live element EL is a line-number gutter.
  function isGutterCode(el) {
    if (!el || el.nodeType !== 1) return false;
    return liveCodeExtractor(el).isGutterCodeNode(el);
  }

  function prepareWorkDocument(liveDoc) {
    var workDoc = liveDoc.cloneNode(true);
    var origMap = new WeakMap();
    var dirtySet = new WeakSet();
    var excludedSet = new WeakSet();
    var preservedCodeMap = {};
    var preservedSeq = 0;

    if (liveDoc.documentElement && workDoc.documentElement) {
      origMap.set(workDoc.documentElement, liveDoc.documentElement);
    }

    function removeNode(el) {
      if (el && el.parentNode) {
        markDirty(el.parentNode);
        el.parentNode.removeChild(el);
      }
    }

    function mapSubtree(origRoot, cloneRoot) {
      if (!origRoot || !cloneRoot || !origRoot.querySelectorAll || !cloneRoot.querySelectorAll) return;
      var oAll = origRoot.querySelectorAll('*');
      var cAll = cloneRoot.querySelectorAll('*');
      if (oAll.length !== cAll.length) return;
      for (var i = 0; i < oAll.length; i++) {
        origMap.set(cAll[i], oAll[i]);
      }
    }

    var cx = createCodeExtractor(
      liveDoc.defaultView || (typeof window !== 'undefined' ? window : null),
      function (el) { return origMap.get(el); }, dirtySet, excludedSet);
    var markDirty = cx.markDirty;
    var getCS = cx.getCS;
    var markUnselectableInCode = cx.markUnselectableInCode;
    var isGutterCodeNode = cx.isGutterCodeNode;
    var visibleText = cx.visibleText;

    function findCodeWrapperTable(node) {
      var tbl = node.closest && node.closest('table');
      if (!tbl) return null;
      var cls = typeof tbl.className === 'string' ? tbl.className : '';
      if (/(?:highlight|rouge|pygments|hljs-ln|code-table|linenos)/i.test(cls)) return tbl;
      var pres = tbl.querySelectorAll('pre');
      var cells = tbl.querySelectorAll('td, th');
      var hasGutter = false;
      for (var i = 0; i < cells.length; i++) {
        var cc = typeof cells[i].className === 'string' ? cells[i].className : '';
        if (/(?:^|[\s_-])(gutter|linenos?|line-numbers?|hljs-ln-numbers|rouge-gutter)(?:$|[\s_-])/i.test(cc)) {
          hasGutter = true;
          break;
        }
      }
      if (hasGutter && pres.length <= 2) return tbl;
      if (cells.length === 2 && pres.length === 2) {
        if (isGutterCodeNode(pres[0]) || isGutterCodeNode(pres[1])) return tbl;
      }
      return null;
    }

    // Map live elements -> cloned elements
    mapSubtree(liveDoc, workDoc);

    // Flatten open Shadow Roots from liveDoc into workDoc
    if (liveDoc.body && workDoc.body) {
      var liveBodyEls = Array.from(liveDoc.body.querySelectorAll('*'));
      var workBodyEls = Array.from(workDoc.body.querySelectorAll('*'));
      if (liveBodyEls.length === workBodyEls.length) {
        for (var si = liveBodyEls.length - 1; si >= 0; si--) {
          var liveEl = liveBodyEls[si];
          if (liveEl.shadowRoot && liveEl.shadowRoot.childNodes && liveEl.shadowRoot.childNodes.length > 0) {
            var workEl = workBodyEls[si];
            try {
              var shadowWrap = workDoc.createElement('div');
              shadowWrap.innerHTML = liveEl.shadowRoot.innerHTML;
              // Map shadow elements to live shadow elements before inserting
              mapSubtree(liveEl.shadowRoot, shadowWrap);
              while (workEl.firstChild) workEl.removeChild(workEl.firstChild);
              while (shadowWrap.firstChild) workEl.appendChild(shadowWrap.firstChild);
            } catch (_e) {}
          }
        }
      }
    }

    // Strip egfx-browser injected UI layers from workDoc
    if (workDoc.querySelectorAll) {
      var egfxOverlays = workDoc.querySelectorAll('#__egfx_reader_root, #__egfx_hints_layer, #__egfx_hover_pill, [id^="__egfx_"]');
      for (var ei = 0; ei < egfxOverlays.length; ei++) {
        removeNode(egfxOverlays[ei]);
      }
    }

    // Strip live-hidden nodes (protecting math/KaTeX, noscript, closed <details>,
    // and anti-FOUC dominant prose wrappers such as WeChat `#js_content').
    // Also preserve explicit inline table-cell text alignment & tiny tracking-pixel dimensions.
    if (workDoc.body) {
      var workAll = workDoc.body.querySelectorAll('*');
      var toHide = [];
      var foucRevealed = new WeakSet();
      var bodyProseLen = -1;

      function hasFoucRevealedAncestor(node) {
        var p = node && node.parentElement;
        while (p && p !== workDoc.body) {
          if (foucRevealed.has(p)) return true;
          p = p.parentElement;
        }
        return false;
      }

      for (var hi = 0; hi < workAll.length; hi++) {
        var ce = workAll[hi];
        var oe = origMap.get(ce);
        if (!oe || oe.nodeType !== 1) continue;
        var tag = ce.tagName;
        var roleAttr = (ce.getAttribute('role') || '').trim().toLowerCase();
        // Preserve explicit inline alignment on native & ARIA table cells (Defuddle strips style="")
        if ((tag === 'TH' || tag === 'TD' || roleAttr === 'cell' || roleAttr === 'gridcell' ||
             roleAttr === 'columnheader' || roleAttr === 'rowheader') &&
            !ce.getAttribute('align') && oe.style && oe.style.textAlign) {
          var ta = String(oe.style.textAlign).toLowerCase().trim();
          if (ta === 'left' || ta === 'center' || ta === 'right') {
            ce.setAttribute('align', ta);
          }
        }
        // Carry rendered dimensions on tiny alt-less tracking pixels
        if (tag === 'IMG' && !ce.getAttribute('width') && !ce.getAttribute('height') &&
            !(oe.getAttribute('alt') || '').trim() && typeof oe.getBoundingClientRect === 'function') {
          var ir = oe.getBoundingClientRect();
          if (ir.width > 0 && ir.width <= 32 && ir.height > 0 && ir.height <= 32) {
            ce.setAttribute('width', String(Math.round(ir.width)));
            ce.setAttribute('height', String(Math.round(ir.height)));
          }
        }
        if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'TEMPLATE') continue;
        if (ce.closest && ce.closest('math, svg, .katex, .katex-mathml, .MathJax, mjx-container, .math')) continue;
        var cs = getCS(ce);
        if (!cs) continue;
        var inClosedDetails = !!(ce.closest && ce.closest('details:not([open])') && tag !== 'DETAILS' && tag !== 'SUMMARY');
        var srHidden = !inClosedDetails &&
          cs.overflow === 'hidden' &&
          (oe.offsetWidth <= 2 || oe.offsetHeight <= 2) &&
          (cs.position === 'absolute' || cs.position === 'fixed');
        var hardHidden = oe.hasAttribute('hidden') ||
          oe.getAttribute('aria-hidden') === 'true' ||
          cs.display === 'none' ||
          cs.visibility === 'collapse';
        var ownInlineHidden = !!(oe.style && (
          String(oe.style.visibility || '').toLowerCase() === 'hidden' ||
          (oe.style.opacity !== '' && parseFloat(oe.style.opacity) === 0)
        )) || !!(ce.classList && (ce.classList.contains('invisible') || ce.classList.contains('opacity-0')));
        var softHidden = !hardHidden && !srHidden && (
          cs.visibility === 'hidden' ||
          parseFloat(cs.opacity) === 0
        );

        if (softHidden) {
          // Inherited `visibility: hidden` inside an already-revealed anti-FOUC prose wrapper
          if (hasFoucRevealedAncestor(ce) && !ownInlineHidden && parseFloat(cs.opacity) !== 0) {
            softHidden = false;
          } else if (!(ce.closest && ce.closest(FOUC_EXCLUDED_ANCESTOR_SEL))) {
            if (bodyProseLen < 0) bodyProseLen = measureProseChars(workDoc.body);
            var ceProse = measureProseChars(ce);
            var isWeChatMain = (ce.id === 'js_content' ||
              (ce.classList && ce.classList.contains('rich_media_content'))) && ceProse >= 60;
            var isDominantProse = ceProse >= 200 && bodyProseLen > 0 && (ceProse / bodyProseLen) >= 0.75;
            if (isWeChatMain || isDominantProse) {
              foucRevealed.add(ce);
              if (ce.style) {
                ce.style.visibility = '';
                ce.style.opacity = '';
                if (!ce.getAttribute('style') || !ce.getAttribute('style').trim()) {
                  ce.removeAttribute('style');
                }
              }
              if (ce.classList) {
                ce.classList.remove('invisible');
                ce.classList.remove('opacity-0');
              }
              softHidden = false;
            }
          }
        }

        if (hardHidden || softHidden || srHidden) {
          toHide.push(ce);
        }
      }
      for (var ri = 0; ri < toHide.length; ri++) {
        removeNode(toHide[ri]);
      }
    }

    // Promote visible WAI-ARIA `role="table"` / `role="grid"` structures into
    // semantic HTML `<table>` elements after hidden mobile duplicate rows are stripped.
    if (workDoc.body) {
      promoteAriaTables(workDoc.body, workDoc, getCS);
      // Unwrap citation/footnote `<time>` into `<span>` in workDoc so Defuddle
      // neither mistakes citation dates for article publication dates nor strips
      // them via `removeMetadataBlock` from reference entries.
      var citeTimes = workDoc.body.querySelectorAll(
        'cite time, #references time, .references time, #footnotes time, .footnotes time, .endnotes time, .bibliography time, .reflist time'
      );
      for (var cti = 0; cti < citeTimes.length; cti++) {
        var ctEl = citeTimes[cti];
        if (!ctEl.parentNode) continue;
        var ctSpan = workDoc.createElement('span');
        while (ctEl.firstChild) ctSpan.appendChild(ctEl.firstChild);
        ctEl.parentNode.replaceChild(ctSpan, ctEl);
      }
    }

    // Live-DOM code block normalization (preserves Issue #12 fidelity across all highlighters)
    if (workDoc.body) {
      var codeNodes = Array.from(workDoc.body.querySelectorAll('pre, .CodeMirror-code, .cm-content'));
      for (var ci = 0; ci < codeNodes.length; ci++) {
        var cn = codeNodes[ci];
        if (!cn.parentNode || !workDoc.body.contains(cn)) continue;
        if (cn.closest && cn.closest('[data-egfx-code="1"]')) continue;
        if (cn.tagName === 'PRE' && cn.parentElement && cn.parentElement.closest &&
            cn.parentElement.closest('.CodeMirror-code, .cm-content')) {
          continue;
        }
        if (isGutterCodeNode(cn)) {
          var gCell = cn.closest && cn.closest('td,th');
          removeNode(gCell && gCell.querySelectorAll('pre').length === 1 ? gCell : cn);
          continue;
        }
        // Skip empty/tiny code containers that contain nested non-code tables
        markUnselectableInCode(cn);
        var codeText = trimCode(visibleText(cn, true));
        if (!codeText) continue;
        var lang = detectCodeLang(origMap.get(cn) || cn);
        var target = findCodeWrapperTable(cn) || cn;
        var cid = preservedSeq++;
        var marker = '__EGFX_CODE_BLOCK_' + cid + '__';
        preservedCodeMap[marker] = { text: codeText, lang: lang };

        var newPre = workDoc.createElement('pre');
        newPre.setAttribute('data-egfx-code', '1');
        var newCode = workDoc.createElement('code');
        if (lang) {
          newCode.setAttribute('data-lang', lang);
          newCode.setAttribute('class', 'language-' + lang);
        }
        // Keep real text after marker so Defuddle scoring / wordCount stay accurate
        newCode.textContent = marker + '\n' + codeText;
        newPre.appendChild(newCode);
        if (target.parentNode) {
          target.parentNode.replaceChild(newPre, target);
        }
      }
    }

    // Sanitize invalid <ol start="..."> attributes (e.g. React's start="undefined")
    // before Defuddle/Turndown parses them into NaN.
    sanitizeOrderedListStarts(workDoc);

    // Promote standalone content-diagram/image wrapper <div>s into semantic
    // <figure>/<figcaption> so Defuddle's ContentScorer preserves them without
    // weakening clutter removal on promo/sidebar/author cards.
    var liveBaseUrl = (liveDoc.location && liveDoc.location.href) || '';
    promoteDiagramContainers(workDoc, origMap, liveBaseUrl);

    return { workDoc: workDoc, preservedCodeMap: preservedCodeMap };
  }

  function restorePreservedCodeInDom(container, preservedCodeMap) {
    if (!container || !preservedCodeMap) return;
    var pres = container.querySelectorAll('pre');
    for (var i = 0; i < pres.length; i++) {
      var pre = pres[i];
      var codeEl = pre.querySelector('code') || pre;
      var raw = codeEl.textContent || '';
      var m = raw.match(/^\s*(__EGFX_CODE_BLOCK_\d+__)(?:\r?\n|$)/);
      if (m && preservedCodeMap[m[1]]) {
        var entry = preservedCodeMap[m[1]];
        codeEl.textContent = entry.text;
        if (entry.lang) {
          codeEl.setAttribute('data-lang', entry.lang);
          codeEl.setAttribute('class', 'language-' + entry.lang);
        }
      }
    }
  }

  // -------------------------------------------------------------------------
  // 2. Enhanced Markdown Converter (Defuddle Turndown + Alignment / <dl> / <details> / CJK polish)
  // -------------------------------------------------------------------------

  function isDirectTableChild(el, table) {
    var p = el.parentNode;
    while (p && p !== table) {
      if (p.nodeName === 'TABLE') return false;
      p = p.parentNode;
    }
    return p === table;
  }

  function getDirectTableRows(table) {
    var theadRows = [];
    var bodyRows = [];
    var footRows = [];
    var children = table.children || [];
    for (var i = 0; i < children.length; i++) {
      var ch = children[i];
      var tn = ch.tagName;
      if (tn === 'THEAD') {
        var trs = ch.children || [];
        for (var a = 0; a < trs.length; a++) {
          if (trs[a].tagName === 'TR') theadRows.push(trs[a]);
        }
      } else if (tn === 'TBODY') {
        var btrs = ch.children || [];
        for (var b = 0; b < btrs.length; b++) {
          if (btrs[b].tagName === 'TR') bodyRows.push(btrs[b]);
        }
      } else if (tn === 'TFOOT') {
        var ftrs = ch.children || [];
        for (var f = 0; f < ftrs.length; f++) {
          if (ftrs[f].tagName === 'TR') footRows.push(ftrs[f]);
        }
      } else if (tn === 'TR') {
        bodyRows.push(ch);
      }
    }
    if (!theadRows.length && !bodyRows.length && !footRows.length) {
      var allTr = table.querySelectorAll('tr');
      for (var k = 0; k < allTr.length; k++) {
        if (isDirectTableChild(allTr[k], table)) bodyRows.push(allTr[k]);
      }
    }
    return {
      thead: theadRows,
      body: bodyRows,
      tfoot: footRows,
      all: theadRows.concat(bodyRows, footRows)
    };
  }

  function getDirectRowCells(tr) {
    var cells = [];
    var ch = tr.children || [];
    for (var i = 0; i < ch.length; i++) {
      if (ch[i].tagName === 'TD' || ch[i].tagName === 'TH') {
        cells.push(ch[i]);
      }
    }
    return cells;
  }

  function detectCellAlign(cell) {
    if (!cell || !cell.getAttribute) return '';
    var a = (cell.getAttribute('align') || '').toLowerCase().trim();
    if (a === 'left' || a === 'center' || a === 'right') return a;
    var st = cell.getAttribute('style') || '';
    var m = st.match(/text-align\s*:\s*(left|center|right)/i);
    return m ? m[1].toLowerCase() : '';
  }

  function collectSimpleTableAlignments(container) {
    var alignsList = [];
    var tables = container.querySelectorAll('table');
    for (var i = 0; i < tables.length; i++) {
      var tbl = tables[i];
      if (tbl.classList && (tbl.classList.contains('ltx_equation') ||
          tbl.classList.contains('ltx_eqn_table') || tbl.classList.contains('numblk'))) {
        continue;
      }
      var hasNested = Array.from(tbl.querySelectorAll('table')).some(function (t) { return t !== tbl; });
      var rowsObj = getDirectTableRows(tbl);
      if (hasNested || !rowsObj.all.length) continue;
      var directCells = [];
      var isSingleCol = true;
      var hasSpan = false;
      var maxCols = 0;
      for (var r = 0; r < rowsObj.all.length; r++) {
        var rcs = getDirectRowCells(rowsObj.all[r]);
        if (rcs.length > 1) isSingleCol = false;
        if (rcs.length > maxCols) maxCols = rcs.length;
        for (var c = 0; c < rcs.length; c++) {
          directCells.push(rcs[c]);
          if (rcs[c].hasAttribute('colspan') || rcs[c].hasAttribute('rowspan')) {
            hasSpan = true;
          }
        }
      }
      if (isSingleCol || directCells.length <= 1 || hasSpan || maxCols === 0) continue;
      var cols = new Array(maxCols).fill('');
      for (var ri = 0; ri < Math.min(2, rowsObj.all.length); ri++) {
        var cells = getDirectRowCells(rowsObj.all[ri]);
        for (var ci = 0; ci < cells.length && ci < maxCols; ci++) {
          if (!cols[ci]) cols[ci] = detectCellAlign(cells[ci]);
        }
      }
      alignsList.push(cols);
    }
    return alignsList;
  }

  function applyTableAlignmentsMd(md, alignsList) {
    if (!alignsList || !alignsList.length) return md;
    var idx = 0;
    return transformOutsideCodeFences(md, function (chunk) {
      return chunk.replace(/^\|(?: --- \|)+$/gm, function (line) {
        if (idx >= alignsList.length) return line;
        var cols = alignsList[idx++];
        var count = (line.match(/---/g) || []).length;
        if (count !== cols.length) return line;
        var anyAlign = cols.some(function (a) { return !!a; });
        if (!anyAlign) return line;
        var segs = cols.map(function (a) {
          if (a === 'left') return ':---';
          if (a === 'center') return ':---:';
          if (a === 'right') return '---:';
          return '---';
        });
        return '| ' + segs.join(' | ') + ' |';
      });
    });
  }

  function transformDlForMarkdown(container, doc) {
    var dls = Array.from(container.querySelectorAll('dl'));
    for (var i = dls.length - 1; i >= 0; i--) {
      var dl = dls[i];
      if (!dl.parentNode) continue;
      var ul = doc.createElement('ul');
      var curLi = null;
      var children = Array.from(dl.children || []);
      for (var j = 0; j < children.length; j++) {
        var ch = children[j];
        if (ch.tagName === 'DT') {
          curLi = doc.createElement('li');
          var strong = doc.createElement('strong');
          while (ch.firstChild) strong.appendChild(ch.firstChild);
          curLi.appendChild(strong);
          ul.appendChild(curLi);
        } else if (ch.tagName === 'DD') {
          if (!curLi) {
            curLi = doc.createElement('li');
            ul.appendChild(curLi);
          }
          var hasBlock = !!ch.querySelector('p, ul, ol, pre, blockquote, table, dl');
          if (!hasBlock && curLi.childNodes.length === 1) {
            curLi.appendChild(doc.createTextNode(': '));
            while (ch.firstChild) curLi.appendChild(ch.firstChild);
          } else {
            var wrap = doc.createElement('div');
            while (ch.firstChild) wrap.appendChild(ch.firstChild);
            curLi.appendChild(wrap);
          }
        }
      }
      if (ul.children.length > 0) {
        dl.parentNode.replaceChild(ul, dl);
      }
    }
  }

  function polishCjkMarkdownSpacing(text) {
    // Split on inline code spans so backtick content is never touched
    var parts = text.split(/(`+[^`]*?`+)/g);
    for (var i = 0; i < parts.length; i += 2) {
      // Remove spurious spaces Defuddle inserts before fullwidth CJK punctuation after emphasis/links
      parts[i] = parts[i]
        .replace(/(\*{1,3}|~~|==|\)) ([，。、：；！？）】》』」])/g, '$1$2')
        .replace(/([（【《『「、]) (\*{1,3})/g, '$1$2');
    }
    return parts.join('');
  }

  function htmlToMarkdown(cleanHtml, url, doc) {
    var ownerDoc = doc || (typeof document !== 'undefined' ? document : null);
    if (!cleanHtml || !String(cleanHtml).trim()) return '';
    if (!root.Defuddle || typeof root.Defuddle.createMarkdownContent !== 'function') {
      // Graceful fallback if Defuddle is missing
      var fRoot = parseHtmlFragment(ownerDoc, cleanHtml);
      return (fRoot.textContent || '').trim();
    }

    var holder = parseHtmlFragment(ownerDoc, cleanHtml);
    var hDoc = holder.ownerDocument || ownerDoc;

    // 0. Strip invalid non-integer <ol start="..."> & promote ARIA tables (covers selection/hint clips)
    sanitizeOrderedListStarts(holder);
    promoteAriaTables(holder, hDoc, null);

    // 1. Protect block-level <details> outside tables
    var placeholders = {};
    var pSeq = 0;
    var detailsList = Array.from(holder.querySelectorAll('details'));
    for (var di = detailsList.length - 1; di >= 0; di--) {
      var det = detailsList[di];
      if (!det.parentNode || (det.closest && det.closest('table'))) continue;
      var sumEl = null;
      for (var si = 0; si < det.children.length; si++) {
        if (det.children[si].tagName === 'SUMMARY') {
          sumEl = det.children[si];
          break;
        }
      }
      var sumText = sumEl ? (sumEl.textContent || '').replace(/\s+/g, ' ').trim() : 'Details';
      if (sumEl && sumEl.parentNode) sumEl.parentNode.removeChild(sumEl);
      var innerHtml = serializeChildren(det);
      var innerMd = innerHtml.trim() ? htmlToMarkdown(innerHtml, url, hDoc) : '';
      var dTok = 'EGFXDETAILSHOLDER' + (pSeq++) + 'X';
      placeholders[dTok] = '<details>\n<summary>' + sumText + '</summary>\n\n' + innerMd + '\n\n</details>';
      var dp = hDoc.createElement('p');
      dp.textContent = dTok;
      det.parentNode.replaceChild(dp, det);
    }

    // 2. Transform <dl> into clean Markdown definition list items
    transformDlForMarkdown(holder, hDoc);

    // 3. Protect <pre> blocks that have intentional leading line-1 horizontal indentation
    //    (Defuddle's formatFencedCode calls code.trim(), which strips line-1 spaces)
    var pres = Array.from(holder.querySelectorAll('pre'));
    for (var pi = 0; pi < pres.length; pi++) {
      var pre = pres[pi];
      if (!pre.parentNode || (pre.closest && pre.closest('table'))) continue;
      var codeEl = pre.querySelector('code') || pre;
      var rawCode = trimCode(codeEl.textContent || '');
      if (!rawCode) continue;
      if (/^[ \t]/.test(rawCode)) {
        var lang = codeEl.getAttribute('data-lang') ||
          codeEl.getAttribute('data-language') ||
          (codeEl.getAttribute('class') || '').replace(/^.*language-([A-Za-z0-9_+.#-]+).*$/, '$1') ||
          pre.getAttribute('data-language') || '';
        if (lang === (codeEl.getAttribute('class') || '')) lang = '';
        var pTok = 'EGFXPREHOLDER' + (pSeq++) + 'X';
        placeholders[pTok] = formatFencedCodeMd(rawCode, lang).trim();
        var pp = hDoc.createElement('p');
        pp.textContent = pTok;
        pre.parentNode.replaceChild(pp, pre);
      }
    }

    // 4. Collect table alignments before Turndown strips align attributes
    var tableAligns = collectSimpleTableAlignments(holder);

    // 5. Run Defuddle's Turndown+GFM engine
    var md = root.Defuddle.createMarkdownContent(serializeChildren(holder), url || '');

    // 6. Apply table alignments, heading ordinal unescaping, CJK spacing polish, and restore placeholders
    md = applyTableAlignmentsMd(md, tableAligns);
    md = transformOutsideCodeFences(md, function (chunk) {
      var s = chunk.replace(/^(#{1,6}[ \t]+\d+)\\\. /gm, '$1. ');
      s = polishCjkMarkdownSpacing(s);
      return s;
    });
    var keys = Object.keys(placeholders);
    for (var ki = 0; ki < keys.length; ki++) {
      var k = keys[ki];
      md = md.split(k).join(placeholders[k]);
    }
    return md.replace(/\n{3,}/g, '\n\n').trim();
  }

  // -------------------------------------------------------------------------
  // 3. First-Class Recursive DOM-to-Org Serializer
  // -------------------------------------------------------------------------

  function orgEscapeCodeBlock(code) {
    // Matches Emacs `org-escape-code-in-string': escape lines starting with * or #+
    return String(code || '').replace(/^([ \t]*)(,*(\*|#\+[A-Za-z_]+))/gm, '$1,$2');
  }

  function orgNeedsSpaceBefore(prev) {
    if (!prev) return false;
    var ch = prev.charAt(prev.length - 1);
    return !/[\s\-({'"]/.test(ch);
  }

  function orgNeedsSpaceAfter(next) {
    if (!next) return false;
    var ch = next.charAt(0);
    return !/[\s\-.,:!?;'")\]}]/.test(ch);
  }

  function orgWrapEmphasis(marker, text) {
    if (!text) return '';
    var lead = text.match(/^\s*/)[0];
    var trail = text.match(/\s*$/)[0];
    var inner = text.trim();
    if (!inner) return text;
    // Strip boundary sentinels from nested emphasis so *~code~* and /*bold*/
    // never get spaces inserted inside the outer Org emphasis markers.
    inner = inner.replace(/^\u0001+/, '').replace(/\u0002+$/, '');
    return lead + '\u0001' + marker + inner + marker + '\u0002' + trail;
  }

  function orgFormatCodeSpan(text) {
    var s = String(text || '').replace(/\r?\n/g, ' ').replace(/\s+/g, ' ').trim();
    if (!s) return '';
    if (s.indexOf('~') === -1) return '\u0001~' + s + '~\u0002';
    if (s.indexOf('=') === -1) return '\u0001=' + s + '=\u0002';
    return '\u0001~' + s.replace(/~/g, '～') + '~\u0002';
  }

  function orgResolveEmphasisBoundaries(str) {
    // Convert sentinel \u0001...\u0002 into proper Org spacing when adjacent to non-boundary chars (e.g. CJK)
    var out = '';
    for (var i = 0; i < str.length; i++) {
      var c = str.charAt(i);
      if (c === '\u0001') {
        if (orgNeedsSpaceBefore(out)) out += ' ';
      } else if (c === '\u0002') {
        var rest = '';
        for (var j = i + 1; j < str.length; j++) {
          var nc = str.charAt(j);
          if (nc !== '\u0001' && nc !== '\u0002') {
            rest = nc;
            break;
          }
        }
        if (rest && orgNeedsSpaceAfter(rest)) out += ' ';
      } else {
        out += c;
      }
    }
    return out;
  }

  function orgEscapeLinkDesc(s) {
    return String(s || '')
      .replace(/[\r\n]+/g, ' ')
      .replace(/\s+/g, ' ')
      .replace(/\[/g, '(')
      .replace(/\]/g, ')')
      .trim();
  }

  function orgEscapeLinkUrl(u) {
    return String(u || '').trim().replace(/\[/g, '%5B').replace(/\]/g, '%5D');
  }

  function extractMathLatex(el) {
    if (!el || !el.querySelector) return '';
    var ann = el.querySelector('annotation[encoding="application/x-tex"], annotation');
    if (ann && ann.textContent && ann.textContent.trim()) {
      return ann.textContent.trim();
    }
    var dl = el.getAttribute && (el.getAttribute('data-latex') || el.getAttribute('alttext'));
    if (dl && dl.trim()) return dl.trim();
    return (el.textContent || '').trim();
  }

  function isMathElement(el) {
    if (!el || el.nodeType !== 1) return false;
    var tn = el.tagName.toLowerCase();
    if (tn === 'math') return true;
    if (el.classList && (el.classList.contains('katex') ||
        el.classList.contains('mwe-math-element') ||
        el.classList.contains('math'))) {
      return true;
    }
    return false;
  }

  function isOnlyMathInP(el) {
    var p = el.parentNode;
    if (!p || p.tagName !== 'P') return false;
    for (var i = 0; i < p.childNodes.length; i++) {
      var ch = p.childNodes[i];
      if (ch === el) continue;
      if (ch.nodeType === 3 && !(ch.nodeValue || '').trim()) continue;
      return false;
    }
    return true;
  }

  function getLeadingCheckbox(li) {
    var cur = li;
    for (var d = 0; d < 2 && cur; d++) {
      var first = null;
      for (var i = 0; i < cur.childNodes.length; i++) {
        var ch = cur.childNodes[i];
        if (ch.nodeType === 3 && !(ch.nodeValue || '').trim()) continue;
        first = ch;
        break;
      }
      if (!first || first.nodeType !== 1) return null;
      if (first.tagName === 'INPUT') {
        return (first.getAttribute('type') || '').toLowerCase() === 'checkbox' ? first : null;
      }
      if (first.tagName !== 'P') return null;
      cur = first;
    }
    return null;
  }

  function formatOrgFootnoteId(raw) {
    return String(raw || '').toLowerCase().replace(/[^a-z0-9_-]/g, '_');
  }

  function htmlToOrg(cleanHtml, url, doc) {
    var ownerDoc = doc || (typeof document !== 'undefined' ? document : null);
    if (!cleanHtml || !String(cleanHtml).trim()) return '';
    var holder = parseHtmlFragment(ownerDoc, cleanHtml);
    promoteAriaTables(holder, holder.ownerDocument || ownerDoc, null);

    function inlineChildren(node, ctx) {
      var out = '';
      for (var i = 0; i < node.childNodes.length; i++) {
        out += renderInline(node.childNodes[i], ctx);
      }
      return out;
    }

    function renderInline(node, ctx) {
      if (!node) return '';
      if (node.nodeType === 3) {
        return (node.nodeValue || '').replace(/\r?\n/g, ' ').replace(/[ \t]+/g, ' ');
      }
      if (node.nodeType !== 1) return '';
      var tag = node.tagName.toLowerCase();
      if (tag === 'script' || tag === 'style' || tag === 'noscript' || tag === 'button') return '';
      if (tag === 'input') return '';
      if (tag === 'br') return ctx.inTable ? ' ' : '\n';
      if (tag === 'wbr') return '';

      if (isMathElement(node)) {
        var latex = extractMathLatex(node);
        if (!latex) return '';
        var isDisplay = !ctx.inTable && (node.getAttribute('display') === 'block' ||
          (node.classList && node.classList.contains('katex-display')) ||
          isOnlyMathInP(node));
        if (isDisplay) return '\n\\[\n' + latex + '\n\\]\n';
        return '\\(' + latex.replace(/\s*\n\s*/g, ' ') + '\\)';
      }

      if (tag === 'sup') {
        var id = node.getAttribute('id') || '';
        if (id.indexOf('fnref:') === 0) {
          var fid = id.slice('fnref:'.length);
          var fnLink = node.querySelector && node.querySelector('a[href^="#fn:"]');
          if (fnLink) {
            var hrefId = (fnLink.getAttribute('href') || '').slice('#fn:'.length);
            if (hrefId) fid = hrefId;
          }
          return '[fn:' + formatOrgFootnoteId(fid) + ']';
        }
        var supTxt = inlineChildren(node, ctx).trim();
        return supTxt ? '^{' + supTxt + '}' : '';
      }

      if (tag === 'sub') {
        var subTxt = inlineChildren(node, ctx).trim();
        return subTxt ? '_{' + subTxt + '}' : '';
      }

      if (tag === 'code' || tag === 'kbd' || tag === 'samp') {
        return orgFormatCodeSpan(node.textContent || '');
      }

      if (tag === 'strong' || tag === 'b' || tag === 'mark') {
        return orgWrapEmphasis('*', inlineChildren(node, ctx));
      }

      if (tag === 'em' || tag === 'i') {
        return orgWrapEmphasis('/', inlineChildren(node, ctx));
      }

      if (tag === 'del' || tag === 's' || tag === 'strike') {
        return orgWrapEmphasis('+', inlineChildren(node, ctx));
      }

      if (tag === 'u' || tag === 'ins') {
        return orgWrapEmphasis('_', inlineChildren(node, ctx));
      }

      if (tag === 'img') {
        var src = getBestImageSrc(node, url);
        if (!src) return (node.getAttribute('alt') || '').trim();
        return '[[' + orgEscapeLinkUrl(src) + ']]';
      }

      if (tag === 'a') {
        var rawHref = node.getAttribute('href') || '';
        if (rawHref.indexOf('#fnref') !== -1 || (node.classList && node.classList.contains('footnote-backref'))) {
          return '';
        }
        var href = resolveUrl(rawHref, url);
        var inner = orgResolveEmphasisBoundaries(inlineChildren(node, ctx)).trim();
        if (!href || href.charAt(0) === '#') return inner;
        var safeHref = orgEscapeLinkUrl(href);
        if (ctx.inTable) safeHref = safeHref.replace(/\|/g, '%7C');
        var desc = orgEscapeLinkDesc(inner);
        if (!desc) {
          var innerImg = node.querySelector && node.querySelector('img');
          if (innerImg) {
            var isrc = getBestImageSrc(innerImg, url);
            var ialt = orgEscapeLinkDesc(innerImg.getAttribute('alt') || '');
            return ialt ? '[[' + safeHref + '][' + ialt + ']]' : (isrc ? '[[' + orgEscapeLinkUrl(isrc) + ']]' : '[[' + safeHref + ']]');
          }
          return '';
        }
        if (desc === safeHref) return '[[' + safeHref + ']]';
        return '[[' + safeHref + '][' + desc + ']]';
      }

      return inlineChildren(node, ctx);
    }

    function finalizeInline(raw) {
      return orgResolveEmphasisBoundaries(raw)
        .replace(/[ \t]+\n/g, '\n')
        .replace(/\n[ \t]+/g, '\n')
        .replace(/[ \t]{2,}/g, ' ')
        .trim();
    }

    function renderOrgTable(tbl) {
      // ArXiv / Wikipedia equation tables -> display math
      if (tbl.classList && (tbl.classList.contains('ltx_equation') ||
          tbl.classList.contains('ltx_eqn_table') || tbl.classList.contains('numblk'))) {
        var maths = tbl.querySelectorAll('math');
        var eqs = [];
        for (var m = 0; m < maths.length; m++) {
          var lx = extractMathLatex(maths[m]);
          if (lx) eqs.push('\\[\n' + lx + '\n\\]');
        }
        return eqs.join('\n\n');
      }

      var hasNested = Array.from(tbl.querySelectorAll('table')).some(function (t) { return t !== tbl; });
      var rowsObj = getDirectTableRows(tbl);
      if (!rowsObj.all.length) return '';

      // Detect single-column or nested-table layout wrappers and unwrap them
      var maxRawCells = 0;
      var totalRawCells = 0;
      for (var rc = 0; rc < rowsObj.all.length; rc++) {
        var cList = getDirectRowCells(rowsObj.all[rc]);
        totalRawCells += cList.length;
        if (cList.length > maxRawCells) maxRawCells = cList.length;
      }
      if (hasNested || (maxRawCells <= 1 && totalRawCells <= rowsObj.all.length)) {
        var unwrapped = [];
        for (var ur = 0; ur < rowsObj.all.length; ur++) {
          var uCells = getDirectRowCells(rowsObj.all[ur]);
          for (var uc = 0; uc < uCells.length; uc++) {
            var part = renderBlocks(uCells[uc], { depth: 0 });
            if (part) unwrapped.push(part);
          }
        }
        return unwrapped.join('\n\n');
      }

      // Caption
      var capEl = null;
      for (var ci = 0; ci < tbl.children.length; ci++) {
        if (tbl.children[ci].tagName === 'CAPTION') {
          capEl = tbl.children[ci];
          break;
        }
      }
      var caption = capEl ? finalizeInline(inlineChildren(capEl, { inTable: true })).replace(/\s+/g, ' ') : '';

      // Determine header row count
      var headerRows = rowsObj.thead.length;
      if (headerRows === 0 && rowsObj.all.length > 0) {
        var firstCells = getDirectRowCells(rowsObj.all[0]);
        if (firstCells.length > 0 && firstCells.every(function (c) { return c.tagName === 'TH'; })) {
          headerRows = 1;
        }
      }

      // Build 2D occupancy grid handling colspan and rowspan cleanly
      var grid = [];
      var occupied = [];
      for (var rIdx = 0; rIdx < rowsObj.all.length; rIdx++) {
        if (!grid[rIdx]) grid[rIdx] = [];
        if (!occupied[rIdx]) occupied[rIdx] = [];
        var cells = getDirectRowCells(rowsObj.all[rIdx]);
        var col = 0;
        for (var cIdx = 0; cIdx < cells.length; cIdx++) {
          while (occupied[rIdx][col]) col++;
          var cell = cells[cIdx];
          var cs = parseInt(cell.getAttribute('colspan'), 10);
          if (!cs || cs < 1) cs = 1;
          if (cs > 64) cs = 64;
          var rs = parseInt(cell.getAttribute('rowspan'), 10);
          if (!rs || rs < 1) rs = 1;
          if (rs > 256) rs = 256;

          var cellTxt = finalizeInline(inlineChildren(cell, { inTable: true }))
            .replace(/\s*\n+\s*/g, ' ')
            .replace(/\s+/g, ' ')
            .replace(/\|/g, '\\vert{}')
            .trim();

          grid[rIdx][col] = cellTxt;
          for (var dr = 0; dr < rs; dr++) {
            var rr = rIdx + dr;
            if (!grid[rr]) grid[rr] = [];
            if (!occupied[rr]) occupied[rr] = [];
            for (var dc = 0; dc < cs; dc++) {
              occupied[rr][col + dc] = true;
              if (dr !== 0 || dc !== 0) {
                grid[rr][col + dc] = '';
              }
            }
          }
          col += cs;
        }
      }

      // Trim any trailing completely empty rows created by out-of-bounds rowspan
      while (grid.length > rowsObj.all.length) grid.pop();
      var maxCols = 0;
      for (var g = 0; g < grid.length; g++) {
        if (grid[g].length > maxCols) maxCols = grid[g].length;
      }
      if (maxCols === 0) return '';

      var lines = [];
      if (caption) lines.push('#+CAPTION: ' + caption);
      var hline = '|' + Array(maxCols).fill('---').join('+') + '|';
      for (var ro = 0; ro < grid.length; ro++) {
        var row = [];
        for (var co = 0; co < maxCols; co++) {
          row.push(grid[ro][co] || '');
        }
        lines.push('| ' + row.join(' | ') + ' |');
        if (headerRows > 0 && ro === headerRows - 1 && ro < grid.length - 1) {
          lines.push(hline);
        }
      }
      return lines.join('\n');
    }

    function indentMultiline(text, pad) {
      return text.split('\n').map(function (ln) {
        return ln.length > 0 ? pad + ln : '';
      }).join('\n');
    }

    function renderOrgList(listEl, depth) {
      // Footnotes section special case
      if (listEl.tagName === 'OL' && listEl.parentElement &&
          listEl.parentElement.getAttribute('id') === 'footnotes') {
        var fnLines = [];
        var fnItems = listEl.children || [];
        for (var fi = 0; fi < fnItems.length; fi++) {
          var fli = fnItems[fi];
          if (fli.tagName !== 'LI') continue;
          var rawId = fli.getAttribute('id') || String(fi + 1);
          var fid = rawId.indexOf('fn:') === 0 ? rawId.slice(3) : rawId;
          var body = renderBlocks(fli, { depth: 0 }).replace(/\s*↩︎?$/g, '').trim();
          if (body) fnLines.push('[fn:' + formatOrgFootnoteId(fid) + '] ' + body.replace(/\n+/g, ' '));
        }
        return fnLines.join('\n\n');
      }

      var isOl = listEl.tagName === 'OL';
      var startAttr = isOl ? parseInt(listEl.getAttribute('start'), 10) : 1;
      var startNum = (isOl && !isNaN(startAttr)) ? startAttr : 1;
      var pad = '  '.repeat(depth);
      var outLines = [];
      var items = listEl.children || [];
      var itemIdx = 0;

      for (var i = 0; i < items.length; i++) {
        var li = items[i];
        if (li.tagName !== 'LI') continue;
        var num = startNum + itemIdx;
        var marker = isOl
          ? (itemIdx === 0 && startNum !== 1 ? num + '. [@' + num + '] ' : num + '. ')
          : '- ';
        itemIdx++;

        var cb = getLeadingCheckbox(li);
        var cbMark = cb ? (cb.hasAttribute('checked') ? '[X] ' : '[ ] ') : '';

        // Separate first inline line from nested lists and subsequent block elements
        var inlineParts = [];
        var subBlocks = [];
        for (var j = 0; j < li.childNodes.length; j++) {
          var ch = li.childNodes[j];
          if (ch.nodeType === 1) {
            var ctag = ch.tagName.toLowerCase();
            if (ctag === 'ul' || ctag === 'ol') {
              var subList = renderOrgList(ch, depth + 1);
              if (subList) subBlocks.push({ isList: true, text: subList });
              continue;
            }
            if (ctag === 'pre' || ctag === 'blockquote' || ctag === 'table' ||
                ctag === 'dl' || ctag === 'details' || ctag === 'figure' ||
                (ctag === 'div' && ch.classList && ch.classList.contains('callout'))) {
              var sb = renderBlock(ch, { depth: depth + 1 });
              if (sb) subBlocks.push({ isList: false, text: sb });
              continue;
            }
            if (ctag === 'p') {
              var pTxt = finalizeInline(inlineChildren(ch, { inTable: false }));
              if (!inlineParts.length && !subBlocks.length) {
                if (pTxt) inlineParts.push(pTxt);
              } else if (pTxt) {
                subBlocks.push({ isList: false, text: pTxt });
              }
              continue;
            }
          }
          var inl = renderInline(ch, { inTable: false });
          if (inl) inlineParts.push(inl);
        }

        var headTxt = finalizeInline(inlineParts.join(''));
        var contPad = pad + '  ';
        if (headTxt) {
          var headLines = headTxt.split('\n');
          outLines.push(pad + marker + cbMark + headLines[0]);
          for (var hl = 1; hl < headLines.length; hl++) {
            outLines.push(contPad + headLines[hl]);
          }
        } else if (subBlocks.length) {
          outLines.push(pad + marker + cbMark);
        }

        for (var bi = 0; bi < subBlocks.length; bi++) {
          var blk = subBlocks[bi];
          if (blk.isList) {
            outLines.push(blk.text);
          } else {
            outLines.push(indentMultiline(blk.text, contPad));
          }
        }
      }
      return outLines.join('\n');
    }

    function renderOrgDl(dl, depth) {
      var pad = '  '.repeat(depth);
      var contPad = pad + '  ';
      var out = [];
      var children = dl.children || [];
      var curTerm = null;
      var curDefs = [];

      function flushPair() {
        if (curTerm === null && !curDefs.length) return;
        var term = curTerm || '';
        if (!curDefs.length) {
          if (term) out.push(pad + '- ' + term);
        } else {
          var firstDef = curDefs[0];
          var firstLines = firstDef.split('\n');
          out.push(pad + '- ' + term + ' :: ' + firstLines[0]);
          for (var k = 1; k < firstLines.length; k++) {
            out.push(firstLines[k].length ? contPad + firstLines[k] : '');
          }
          for (var d = 1; d < curDefs.length; d++) {
            out.push('');
            out.push(indentMultiline(curDefs[d], contPad));
          }
        }
        curTerm = null;
        curDefs = [];
      }

      for (var i = 0; i < children.length; i++) {
        var ch = children[i];
        if (ch.tagName === 'DT') {
          if (curTerm !== null) flushPair();
          curTerm = finalizeInline(inlineChildren(ch, { inTable: false })).replace(/\s*\n+\s*/g, ' ');
        } else if (ch.tagName === 'DD') {
          var def = renderBlocks(ch, { depth: 0 });
          if (def) curDefs.push(def);
        }
      }
      flushPair();
      return out.join('\n');
    }

    function renderOrgFigure(fig) {
      if (fig.querySelector('figure')) {
        return renderBlocks(fig, { depth: 0 });
      }
      var imgs = fig.querySelectorAll('img');
      if (!imgs.length) return renderBlocks(fig, { depth: 0 });
      var nonCaptionPs = Array.from(fig.querySelectorAll('p')).some(function (p) {
        return !(p.closest && p.closest('figcaption'));
      });
      if (nonCaptionPs) return renderBlocks(fig, { depth: 0 });

      var capEl = fig.querySelector('figcaption');
      var cap = capEl ? finalizeInline(inlineChildren(capEl, { inTable: false })).replace(/\s*\n+\s*/g, ' ') : '';
      var lines = [];
      for (var i = 0; i < imgs.length; i++) {
        var src = getBestImageSrc(imgs[i], url);
        if (!src) continue;
        var alt = (imgs[i].getAttribute('alt') || '').replace(/\s+/g, ' ').trim();
        var useCap = (i === 0 ? cap : '') || alt;
        if (useCap) lines.push('#+CAPTION: ' + useCap);
        lines.push('[[' + orgEscapeLinkUrl(src) + ']]');
      }
      return lines.join('\n');
    }

    function renderBlock(node, ctx) {
      if (!node || node.nodeType !== 1) return '';
      var tag = node.tagName.toLowerCase();
      if (tag === 'script' || tag === 'style' || tag === 'noscript' || tag === 'button') return '';

      if (/^h[1-6]$/.test(tag)) {
        var lvl = parseInt(tag.charAt(1), 10);
        // Clipped entry root is `* [[url][title]]`, so h1/h2 -> **, h3 -> ***, ...
        var stars = '*'.repeat(Math.max(2, lvl === 1 ? 2 : lvl));
        var hTxt = finalizeInline(inlineChildren(node, { inTable: false })).replace(/\s*\n+\s*/g, ' ');
        return hTxt ? stars + ' ' + hTxt : '';
      }

      if (tag === 'hr') return '-----';

      if (tag === 'pre') {
        var codeEl = node.querySelector('code') || node;
        var rawCode = trimCode(codeEl.textContent || '');
        if (!rawCode) return '';
        var lang = cleanLang(
          codeEl.getAttribute('data-lang') ||
          codeEl.getAttribute('data-language') ||
          ((codeEl.getAttribute('class') || '').match(/language-([A-Za-z0-9_+.#-]+)/) || [])[1] ||
          node.getAttribute('data-language') || ''
        );
        var hdr = lang ? '#+begin_src ' + lang : '#+begin_src';
        return hdr + '\n' + orgEscapeCodeBlock(rawCode) + '\n#+end_src';
      }

      if (tag === 'table') {
        return renderOrgTable(node);
      }

      if (tag === 'ul' || tag === 'ol') {
        return renderOrgList(node, ctx.depth || 0);
      }

      if (tag === 'dl') {
        return renderOrgDl(node, ctx.depth || 0);
      }

      if (tag === 'figure') {
        return renderOrgFigure(node);
      }

      if (tag === 'blockquote') {
        var qBody = renderBlocks(node, { depth: 0, inQuote: true });
        if (!qBody) return '';
        if (ctx.inQuote) {
          return qBody.split('\n').map(function (ln) { return ln ? '> ' + ln : '>'; }).join('\n');
        }
        return '#+begin_quote\n' + qBody + '\n#+end_quote';
      }

      if (tag === 'div' && node.classList && node.classList.contains('callout')) {
        var cType = (node.getAttribute('data-callout') || 'note').toUpperCase();
        var titleInner = node.querySelector('.callout-title-inner');
        var cTitle = titleInner ? (titleInner.textContent || '').trim() : cType;
        var contentEl = node.querySelector('.callout-content');
        var cBody = '';
        if (contentEl) {
          cBody = renderBlocks(contentEl, { depth: 0, inQuote: true });
        } else {
          var cloneC = node.cloneNode(true);
          var tDiv = cloneC.querySelector('.callout-title');
          if (tDiv && tDiv.parentNode) tDiv.parentNode.removeChild(tDiv);
          cBody = renderBlocks(cloneC, { depth: 0, inQuote: true });
        }
        var headerLine = cTitle ? '*' + cTitle + '*' : '';
        var inner = [headerLine, cBody].filter(Boolean).join('\n\n');
        if (!inner) return '';
        return ctx.inQuote ? inner : '#+begin_quote\n' + inner + '\n#+end_quote';
      }

      if (tag === 'details') {
        var sumEl = null;
        for (var si = 0; si < node.children.length; si++) {
          if (node.children[si].tagName === 'SUMMARY') {
            sumEl = node.children[si];
            break;
          }
        }
        var sumTxt = sumEl ? finalizeInline(inlineChildren(sumEl, { inTable: false })) : 'Details';
        var cloneD = node.cloneNode(true);
        for (var dj = 0; dj < cloneD.children.length; dj++) {
          if (cloneD.children[dj].tagName === 'SUMMARY') {
            cloneD.removeChild(cloneD.children[dj]);
            break;
          }
        }
        var dBody = renderBlocks(cloneD, { depth: 0, inQuote: true });
        var parts = [sumTxt ? '*' + sumTxt + '*' : '', dBody].filter(Boolean).join('\n\n');
        if (!parts) return '';
        return ctx.inQuote ? parts : '#+begin_quote\n' + parts + '\n#+end_quote';
      }

      if (tag === 'img') {
        var isrc = getBestImageSrc(node, url);
        if (!isrc) return '';
        var alt = (node.getAttribute('alt') || '').replace(/\s+/g, ' ').trim();
        return (alt ? '#+CAPTION: ' + alt + '\n' : '') + '[[' + orgEscapeLinkUrl(isrc) + ']]';
      }

      if (isMathElement(node)) {
        var ml = extractMathLatex(node);
        if (!ml) return '';
        return '\\[\n' + ml + '\n\\]';
      }

      if (tag === 'p') {
        // Standalone image inside <p> gets #+CAPTION:
        var elemChildren = Array.from(node.children || []);
        if (elemChildren.length === 1 && elemChildren[0].tagName === 'IMG') {
          var onlyText = Array.from(node.childNodes).every(function (cn) {
            return cn === elemChildren[0] || (cn.nodeType === 3 && !(cn.nodeValue || '').trim());
          });
          if (onlyText) return renderBlock(elemChildren[0], ctx);
        }
        return finalizeInline(inlineChildren(node, { inTable: false }));
      }

      // Generic container (article, section, div, main, span-wrapped blocks)
      return renderBlocks(node, ctx);
    }

    function renderBlocks(container, ctx) {
      var blocks = [];
      var inlineBuf = [];

      function flushInline() {
        if (!inlineBuf.length) return;
        var txt = finalizeInline(inlineBuf.join(''));
        if (txt) blocks.push(txt);
        inlineBuf = [];
      }

      for (var i = 0; i < container.childNodes.length; i++) {
        var ch = container.childNodes[i];
        if (ch.nodeType === 1 && isBlockOrContainsBlock(ch)) {
          flushInline();
          var b = renderBlock(ch, ctx);
          if (b) blocks.push(b);
        } else {
          inlineBuf.push(renderInline(ch, { inTable: false }));
        }
      }
      flushInline();
      return blocks.join('\n\n');
    }

    var org = renderBlocks(holder, { depth: 0 });
    return org.replace(/\n{3,}/g, '\n\n').trim();
  }

  // -------------------------------------------------------------------------
  // 4. Structured Reader Blocks (for `C-u R' Emacs Native Reader Buffer)
  // -------------------------------------------------------------------------

  function collectHttpLinks(el, baseUrl) {
    var links = [];
    if (!el || !el.querySelectorAll) return links;
    var as = el.querySelectorAll('a[href]');
    for (var i = 0; i < as.length; i++) {
      var href = resolveUrl(as[i].getAttribute('href'), baseUrl);
      var lt = (as[i].textContent || '').replace(/\s+/g, ' ').trim();
      if (href && /^https?:/i.test(href) && lt) {
        links.push({ text: lt, href: href });
      }
    }
    return links;
  }

  function extractReaderBlocks(cleanHtml, url, doc) {
    var ownerDoc = doc || (typeof document !== 'undefined' ? document : null);
    if (!cleanHtml || !String(cleanHtml).trim()) return [];
    var holder = parseHtmlFragment(ownerDoc, cleanHtml);
    var blocks = [];

    function cleanInlineText(el) {
      return (el.textContent || '').replace(/\r?\n/g, ' ').replace(/\s+/g, ' ').trim();
    }

    function walkTable(tbl) {
      var hasNested = Array.from(tbl.querySelectorAll('table')).some(function (t) { return t !== tbl; });
      var rowsObj = getDirectTableRows(tbl);
      if (!rowsObj.all.length) return;
      if (hasNested) {
        for (var r = 0; r < rowsObj.all.length; r++) {
          var cs = getDirectRowCells(rowsObj.all[r]);
          for (var c = 0; c < cs.length; c++) walkChildren(cs[c], 0);
        }
        return;
      }
      var capEl = null;
      for (var ci = 0; ci < tbl.children.length; ci++) {
        if (tbl.children[ci].tagName === 'CAPTION') { capEl = tbl.children[ci]; break; }
      }
      var headerCount = rowsObj.thead.length;
      if (headerCount === 0 && rowsObj.all.length > 0) {
        var fcs = getDirectRowCells(rowsObj.all[0]);
        if (fcs.length > 0 && fcs.every(function (c) { return c.tagName === 'TH'; })) headerCount = 1;
      }
      var grid = [];
      var occ = [];
      for (var ri = 0; ri < rowsObj.all.length; ri++) {
        if (!grid[ri]) grid[ri] = [];
        if (!occ[ri]) occ[ri] = [];
        var cells = getDirectRowCells(rowsObj.all[ri]);
        var col = 0;
        for (var j = 0; j < cells.length; j++) {
          while (occ[ri][col]) col++;
          var spanC = Math.min(64, Math.max(1, parseInt(cells[j].getAttribute('colspan'), 10) || 1));
          var spanR = Math.min(256, Math.max(1, parseInt(cells[j].getAttribute('rowspan'), 10) || 1));
          grid[ri][col] = cleanInlineText(cells[j]);
          for (var dr = 0; dr < spanR; dr++) {
            if (!grid[ri + dr]) grid[ri + dr] = [];
            if (!occ[ri + dr]) occ[ri + dr] = [];
            for (var dc = 0; dc < spanC; dc++) {
              occ[ri + dr][col + dc] = true;
              if (dr || dc) grid[ri + dr][col + dc] = '';
            }
          }
          col += spanC;
        }
      }
      while (grid.length > rowsObj.all.length) grid.pop();
      var maxCols = grid.reduce(function (m, row) { return Math.max(m, row.length); }, 0);
      if (!maxCols) return;
      var normRows = grid.map(function (row) {
        var out = [];
        for (var k = 0; k < maxCols; k++) out.push(row[k] || '');
        return out;
      });
      blocks.push({
        tag: 'table',
        caption: capEl ? cleanInlineText(capEl) : '',
        headerCount: headerCount,
        rows: normRows,
        text: normRows.map(function (r) { return r.join(' | '); }).join('\n'),
        links: collectHttpLinks(tbl, url)
      });
    }

    function walkList(listEl, depth) {
      var isFn = listEl.tagName === 'OL' && listEl.parentElement &&
        listEl.parentElement.getAttribute('id') === 'footnotes';
      var isOl = listEl.tagName === 'OL';
      var startNum = isOl ? (parseInt(listEl.getAttribute('start'), 10) || 1) : 1;
      var children = listEl.children || [];
      var idx = 0;
      for (var i = 0; i < children.length; i++) {
        var li = children[i];
        if (li.tagName !== 'LI') continue;
        var marker = isFn
          ? '[' + ((li.getAttribute('id') || String(idx + 1)).replace(/^fn:/, '')) + ']'
          : (isOl ? (startNum + idx) + '.' : '•');
        idx++;
        var cb = getLeadingCheckbox(li);
        var checkbox = cb ? (cb.hasAttribute('checked') ? '[x]' : '[ ]') : '';
        var nestedLists = [];
        var subCode = [];
        var cloneLi = li.cloneNode(true);
        Array.from(cloneLi.querySelectorAll('.footnote-backref, a[href*="#fnref"]')).forEach(function (a) {
          a.remove();
        });
        Array.from(cloneLi.children || []).forEach(function (ch) {
          if (ch.tagName === 'UL' || ch.tagName === 'OL' || ch.tagName === 'PRE' || ch.tagName === 'TABLE') {
            ch.remove();
          }
        });
        Array.from(li.children || []).forEach(function (ch) {
          if (ch.tagName === 'UL' || ch.tagName === 'OL') nestedLists.push(ch);
          else if (ch.tagName === 'PRE' || ch.tagName === 'TABLE') subCode.push(ch);
        });
        var t = cleanInlineText(cloneLi).replace(/\s*↩︎?$/g, '').trim();
        if (t) {
          blocks.push({
            tag: 'li',
            depth: depth,
            marker: marker,
            checkbox: checkbox,
            text: t,
            links: collectHttpLinks(cloneLi, url)
          });
        }
        for (var sc = 0; sc < subCode.length; sc++) walkElement(subCode[sc], depth + 1);
        for (var nl = 0; nl < nestedLists.length; nl++) walkList(nestedLists[nl], depth + 1);
      }
    }

    function walkElement(el, depth) {
      if (!el || el.nodeType !== 1) return;
      var tag = el.tagName.toLowerCase();
      if (tag === 'script' || tag === 'style' || tag === 'noscript' || tag === 'button') return;

      if (/^h[1-6]$/.test(tag)) {
        var ht = cleanInlineText(el);
        if (ht) blocks.push({ tag: tag, text: ht, links: collectHttpLinks(el, url) });
        return;
      }
      if (tag === 'hr') {
        blocks.push({ tag: 'hr', text: '---', links: [] });
        return;
      }
      if (tag === 'pre') {
        var codeEl = el.querySelector('code') || el;
        var ct = trimCode(codeEl.textContent || '');
        if (ct) {
          var lang = cleanLang(
            codeEl.getAttribute('data-lang') ||
            codeEl.getAttribute('data-language') ||
            ((codeEl.getAttribute('class') || '').match(/language-([A-Za-z0-9_+.#-]+)/) || [])[1] || ''
          );
          var blk = { tag: 'pre', text: ct, links: [] };
          if (lang) blk.lang = lang;
          blocks.push(blk);
        }
        return;
      }
      if (tag === 'table') {
        walkTable(el);
        return;
      }
      if (tag === 'ul' || tag === 'ol') {
        walkList(el, depth);
        return;
      }
      if (tag === 'dl') {
        Array.from(el.children || []).forEach(function (ch) {
          if (ch.tagName === 'DT' || ch.tagName === 'DD') {
            var dt = cleanInlineText(ch);
            if (dt) blocks.push({ tag: ch.tagName.toLowerCase(), text: dt, links: collectHttpLinks(ch, url) });
          }
        });
        return;
      }
      if (tag === 'div' && el.classList && el.classList.contains('callout')) {
        var cType = el.getAttribute('data-callout') || 'note';
        var tEl = el.querySelector('.callout-title-inner');
        var title = tEl ? cleanInlineText(tEl) : cType.toUpperCase();
        var bodyEl = el.querySelector('.callout-content');
        var bTxt = '';
        if (bodyEl) {
          bTxt = cleanInlineText(bodyEl);
        } else {
          var cl = el.cloneNode(true);
          var td = cl.querySelector('.callout-title');
          if (td) td.remove();
          bTxt = cleanInlineText(cl);
        }
        if (title || bTxt) {
          blocks.push({ tag: 'callout', calloutType: cType, title: title, text: bTxt, links: collectHttpLinks(el, url) });
        }
        return;
      }
      if (tag === 'blockquote') {
        var qt = cleanInlineText(el);
        if (qt) blocks.push({ tag: 'blockquote', text: qt, links: collectHttpLinks(el, url) });
        return;
      }
      if (tag === 'figure') {
        var img = el.querySelector('img');
        var cap = el.querySelector('figcaption');
        if (img) {
          var src = getBestImageSrc(img, url);
          var capTxt = cap ? cleanInlineText(cap) : (img.getAttribute('alt') || '').trim();
          if (src) {
            blocks.push({ tag: 'img', src: src, alt: capTxt, text: capTxt || src, links: [{ text: capTxt || 'Image', href: src }] });
            return;
          }
        }
        walkChildren(el, depth);
        return;
      }
      if (tag === 'img') {
        var isrc = getBestImageSrc(el, url);
        var ialt = (el.getAttribute('alt') || '').trim();
        if (isrc) blocks.push({ tag: 'img', src: isrc, alt: ialt, text: ialt || isrc, links: [{ text: ialt || 'Image', href: isrc }] });
        return;
      }
      if (tag === 'p') {
        var pImgs = el.querySelectorAll('img');
        var pt = cleanInlineText(el);
        if (pt) {
          blocks.push({ tag: 'p', text: pt, links: collectHttpLinks(el, url) });
        } else if (pImgs.length === 1) {
          walkElement(pImgs[0], depth);
        }
        return;
      }
      walkChildren(el, depth);
    }

    function walkChildren(container, depth) {
      var textBuf = '';
      function flushText() {
        var s = textBuf.replace(/\s+/g, ' ').trim();
        if (s) blocks.push({ tag: 'p', text: s, links: [] });
        textBuf = '';
      }
      for (var i = 0; i < container.childNodes.length; i++) {
        var ch = container.childNodes[i];
        if (ch.nodeType === 1) {
          if (isBlockOrContainsBlock(ch) || ch.tagName === 'IMG') {
            flushText();
            walkElement(ch, depth);
          } else {
            textBuf += ' ' + (ch.textContent || '');
          }
        } else if (ch.nodeType === 3) {
          textBuf += ch.nodeValue || '';
        }
      }
      flushText();
    }

    walkChildren(holder, 0);
    return blocks;
  }

  // -------------------------------------------------------------------------
  // 5. Rich DOM Selection Extraction
  // -------------------------------------------------------------------------

  function resolveRelativeUrlsInTree(rootEl, baseUrl) {
    if (!rootEl || !baseUrl || !rootEl.querySelectorAll) return;
    var as = rootEl.querySelectorAll('a[href]');
    for (var i = 0; i < as.length; i++) {
      var h = resolveUrl(as[i].getAttribute('href'), baseUrl);
      if (h) as[i].setAttribute('href', h);
    }
    var imgs = rootEl.querySelectorAll('img');
    for (var j = 0; j < imgs.length; j++) {
      var s = getBestImageSrc(imgs[j], baseUrl);
      if (s) {
        imgs[j].setAttribute('src', s);
        imgs[j].removeAttribute('srcset');
      }
    }
  }

  function extractSelectionHtml(doc, url) {
    if (typeof window === 'undefined' || !window.getSelection) return null;
    var bridge = window.__egfxBridge;
    var sel = window.getSelection();
    var bridgeRange = bridge && typeof bridge.selectedRange === 'function' ? bridge.selectedRange() : null;
    var bridgeText = bridge && typeof bridge.selectedText === 'function' ? String(bridge.selectedText() || '').trim() : '';
    var plain = (sel ? sel.toString().trim() : '') || bridgeText;
    if (!plain) return null;

    var container = doc.createElement('div');
    var firstAncestor = null;
    if (bridgeRange) {
      var bca = bridgeRange.commonAncestorContainer;
      firstAncestor = bca && bca.nodeType === 1 ? bca : (bca && bca.parentElement);
      container.appendChild(bridgeRange.cloneContents());
    } else if (sel && sel.rangeCount > 0) {
      for (var i = 0; i < sel.rangeCount; i++) {
        var range = sel.getRangeAt(i);
        if (!firstAncestor) {
          var ca = range.commonAncestorContainer;
          firstAncestor = ca && ca.nodeType === 1 ? ca : (ca && ca.parentElement);
        }
        container.appendChild(range.cloneContents());
      }
    }
    if (!container.textContent.trim()) {
      var lines = plain.split(/\n+/);
      for (var li = 0; li < lines.length; li++) {
        var p = doc.createElement('p');
        p.textContent = lines[li];
        container.appendChild(p);
      }
    }

    // Remove noise nodes inside cloned selection
    var junk = container.querySelectorAll('script, style, noscript, button, [id^="__egfx_"]');
    for (var ji = 0; ji < junk.length; ji++) {
      if (junk[ji].parentNode) junk[ji].parentNode.removeChild(junk[ji]);
    }

    // Reconstruct semantic wrapper when selection starts inside a structured element
    if (firstAncestor && firstAncestor.closest) {
      var preAnc = firstAncestor.closest('pre, .CodeMirror-code, .cm-content');
      if (preAnc && !container.querySelector('pre')) {
        var lang = detectCodeLang(preAnc);
        var pre = doc.createElement('pre');
        var code = doc.createElement('code');
        if (lang) {
          code.setAttribute('data-lang', lang);
          code.setAttribute('class', 'language-' + lang);
        }
        code.textContent = trimCode(plain);
        pre.appendChild(code);
        container.innerHTML = '';
        container.appendChild(pre);
      } else if (firstAncestor.closest('table') && !container.querySelector('table')) {
        var hasCells = !!container.querySelector('td, th, tr');
        if (hasCells) {
          var tbl = doc.createElement('table');
          if (container.querySelector('tr')) {
            while (container.firstChild) tbl.appendChild(container.firstChild);
          } else {
            var tr = doc.createElement('tr');
            while (container.firstChild) tr.appendChild(container.firstChild);
            tbl.appendChild(tr);
          }
          container.innerHTML = '';
          container.appendChild(tbl);
        }
      } else if (firstAncestor.closest('ul, ol') && !container.querySelector('ul, ol') && container.querySelector('li')) {
        var listAnc = firstAncestor.closest('ul, ol');
        var listWrap = doc.createElement(listAnc.tagName.toLowerCase());
        while (container.firstChild) listWrap.appendChild(container.firstChild);
        container.innerHTML = '';
        container.appendChild(listWrap);
      } else if (firstAncestor.closest('blockquote') && !container.querySelector('blockquote')) {
        var bq = doc.createElement('blockquote');
        while (container.firstChild) bq.appendChild(container.firstChild);
        container.innerHTML = '';
        container.appendChild(bq);
      }
    }

    // Normalize any inline <pre> elements inside the selected range
    var selPres = Array.from(container.querySelectorAll('pre'));
    for (var pi = 0; pi < selPres.length; pi++) {
      var sp = selPres[pi];
      if (!sp.querySelector('code')) {
        var cLang = detectCodeLang(sp);
        var cEl = doc.createElement('code');
        if (cLang) {
          cEl.setAttribute('data-lang', cLang);
          cEl.setAttribute('class', 'language-' + cLang);
        }
        cEl.textContent = trimCode(sp.textContent || '');
        sp.innerHTML = '';
        sp.appendChild(cEl);
      }
    }

    resolveRelativeUrlsInTree(container, url);
    return { html: serializeChildren(container), plain: plain };
  }

  // -------------------------------------------------------------------------
  // 6. Core Extraction, Metadata Denoising & In-Page Reader Overlay
  // -------------------------------------------------------------------------

  var MONTH_MAP = {
    jan: 1, january: 1, feb: 2, february: 2, mar: 3, march: 3,
    apr: 4, april: 4, may: 5, jun: 6, june: 6, jul: 7, july: 7,
    aug: 8, august: 8, sep: 9, sept: 9, september: 9,
    oct: 10, october: 10, nov: 11, november: 11, dec: 12, december: 12
  };

  var DATE_MODIFIED_BEFORE_RE = /(?:last\s+updated|updated|modified|revised|edited|更新(?:于|时间|日期)?|最后更新|修改(?:于|时间|日期)?|修订(?:于|时间|日期)?)\s*(?:on|at)?\s*[:：·\-]?\s*$/i;
  var DATE_EFFECTIVE_BEFORE_RE = /(?:effective(?:\s+date)?|takes?\s+effect(?:\s+on)?|生效(?:日期|时间)?|施行(?:日期|时间)?|自)\s*[:：·\-]?\s*$/i;
  var DATE_EFFECTIVE_AFTER_RE = /^\s*(?:起?\s*(?:施行|生效|执行)|effective\b)/i;
  var DATE_PUBLISHED_BEFORE_RE = /(?:published|posted|released|issued|promulgated|发布(?:于|时间|日期)?|发表(?:于|时间|日期)?|公布(?:于|时间|日期)?|成文(?:日期|时间)?|印发(?:日期|时间)?)\s*(?:on|at)?\s*[:：·\-]?\s*$/i;
  var DATE_PUBLISHED_AFTER_RE = /^\s*(?:发布|发表|公布|印发|成文)/;
  var INLINE_DATE_SCAN_RE = /(?<!\d)(19\d{2}|20\d{2})\s*[-/.年]\s*(1[0-2]|0?[1-9])\s*[-/.月]\s*(3[01]|[12]\d|0?[1-9])(?:\s*日|(?=\D|$))|\b(Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|Jul(?:y)?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\.?\s+(3[01]|[12]\d|0?[1-9]),?\s+(19\d{2}|20\d{2})\b|\b(3[01]|[12]\d|0?[1-9])\s+(Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|Jul(?:y)?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\.?,?\s+(19\d{2}|20\d{2})\b/gi;

  function formatIsoDay(y, m, d) {
    var yi = parseInt(y, 10), mi = parseInt(m, 10), di = parseInt(d, 10);
    if (isNaN(yi) || isNaN(mi) || isNaN(di) || yi < 1970 || yi > 2099 || mi < 1 || mi > 12 || di < 1 || di > 31) {
      return '';
    }
    return String(yi) + '-' + (mi < 10 ? '0' + mi : String(mi)) + '-' + (di < 10 ? '0' + di : String(di));
  }

  function normalizeDateValue(raw) {
    var s = String(raw || '').trim();
    if (!s) return '';
    if (/^\d{10}$/.test(s)) {
      var sec = parseInt(s, 10);
      if (sec > 946684800 && sec < 4102444800) {
        return new Date(sec * 1000 + 8 * 3600000).toISOString().slice(0, 10);
      }
    }
    var iso = s.match(/(?:^|\D)(19\d{2}|20\d{2})\s*[-/.年]\s*(1[0-2]|0?[1-9])\s*[-/.月]\s*(3[01]|[12]\d|0?[1-9])(?:\s*日|\D|$)/);
    if (iso) return formatIsoDay(iso[1], iso[2], iso[3]);
    var mdy = s.match(/\b(Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|Jul(?:y)?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\.?\s+(3[01]|[12]\d|0?[1-9]),?\s+(19\d{2}|20\d{2})\b/i);
    if (mdy) return formatIsoDay(mdy[3], MONTH_MAP[mdy[1].toLowerCase().replace(/\.$/, '')], mdy[2]);
    var dmy = s.match(/\b(3[01]|[12]\d|0?[1-9])\s+(Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|Jul(?:y)?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\.?,?\s+(19\d{2}|20\d{2})\b/i);
    if (dmy) return formatIsoDay(dmy[3], MONTH_MAP[dmy[2].toLowerCase().replace(/\.$/, '')], dmy[1]);
    return '';
  }

  function isInMetadataClutter(el, liveDoc) {
    if (!el || el.nodeType !== 1) return true;
    if (el.closest && el.closest(METADATA_CLUTTER_ANCESTOR_SEL)) return true;
    if (el.closest && liveDoc && liveDoc.querySelectorAll) {
      var art = el.closest('article');
      if (art) {
        var allArts = liveDoc.querySelectorAll('article');
        if (allArts.length > 1 && !art.querySelector('h1')) {
          var mainH1 = liveDoc.querySelector('h1');
          if (mainH1 && !art.contains(mainH1)) return true;
        }
      }
    }
    return false;
  }

  function isPollutedDateContext(before, after) {
    var b = String(before || '');
    var a = String(after || '');
    if (DATE_MODIFIED_BEFORE_RE.test(b)) return true;
    if (DATE_EFFECTIVE_AFTER_RE.test(a)) return true;
    if (/(?:effective(?:\s+date)?|takes?\s+effect(?:\s+on)?|生效(?:日期|时间)|施行(?:日期|时间))\s*[:：·\-]?\s*$/i.test(b)) {
      return true;
    }
    if (DATE_EFFECTIVE_BEFORE_RE.test(b) && /^\s*(?:起|\b)/.test(a) && /(?:施行|生效|执行)/.test(a.slice(0, 16))) {
      return true;
    }
    return false;
  }

  function collectJsonLdMetadata(liveDoc) {
    var out = { published: '', authors: [], site: '' };
    if (!liveDoc || !liveDoc.querySelectorAll) return out;
    var scripts = liveDoc.querySelectorAll('script[type="application/ld+json"]');
    function visit(node) {
      if (!node || typeof node !== 'object') return;
      if (Array.isArray(node)) {
        for (var i = 0; i < node.length; i++) visit(node[i]);
        return;
      }
      if (node['@graph']) visit(node['@graph']);
      if (!out.published && typeof node.datePublished === 'string') {
        var dp = normalizeDateValue(node.datePublished);
        if (dp) out.published = dp;
      }
      if (!out.site && node.publisher && typeof node.publisher === 'object' && typeof node.publisher.name === 'string') {
        out.site = node.publisher.name.trim();
      }
      var auth = node.author;
      if (auth) {
        var list = Array.isArray(auth) ? auth : [auth];
        for (var j = 0; j < list.length; j++) {
          var a = list[j];
          var nm = typeof a === 'string' ? a : (a && typeof a.name === 'string' ? a.name : '');
          nm = nm.trim();
          if (nm && out.authors.indexOf(nm) === -1) out.authors.push(nm);
        }
      }
    }
    for (var s = 0; s < scripts.length; s++) {
      var raw = (scripts[s].textContent || '').trim();
      if (!raw) continue;
      try {
        visit(JSON.parse(raw));
      } catch (_e) {}
    }
    return out;
  }

  function cleanAuthorName(raw) {
    var s = String(raw || '')
      .replace(/[\r\n]+/g, ' ')
      .replace(/\s+/g, ' ')
      .trim()
      .replace(/^(?:by\s+|written\s+by\s+|author\s*[:：]\s*|作者\s*[:：]\s*|撰文\s*[:：|｜/]\s*|文\s*[|｜/]\s*)/i, '')
      .trim();
    if (!s || s.length > 120) return '';
    if (/^https?:\/\//i.test(s) || /^@?[\w.-]+@[\w.-]+\.[a-z]{2,}$/i.test(s)) return '';
    if (/^(?:admin|administrator|root|editor|editors|staff|guest|unknown|anonymous|null|undefined|分享|阅读全文|原创|来源)$/i.test(s)) {
      return '';
    }
    return s;
  }

  function normalizeBrandToken(s) {
    return String(s || '').toLowerCase().replace(/^(?:www|m|news|blog)\./, '').replace(/[\s\-_.|·:：/]+/g, '');
  }

  function isSameAsSiteOrBrand(candidate, siteName, url) {
    var c = normalizeBrandToken(candidate);
    if (!c) return false;
    if (siteName && c === normalizeBrandToken(siteName)) return true;
    if (url) {
      try {
        var host = new URL(url).hostname.toLowerCase().replace(/^(?:www|m|news|blog)\./, '');
        var stem = host.split('.')[0] || '';
        if (stem.length >= 3 && (c === normalizeBrandToken(host) || c === normalizeBrandToken(stem))) {
          return true;
        }
      } catch (_e) {}
    }
    return false;
  }

  function resolveArticleMetadata(liveDoc, parsed, url) {
    var site = (parsed && parsed.site && String(parsed.site).trim()) || '';
    var jld = collectJsonLdMetadata(liveDoc);
    if (!site && jld.site) site = jld.site;
    if (!site && liveDoc && liveDoc.querySelector) {
      var ogSite = liveDoc.querySelector('meta[property="og:site_name"], meta[name="application-name"]');
      if (ogSite) site = String(ogSite.getAttribute('content') || '').trim();
    }

    // --- 1. Context-aware Publication Date Resolution ---
    var structuredDate = '';
    if (liveDoc && liveDoc.querySelectorAll) {
      var pubMetas = liveDoc.querySelectorAll([
        'meta[property="article:published_time"]',
        'meta[property="og:article:published_time"]',
        'meta[name="pubdate" i]',
        'meta[name="publishdate" i]',
        'meta[name="firstpublishedtime" i]',
        'meta[name="sailthru.date" i]',
        'meta[name="dc.date.issued" i]',
        'meta[name="dcterms.issued" i]',
        'meta[itemprop="datePublished" i]'
      ].join(','));
      for (var mi = 0; mi < pubMetas.length && !structuredDate; mi++) {
        structuredDate = normalizeDateValue(pubMetas[mi].getAttribute('content') || '');
      }
    }
    if (!structuredDate && jld.published) {
      structuredDate = jld.published;
    }
    // WeChat `#publish_time` or script-embedded `ct` / `create_time`
    if (!structuredDate && liveDoc && liveDoc.getElementById) {
      var wxPub = liveDoc.getElementById('publish_time');
      if (wxPub) structuredDate = normalizeDateValue(wxPub.textContent || '');
      if (!structuredDate && (liveDoc.getElementById('js_content') ||
          (liveDoc.querySelector && liveDoc.querySelector('.rich_media_content')))) {
        var scs = liveDoc.querySelectorAll ? liveDoc.querySelectorAll('script:not([src])') : [];
        for (var wsi = 0; wsi < scs.length && !structuredDate; wsi++) {
          var stxt = scs[wsi].textContent || '';
          var ctMatch = stxt.match(/(?:\bvar\s+ct|\bcreate_time|\bcreateTime)\s*[:=]\s*["']?(\d{10}|\d{4}-\d{2}-\d{2})\b/);
          if (ctMatch) structuredDate = normalizeDateValue(ctMatch[1]);
        }
      }
    }

    var cleanTimeDate = '';
    var pollutedDates = Object.create(null);
    if (liveDoc && liveDoc.querySelectorAll) {
      var timeEls = liveDoc.querySelectorAll('time, [itemprop="datePublished"], [itemprop="dateModified"], abbr[itemprop="datePublished"]');
      for (var ti = 0; ti < timeEls.length; ti++) {
        var tel = timeEls[ti];
        var tRaw = tel.getAttribute('datetime') || tel.getAttribute('content') || tel.getAttribute('title') || tel.textContent || '';
        var tNorm = normalizeDateValue(tRaw);
        if (!tNorm) continue;
        var itemprop = (tel.getAttribute('itemprop') || '').toLowerCase();
        var idCls = ((tel.getAttribute('id') || '') + ' ' + (typeof tel.className === 'string' ? tel.className : '')).toLowerCase();
        var lineHolder = (tel.parentElement && (tel.parentElement.textContent || '').length <= 260) ? tel.parentElement : tel;
        var lineStr = (lineHolder.textContent || '').replace(/\s+/g, ' ');
        var visStr = (tel.textContent || '').replace(/\s+/g, ' ').trim();
        var pos = visStr ? lineStr.indexOf(visStr) : -1;
        var before = pos >= 0 ? lineStr.slice(0, pos) : '';
        var after = pos >= 0 ? lineStr.slice(pos + visStr.length) : '';

        if (isInMetadataClutter(tel, liveDoc) ||
            itemprop === 'datemodified' ||
            /(?:^|[\s_-])(?:updated|modified)(?:$|[\s_-])/.test(idCls) ||
            isPollutedDateContext(before, after)) {
          pollutedDates[tNorm] = true;
          continue;
        }
        if (!cleanTimeDate) cleanTimeDate = tNorm;
      }
    }

    // Scan header / dateline / regulatory metadata blocks for explicit publication vs effective/updated dates
    var bestHeaderDate = '';
    var bestHeaderScore = 0;
    if (liveDoc && liveDoc.querySelectorAll) {
      var hdrCands = [];
      var h1El = liveDoc.querySelector('article h1, main h1, h1');
      if (h1El) {
        if (h1El.parentElement && h1El.parentElement.tagName === 'HEADER') {
          hdrCands.push(h1El.parentElement);
        }
        if (h1El.nextElementSibling && h1El.nextElementSibling.querySelectorAll('p').length <= 1) {
          hdrCands.push(h1El.nextElementSibling);
        }
        if (h1El.previousElementSibling && h1El.previousElementSibling.querySelectorAll('p').length <= 1) {
          hdrCands.push(h1El.previousElementSibling);
        }
      }
      var metaBlocks = liveDoc.querySelectorAll('header, .meta, .post-meta, .article-meta, .article-info, .doc-info, .pubtime, .publish-time, .byline, .dateline');
      for (var mbi = 0; mbi < metaBlocks.length && hdrCands.length < 16; mbi++) {
        if (!isInMetadataClutter(metaBlocks[mbi], liveDoc)) hdrCands.push(metaBlocks[mbi]);
      }
      var seenBlocks = new Set();
      for (var hci = 0; hci < hdrCands.length; hci++) {
        var blk = hdrCands[hci];
        if (!blk || seenBlocks.has(blk) || isInMetadataClutter(blk, liveDoc)) continue;
        seenBlocks.add(blk);
        var blkClone = blk.cloneNode(true);
        if (blkClone.querySelectorAll) {
          var blkClutter = blkClone.querySelectorAll(METADATA_CLUTTER_ANCESTOR_SEL);
          for (var bci = 0; bci < blkClutter.length; bci++) {
            if (blkClutter[bci].parentNode) blkClutter[bci].parentNode.removeChild(blkClutter[bci]);
          }
        }
        var bText = (blkClone.textContent || '').replace(/\s+/g, ' ').trim();
        if (!bText || bText.length > 600) continue;
        INLINE_DATE_SCAN_RE.lastIndex = 0;
        var dm;
        while ((dm = INLINE_DATE_SCAN_RE.exec(bText)) !== null) {
          var dNorm = normalizeDateValue(dm[0]);
          if (!dNorm) continue;
          var pre = bText.slice(Math.max(0, dm.index - 32), dm.index);
          var post = bText.slice(dm.index + dm[0].length, dm.index + dm[0].length + 20);
          if (isPollutedDateContext(pre, post)) {
            pollutedDates[dNorm] = true;
            continue;
          }
          var sc = (DATE_PUBLISHED_BEFORE_RE.test(pre) || DATE_PUBLISHED_AFTER_RE.test(post)) ? 2 : 1;
          if (sc > bestHeaderScore) {
            bestHeaderScore = sc;
            bestHeaderDate = dNorm;
          }
        }
      }
    }

    var dfRawPub = (parsed && parsed.published && String(parsed.published).trim()) || '';
    var dfNormPub = normalizeDateValue(dfRawPub);
    var finalPublished = '';
    if (structuredDate) {
      finalPublished = (!dfRawPub || (dfNormPub && dfNormPub !== structuredDate)) ? structuredDate : dfRawPub;
    } else if (bestHeaderScore >= 2 && bestHeaderDate) {
      finalPublished = bestHeaderDate;
    } else if (cleanTimeDate) {
      finalPublished = (!dfRawPub || (dfNormPub && pollutedDates[dfNormPub])) ? cleanTimeDate : dfRawPub;
    } else if (dfRawPub) {
      if (dfNormPub && pollutedDates[dfNormPub] && bestHeaderDate) {
        finalPublished = bestHeaderDate;
      } else if (dfNormPub && pollutedDates[dfNormPub]) {
        finalPublished = '';
      } else {
        finalPublished = dfRawPub;
      }
    } else if (bestHeaderDate) {
      finalPublished = bestHeaderDate;
    }

    // --- 2. Context-aware Author / Byline Resolution ---
    var explicitMetaAuthor = '';
    if (liveDoc && liveDoc.querySelectorAll) {
      var authMetas = liveDoc.querySelectorAll([
        'meta[name="author" i]',
        'meta[property="article:author" i]',
        'meta[property="og:article:author" i]',
        'meta[name="byl" i]',
        'meta[name="dc.creator" i]',
        'meta[name="dcterms.creator" i]'
      ].join(','));
      for (var ami = 0; ami < authMetas.length && !explicitMetaAuthor; ami++) {
        explicitMetaAuthor = cleanAuthorName(authMetas[ami].getAttribute('content') || '');
      }
    }
    var jsonLdAuthor = '';
    for (var jai = 0; jai < jld.authors.length; jai++) {
      var ca = cleanAuthorName(jld.authors[jai]);
      if (ca && !isSameAsSiteOrBrand(ca, site, url)) {
        jsonLdAuthor = ca;
        break;
      }
      if (ca && !jsonLdAuthor) jsonLdAuthor = ca;
    }
    var wxAuthor = '';
    if (liveDoc && liveDoc.getElementById) {
      var jsName = liveDoc.getElementById('js_name');
      if (jsName) wxAuthor = cleanAuthorName(jsName.textContent || '');
    }
    var domAuthor = '';
    var cleanDomAuthors = Object.create(null);
    var clutterDomAuthors = Object.create(null);
    if (liveDoc && liveDoc.querySelectorAll) {
      var domAuthEls = liveDoc.querySelectorAll('[itemprop="author"] [itemprop="name"], [itemprop="author"], [rel="author"], .byline, .author, .post-author, .article-author');
      for (var dai = 0; dai < domAuthEls.length; dai++) {
        var daEl = domAuthEls[dai];
        var daName = cleanAuthorName(daEl.getAttribute('content') || daEl.innerText || daEl.textContent || '');
        if (!daName) continue;
        if (isInMetadataClutter(daEl, liveDoc)) {
          clutterDomAuthors[daName.toLowerCase()] = true;
          continue;
        }
        cleanDomAuthors[daName.toLowerCase()] = true;
        if (!isSameAsSiteOrBrand(daName, site, url)) {
          if (!domAuthor || isSameAsSiteOrBrand(domAuthor, site, url)) domAuthor = daName;
        } else if (!domAuthor) {
          domAuthor = daName;
        }
      }
    }

    var distinctHumanAuthor = '';
    var humanPool = [wxAuthor, jsonLdAuthor, explicitMetaAuthor, domAuthor];
    for (var hpi = 0; hpi < humanPool.length; hpi++) {
      if (humanPool[hpi] && !isSameAsSiteOrBrand(humanPool[hpi], site, url)) {
        distinctHumanAuthor = humanPool[hpi];
        break;
      }
    }
    var explicitCredit = wxAuthor || explicitMetaAuthor || jsonLdAuthor || domAuthor;
    var dfAuthor = cleanAuthorName(parsed && parsed.author);
    if (dfAuthor) {
      // Strip segments Defuddle pulled from `.author` inside related cards, comments, or footers
      var dfParts = dfAuthor.split(/\s*,\s*/);
      var keptParts = [];
      for (var dpi = 0; dpi < dfParts.length; dpi++) {
        var seg = cleanAuthorName(dfParts[dpi]);
        if (!seg) continue;
        var segKey = seg.toLowerCase();
        if (clutterDomAuthors[segKey] && !cleanDomAuthors[segKey] &&
            segKey !== (explicitMetaAuthor || '').toLowerCase() &&
            segKey !== (jsonLdAuthor || '').toLowerCase() &&
            segKey !== (wxAuthor || '').toLowerCase()) {
          continue;
        }
        keptParts.push(seg);
      }
      dfAuthor = keptParts.join(', ');
    }
    var finalByline = '';

    if (wxAuthor) {
      finalByline = wxAuthor;
    } else if (dfAuthor) {
      if (isSameAsSiteOrBrand(dfAuthor, site, url)) {
        // Site/platform name was returned as author: prefer a distinct human author
        // (e.g. Substack writer), or keep org credit ONLY when explicitly credited.
        finalByline = distinctHumanAuthor || (explicitCredit ? dfAuthor : '');
      } else {
        finalByline = dfAuthor;
      }
    } else {
      finalByline = distinctHumanAuthor || explicitCredit || '';
    }

    return {
      byline: finalByline.slice(0, 120),
      published: finalPublished,
      site: site
    };
  }

  function extractArticleData(liveDoc, url) {
    var effectiveUrl = url || (liveDoc.location && liveDoc.location.href) || '';
    var prep = prepareWorkDocument(liveDoc);
    var parsed = null;
    if (root.Defuddle) {
      try {
        var df = new root.Defuddle(prep.workDoc, {
          url: effectiveUrl,
          separateMarkdown: false
        });
        parsed = df.parse();
      } catch (_e) {
        parsed = null;
      }
    }

    var contentHtml = (parsed && parsed.content) || '';
    if (!contentHtml && prep.workDoc.body) {
      contentHtml = prep.workDoc.body.innerHTML || '';
    }

    // Restore exact untouched live-DOM code blocks into Defuddle's standardized HTML
    var holder = parseHtmlFragment(liveDoc, contentHtml);
    restorePreservedCodeInDom(holder, prep.preservedCodeMap);
    contentHtml = serializeChildren(holder);

    var h1 = liveDoc.querySelector && liveDoc.querySelector('article h1, main h1, h1');
    var title = (parsed && parsed.title && parsed.title.trim()) ||
      (h1 && (h1.innerText || h1.textContent || '').trim()) ||
      liveDoc.title ||
      (liveDoc.location && liveDoc.location.hostname) ||
      'Article';
    var meta = resolveArticleMetadata(liveDoc, parsed, effectiveUrl);

    return {
      title: title,
      url: effectiveUrl,
      byline: meta.byline,
      published: meta.published,
      site: meta.site,
      wordCount: (parsed && parsed.wordCount) || 0,
      contentHtml: contentHtml
    };
  }

  function renderReaderOverlay(liveDoc, data, theme) {
    var existing = liveDoc.getElementById('__egfx_reader_root');
    if (existing) {
      existing.parentNode.removeChild(existing);
      liveDoc.documentElement.removeAttribute('data-egfx-reader');
      liveDoc.documentElement.style.overflow = '';
      return { active: false, title: data ? data.title : '' };
    }
    var th = theme || {
      bg: '#16181d', fg: '#e5e7eb', dark: true,
      surface: 'rgba(255,255,255,0.06)', muted: '#9ca3af',
      accent: '#60a5fa', border: 'rgba(255,255,255,0.14)',
      fontBody: 'system-ui, sans-serif', fontMono: 'ui-monospace, monospace'
    };
    var ov = liveDoc.createElement('div');
    ov.id = '__egfx_reader_root';
    ov.style.cssText = 'position:fixed;inset:0;z-index:2147483640;overflow:auto;' +
      'background:' + th.bg + ';color:' + th.fg + ';' +
      'color-scheme:' + (th.dark ? 'dark' : 'light') + ';' +
      'font:18px/1.72 ' + th.fontBody + ';' +
      'padding:42px 24px 80px;box-sizing:border-box;';

    liveDoc.documentElement.setAttribute('data-egfx-reader', '1');
    if (root.__egfxBridge && typeof root.__egfxBridge.applyDarkMode === 'function') {
      root.__egfxBridge.applyDarkMode('light', 'native');
    }
    var rcss = liveDoc.createElement('style');
    rcss.id = '__egfx_reader_css';
    rcss.textContent =
      '#__egfx_reader_root{color-scheme:' + (th.dark ? 'dark' : 'light') + '!important;' +
      (th.dark ? 'scrollbar-color:#546e7a ' + th.bg + '!important;' : '') + '}' +
      '#__egfx_reader_root header,#__egfx_reader_root header *{' +
      'background:transparent!important;background-image:none!important;border-color:' + th.border + '!important;box-shadow:none!important;}' +
      '#__egfx_reader_root header h1{color:' + th.fg + '!important;}' +
      '#__egfx_reader_root .__egfx_reader_body,#__egfx_reader_root .__egfx_reader_body *{' +
      'background:transparent!important;background-color:transparent!important;background-image:none!important;' +
      'color:inherit!important;border-color:' + th.border + '!important;' +
      'box-shadow:none!important;float:none!important;position:static!important;' +
      'max-width:100%!important;box-sizing:border-box!important;}' +
      '#__egfx_reader_root .__egfx_reader_body *::before,#__egfx_reader_root .__egfx_reader_body *::after{' +
      'background:transparent!important;background-image:none!important;}' +
      '#__egfx_reader_root .__egfx_reader_body a,#__egfx_reader_root .__egfx_reader_body a *{color:' + th.accent + '!important;}' +
      '#__egfx_reader_root .__egfx_reader_body p{margin:0 0 1.05em!important;}' +
      '#__egfx_reader_root .__egfx_reader_body h2,#__egfx_reader_root .__egfx_reader_body h3,#__egfx_reader_root .__egfx_reader_body h4{margin:1.5em 0 0.6em!important;line-height:1.3!important;}' +
      '#__egfx_reader_root .__egfx_reader_body table{width:100%!important;border-collapse:collapse!important;margin:1.2em 0!important;display:table!important;}' +
      '#__egfx_reader_root .__egfx_reader_body th,#__egfx_reader_root .__egfx_reader_body td{border:1px solid ' + th.border + '!important;padding:8px 10px!important;text-align:left!important;}' +
      '#__egfx_reader_root .__egfx_reader_body th{background:' + th.surface + '!important;}' +
      '#__egfx_reader_root .__egfx_reader_body pre,#__egfx_reader_root .__egfx_reader_body code{font-family:' + th.fontMono + '!important;background:' + th.surface + '!important;border-radius:4px!important;}' +
      '#__egfx_reader_root .__egfx_reader_body pre{padding:12px 14px!important;overflow-x:auto!important;}' +
      '#__egfx_reader_root .__egfx_reader_body code{padding:1px 5px!important;}' +
      '#__egfx_reader_root .__egfx_reader_body pre code{padding:0!important;background:transparent!important;}' +
      '#__egfx_reader_root .__egfx_reader_body blockquote,#__egfx_reader_root .__egfx_reader_body .callout{margin:1em 0!important;padding:6px 0 6px 16px!important;border-left:3px solid ' + th.accent + '!important;color:' + th.muted + '!important;}' +
      '#__egfx_reader_root .__egfx_reader_body .callout-title{font-weight:700!important;margin-bottom:4px!important;color:' + th.fg + '!important;}' +
      '#__egfx_reader_root .__egfx_reader_body figure{margin:1.2em 0!important;}' +
      '#__egfx_reader_root .__egfx_reader_body figcaption{font-size:0.85em!important;color:' + th.muted + '!important;margin-top:6px!important;}' +
      '#__egfx_reader_root .__egfx_reader_body img{height:auto!important;border-radius:6px!important;margin:0.8em 0!important;}' +
      '#__egfx_reader_root .__egfx_reader_body hr{border:0!important;border-top:1px solid ' + th.border + '!important;margin:1.6em 0!important;}';
    ov.appendChild(rcss);

    var inner = liveDoc.createElement('article');
    inner.style.cssText = 'max-width:68ch;margin:0 auto;';

    var hdr = liveDoc.createElement('header');
    hdr.style.cssText = 'border-bottom:1px solid ' + th.border + ';padding-bottom:16px;margin-bottom:24px;';
    var hEl = liveDoc.createElement('h1');
    hEl.style.cssText = 'margin:0 0 8px;font-size:1.7em;line-height:1.25;';
    hEl.textContent = data.title;
    hdr.appendChild(hEl);
    var meta = liveDoc.createElement('div');
    meta.style.cssText = 'font-size:0.8em;color:' + th.muted + ';';
    var metaParts = [];
    if (data.byline) metaParts.push(data.byline);
    if (data.published) metaParts.push(data.published);
    metaParts.push((liveDoc.location && liveDoc.location.hostname) || data.url || '');
    metaParts.push('Press R to exit Reader Mode');
    meta.textContent = metaParts.filter(Boolean).join(' · ');
    hdr.appendChild(meta);
    inner.appendChild(hdr);

    var body = liveDoc.createElement('div');
    body.className = '__egfx_reader_body';
    body.innerHTML = data.contentHtml;
    var styled = body.querySelectorAll('[style],[bgcolor],[width]');
    for (var i = 0; i < styled.length; i++) {
      styled[i].removeAttribute('bgcolor');
      if (styled[i].tagName !== 'IMG') styled[i].removeAttribute('width');
      styled[i].style.color = '';
      styled[i].style.background = '';
      styled[i].style.backgroundColor = '';
      styled[i].style.float = '';
      styled[i].style.width = '';
    }
    var imgs = body.querySelectorAll('img');
    for (var j = 0; j < imgs.length; j++) {
      imgs[j].style.maxWidth = '100%';
      imgs[j].style.height = 'auto';
    }
    inner.appendChild(body);
    ov.appendChild(inner);

    liveDoc.documentElement.style.overflow = 'hidden';
    (liveDoc.body || liveDoc.documentElement).appendChild(ov);
    return {
      active: true,
      title: data.title,
      byline: data.byline,
      published: data.published,
      wordCount: data.wordCount
    };
  }

  // -------------------------------------------------------------------------
  // 7. Public Entrypoint
  // -------------------------------------------------------------------------

  function run(opts) {
    var o = opts || {};
    var mode = o.mode || 'clip-markdown';
    var liveDoc = o.doc || (typeof document !== 'undefined' ? document : null);
    var url = o.url || (liveDoc && liveDoc.location && liveDoc.location.href) || '';

    if (mode === 'reader-overlay') {
      var existing = liveDoc && liveDoc.getElementById('__egfx_reader_root');
      if (existing) {
        return JSON.stringify(renderReaderOverlay(liveDoc, null, o.theme));
      }
      var ovData = extractArticleData(liveDoc, url);
      return JSON.stringify(renderReaderOverlay(liveDoc, ovData, o.theme));
    }

    if (mode === 'reader-emacs') {
      var rData = extractArticleData(liveDoc, url);
      var blocks = extractReaderBlocks(rData.contentHtml, rData.url, liveDoc);
      if (blocks.length === 0 && liveDoc && liveDoc.body) {
        var rawText = (liveDoc.body.innerText || liveDoc.body.textContent || '') + '';
        var rawLines = rawText.split(/\r?\n/);
        for (var li = 0; li < rawLines.length && blocks.length < 200; li++) {
          var ln = rawLines[li].replace(/\s+/g, ' ').trim();
          if (ln) blocks.push({ tag: 'p', text: ln, links: [] });
        }
      }
      var seenLinks = {};
      for (var bi = 0; bi < blocks.length; bi++) {
        var blks = blocks[bi] && blocks[bi].links;
        if (blks) {
          for (var lj = 0; lj < blks.length; lj++) {
            if (blks[lj] && blks[lj].href) seenLinks[blks[lj].href] = true;
          }
        }
      }
      var navLinks = [];
      if (liveDoc && liveDoc.querySelectorAll) {
        var anchors = liveDoc.querySelectorAll('a[href]');
        for (var ai = 0; ai < anchors.length && navLinks.length < 60; ai++) {
          var aEl = anchors[ai];
          var rawHref = (aEl.getAttribute('href') || '').trim();
          if (!rawHref || rawHref === '#' || /^#(?!\/|!)/.test(rawHref) || /^javascript:/i.test(rawHref)) continue;
          var absHref = '';
          try { absHref = new URL(rawHref, rData.url || url || undefined).href; } catch (e) { absHref = rawHref; }
          if (!/^https?:\/\//i.test(absHref) || seenLinks[absHref]) continue;
          var aTxt = ((aEl.innerText || aEl.textContent || aEl.getAttribute('aria-label') || aEl.getAttribute('title') || '') + '')
            .replace(/\s+/g, ' ').trim().slice(0, 120);
          if (!aTxt) continue;
          seenLinks[absHref] = true;
          navLinks.push({ href: absHref, text: aTxt });
        }
      }
      return JSON.stringify({
        active: false,
        title: rData.title,
        byline: rData.byline,
        published: rData.published,
        site: rData.site,
        url: rData.url,
        blocks: blocks,
        navLinks: navLinks
      });
    }

    // Clip Markdown or Clip Org
    var isOrg = (mode === 'clip-org');
    var fullPage = !!o.fullPage;
    var selObj = !fullPage ? extractSelectionHtml(liveDoc, url) : null;

    if (selObj) {
      var metaH1 = liveDoc.querySelector && liveDoc.querySelector('article h1, main h1, h1');
      var selTitle = (metaH1 && (metaH1.innerText || metaH1.textContent || '').trim()) ||
        liveDoc.title || (liveDoc.location && liveDoc.location.hostname) || 'Untitled';
      var selMeta = resolveArticleMetadata(liveDoc, null, url);
      var selConverted = isOrg
        ? htmlToOrg(selObj.html, url, liveDoc)
        : htmlToMarkdown(selObj.html, url, liveDoc);
      if (!selConverted) selConverted = selObj.plain;
      var selRes = {
        ok: true,
        title: selTitle,
        url: url,
        byline: selMeta.byline,
        published: selMeta.published,
        site: selMeta.site,
        isSelection: true
      };
      if (isOrg) selRes.org = selConverted;
      else selRes.markdown = selConverted;
      return JSON.stringify(selRes);
    }

    var art = extractArticleData(liveDoc, url);
    var converted = isOrg
      ? htmlToOrg(art.contentHtml, art.url, liveDoc)
      : htmlToMarkdown(art.contentHtml, art.url, liveDoc);
    var res = {
      ok: true,
      title: art.title,
      url: art.url,
      byline: art.byline,
      published: art.published,
      site: art.site,
      isSelection: false
    };
    if (isOrg) res.org = converted;
    else res.markdown = converted;
    return JSON.stringify(res);
  }

  function elementText(el, fmt) {
    if (!el || el.nodeType !== 1) return { kind: 'element', text: '' };
    var tag = (el.tagName || '').toLowerCase();
    var isCode = tag === 'pre' ||
      (el.matches && el.matches('.CodeMirror-code,.cm-content'));
    if (isCode) {
      var ct = codeText(el);
      return {
        kind: 'code',
        text: typeof ct === 'string' ? ct : trimCode(el.innerText || el.textContent || '')
      };
    }
    var liveDoc = el.ownerDocument || (typeof document !== 'undefined' ? document : null);
    var baseUrl = (liveDoc && liveDoc.location && liveDoc.location.href) || '';
    var wantOrg = (fmt === 'org');
    var html = el.outerHTML || '';
    var out = '';
    try {
      out = wantOrg
        ? htmlToOrg(html, baseUrl, liveDoc)
        : htmlToMarkdown(html, baseUrl, liveDoc);
    } catch (_e) {
      out = '';
    }
    out = String(out || '').trim();
    if (!out) {
      out = String(el.innerText || el.textContent || '').replace(/\r\n?/g, '\n').trim();
    }
    var role = (el.getAttribute && (el.getAttribute('role') || '')).trim().toLowerCase();
    var isTable = tag === 'table' || role === 'table' || role === 'grid';
    return {
      kind: isTable ? 'table' : (tag === 'blockquote' ? 'quote' : 'paragraph'),
      text: out
    };
  }

  root.__egfxClipEngine = {
    version: 4,
    run: run,
    prepareWorkDocument: prepareWorkDocument,
    promoteAriaTables: promoteAriaTables,
    resolveArticleMetadata: resolveArticleMetadata,
    codeText: codeText,
    elementText: elementText,
    isGutterCode: isGutterCode,
    extractArticleData: extractArticleData,
    htmlToMarkdown: htmlToMarkdown,
    htmlToOrg: htmlToOrg,
    extractReaderBlocks: extractReaderBlocks
  };
})(typeof window !== 'undefined' ? window : globalThis);
