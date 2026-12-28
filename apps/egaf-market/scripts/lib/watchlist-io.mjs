// Universal Broker Watchlist Import & Export Engine (`.dat`, `.ebk`, `.blk`, `.sel`, `.csv`, `.txt`).
// Zero-login interoperability with Eastmoney PC, Tongdaxin (`T0002/blocknew/*.blk`), Tonghuashun,
// Excel/CSV exports, and clipboard text/code lists.

import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { ensureDir } from './http.mjs';
import {
  isCnFundSym, getCanonicalName, inferDirectTypeLabel,
  normalizeSync, resolveSymbol, marketTagOf,
} from './symbols.mjs';
import {
  loadWatchlist, saveWatchlist, loadWatchlistGroups, saveWatchlistGroups,
} from './state-files.mjs';
import { fetchQuotesMap } from './quotes.mjs';

function tryDecompressBuffer(buf) {
  if (!Buffer.isBuffer(buf) || buf.length < 4) return [buf];
  // 1. Gzip (`1f 8b`)
  if (buf[0] === 0x1f && buf[1] === 0x8b) {
    try { return [zlib.gunzipSync(buf)]; } catch { return [buf]; }
  }
  // 2. Zlib (`78 01` / `78 9c` / `78 da`)
  if (buf[0] === 0x78 && [0x01, 0x5e, 0x9c, 0xda].includes(buf[1])) {
    try { return [zlib.inflateSync(buf)]; } catch { return [buf]; }
  }
  // 3. PKZIP (`50 4b 03 04`) — zero-dependency local-file-header extractor
  if (buf[0] === 0x50 && buf[1] === 0x4b && buf[2] === 0x03 && buf[3] === 0x04) {
    const chunks = [];
    let off = 0;
    while (off + 30 <= buf.length) {
      if (buf.readUInt32LE(off) !== 0x04034b50) break;
      const method = buf.readUInt16LE(off + 8);
      const compSize = buf.readUInt32LE(off + 18);
      const nameLen = buf.readUInt16LE(off + 26);
      const extraLen = buf.readUInt16LE(off + 28);
      const dataStart = off + 30 + nameLen + extraLen;
      const dataEnd = dataStart + compSize;
      if (dataEnd > buf.length || compSize === 0) break;
      const slice = buf.subarray(dataStart, dataEnd);
      if (method === 0) {
        chunks.push(slice);
      } else if (method === 8) {
        try { chunks.push(zlib.inflateRawSync(slice)); } catch { /* skip entry */ }
      }
      off = dataEnd;
    }
    if (chunks.length) return chunks;
  }
  return [buf];
}

function decodeSingleBuffer(buf) {
  if (!Buffer.isBuffer(buf) || !buf.length) return { text: '', binary: false };
  // UTF-16LE / UTF-16BE BOM
  if (buf.length >= 2 && buf[0] === 0xff && buf[1] === 0xfe) {
    return { text: new TextDecoder('utf-16le').decode(buf.subarray(2)), binary: false };
  }
  if (buf.length >= 2 && buf[0] === 0xfe && buf[1] === 0xff) {
    return { text: new TextDecoder('utf-16be').decode(buf.subarray(2)), binary: false };
  }
  // Check null-byte density for binary `.dat` / `.sel` structs
  let nulCount = 0;
  const sampleLen = Math.min(buf.length, 4096);
  for (let i = 0; i < sampleLen; i++) {
    if (buf[i] === 0) nulCount += 1;
  }
  const isBinary = nulCount > 2;
  if (!isBinary) {
    try {
      const utf8 = new TextDecoder('utf-8', { fatal: true }).decode(buf);
      return { text: utf8.replace(/^\uFEFF/, ''), binary: false };
    } catch {
      try {
        return { text: new TextDecoder('gb18030').decode(buf), binary: false };
      } catch {
        return { text: buf.toString('latin1'), binary: true };
      }
    }
  }
  // Binary `.dat` / `.sel`: decode printable ASCII/GB18030 segments separated by control bytes
  let decoded = '';
  try {
    decoded = new TextDecoder('gb18030').decode(buf);
  } catch {
    decoded = buf.toString('latin1');
  }
  return {
    text: decoded.replace(/[\x00-\x08\x0b\x0c\x0e-\x1f]+/g, '\n'),
    binary: true,
  };
}

function map7DigitBrokerCode(token) {
  if (!/^[012]\d{6}$/.test(token)) return '';
  const mkt = token[0];
  const code = token.slice(1);
  if (mkt === '1') {
    // Market 1 in Tongdaxin `.blk` & `.ebk`: Shanghai (indices `000xxx`, stocks `60xxxx`/`688xxx`, ETFs `51xxxx`/`56xxxx`/`58xxxx`, bonds `11xxxx`)
    if (/^(000|60[0135]|68[89]|5[012368]\d|11[0138]|900)/.test(code)) return `sh${code}`;
  } else if (mkt === '0') {
    // Market 0 in Tongdaxin `.blk` & `.ebk`: Shenzhen (`000..003`, `300/301`, `159/16x`, `12x`, `399`, `200`)
    if (/^(00[0123]|30[01]|159|16\d|12[378]|399|200)/.test(code)) return `sz${code}`;
    if (/^(920|8[378]\d|43\d|899)/.test(code)) return `bj${code}`;
  } else if (mkt === '2') {
    // Market 2 in Tongdaxin `.blk`: Beijing Stock Exchange
    if (/^(920|8[378]\d|43\d|899)/.test(code)) return `bj${code}`;
  }
  return '';
}

function isPlausible6DigitCnCode(code) {
  return /^(60[0135]\d{3}|68[89]\d{3}|5[168]\d{4}|50\d{4}|00[0123]\d{3}|30[01]\d{3}|159\d{3}|16\d{4}|11[0138]\d{3}|12[378]\d{3}|399\d{3}|920\d{3}|8[378]\d{4}|43\d{4}|899050)$/.test(
    code
  );
}

function parseTokenToSymbol(rawTok, { strictBinary = false } = {}) {
  const tok = String(rawTok || '')
    .trim()
    .replace(/^=?"|'$/g, '')
    .replace(/^['"]+|['"]+$/g, '');
  if (!tok) return '';

  // 1. Eastmoney `secid` / `$` format: `1.600519`, `0.159915`, `116.00700`, `105.NVDA`, `1$600519`
  let m = tok.match(/^(0|1|116|105|106|107)[.$]([A-Za-z0-9._^]{4,8})$/);
  if (m) {
    const pfx = m[1];
    const body = m[2];
    if (pfx === '1' && /^\d{6}$/.test(body)) return `sh${body}`;
    if (pfx === '0' && /^\d{6}$/.test(body)) {
      return /^(920|8[378]\d|43\d|899)/.test(body) ? `bj${body}` : `sz${body}`;
    }
    if (pfx === '116' && /^\d{4,5}$/.test(body)) return `hk${body.padStart(5, '0')}`;
    if (['105', '106', '107'].includes(pfx) && /^[A-Za-z.]{1,7}$/.test(body)) {
      return `yh_${body.toUpperCase()}`;
    }
  }

  // 2. Tongdaxin extended `#` format: `31#00700` (HK), `74#NVDA` (US), `47#IF2612`
  m = tok.match(/^(\d{1,3})#([A-Za-z0-9._]{1,8})$/);
  if (m) {
    const mkt = Number(m[1]);
    const body = m[2];
    if (mkt === 31 && /^\d{4,5}$/.test(body)) return `hk${body.padStart(5, '0')}`;
    if ([74, 75, 76].includes(mkt) && /^[A-Za-z.]{1,7}$/.test(body)) return `yh_${body.toUpperCase()}`;
    if (mkt === 1 && /^\d{6}$/.test(body)) return `sh${body}`;
    if (mkt === 0 && /^\d{6}$/.test(body)) return `sz${body}`;
  }

  // 3. Tongdaxin `.blk` / `.ebk` 7-digit market-prefixed code (`1600519`, `0000001`, `0159915`, `2899050`)
  if (/^[012]\d{6}$/.test(tok)) {
    const s7 = map7DigitBrokerCode(tok);
    if (s7) return s7;
  }

  // 4. Explicit market prefix/suffix (`sh600519`, `600519.SH`, `00700.HK`, `hk00700`, `NVDA.US`, `yh_NVDA`)
  if (
    /^(?:sh|sz|bj)\d{6}$/i.test(tok) ||
    /^\d{6}\.(?:SH|SS|SZ|BJ)$/i.test(tok) ||
    /^\d{1,5}\.HK$/i.test(tok) ||
    /^hk\d{4,5}$/i.test(tok) ||
    /^hk(?:HSI|HSTECH|HSCEI)$/i.test(tok) ||
    /^[A-Za-z]{1,6}\.US$/i.test(tok) ||
    /^yh_[A-Za-z0-9.^=-]{1,10}$/i.test(tok) ||
    /^(?:hf|nf)_[A-Za-z0-9]{1,8}$/i.test(tok)
  ) {
    return normalizeSync(tok);
  }

  // 5. Bare 6-digit A-share / ETF / convertible-bond code
  if (/^\d{6}$/.test(tok)) {
    if (!isPlausible6DigitCnCode(tok)) return '';
    return normalizeSync(tok);
  }

  // 6. Bare 5-digit HK code (skip in strict binary scan to avoid 5-digit byte noise)
  if (!strictBinary && /^0\d{4}$/.test(tok)) {
    return `hk${tok}`;
  }

  // 7. Known aliases & US tickers in clean text mode
  if (!strictBinary) {
    const direct = normalizeSync(tok);
    if (direct) return direct;
    if (/^[A-Z]{2,5}$/.test(tok) && !['CODE', 'NAME', 'DATE', 'TIME', 'TYPE', 'OPEN', 'HIGH', 'NULL', 'TRUE'].includes(tok)) {
      return `yh_${tok}`;
    }
  }
  return '';
}

function tryExtractFromStructuredJson(text) {
  const trimmed = String(text || '').trim();
  if (!trimmed.startsWith('{') && !trimmed.startsWith('[')) return null;
  try {
    const obj = JSON.parse(trimmed);
    const symbols = [];
    const groups = [];
    const pushSym = (raw) => {
      const s = parseTokenToSymbol(raw);
      if (s && !symbols.includes(s)) symbols.push(s);
    };
    const walk = (node, groupName = '') => {
      if (!node) return;
      if (typeof node === 'string' || typeof node === 'number') {
        pushSym(String(node));
        return;
      }
      if (Array.isArray(node)) {
        for (const it of node) walk(it, groupName);
        return;
      }
      if (typeof node === 'object') {
        const gnm = String(node.group_name || node.groupName || node.gname || (!node.symbol && !node.code ? node.name || '' : '')).trim();
        const listField = node.symbols || node.stocks || node.items || node.list || node.codes || node.s;
        if (gnm && Array.isArray(listField)) {
          const gSyms = [];
          for (const raw of listField) {
            const codeVal = typeof raw === 'object' ? raw?.symbol || raw?.code || raw?.secid || raw?.sc : raw;
            const s = parseTokenToSymbol(codeVal);
            if (s) {
              if (!gSyms.includes(s)) gSyms.push(s);
              if (!symbols.includes(s)) symbols.push(s);
            }
          }
          if (gSyms.length) groups.push({ name: gnm.slice(0, 12), symbols: gSyms });
          return;
        }
        for (const k of ['symbol', 'code', 'secid', 'stockCode', 'securityCode', 'sc']) {
          if (node[k]) pushSym(node[k]);
        }
        for (const v of Object.values(node)) {
          if (typeof v === 'object') walk(v, groupName);
        }
      }
    };
    walk(obj);
    if (symbols.length) return { format: 'json/dat', symbols, groups };
  } catch { /* fall through to line/token parser */ }
  return null;
}

function extractCandidatesFromText(text, { ext = '', binary = false } = {}) {
  const jsonHit = !binary ? tryExtractFromStructuredJson(text) : null;
  if (jsonHit) return { ...jsonHit, unresolved_names: [] };

  const symbols = [];
  const unresolvedNames = [];
  const groups = [];
  let activeGroup = null;

  const pushSym = (s) => {
    if (!s) return;
    if (!symbols.includes(s)) symbols.push(s);
    if (activeGroup && !activeGroup.symbols.includes(s)) {
      activeGroup.symbols.push(s);
    }
  };

  const lines = String(text || '').split(/\r?\n/);
  // Detect CSV / TSV table header (e.g. Eastmoney Excel/CSV export `代码,名称,最新价,涨跌幅...`)
  let codeColIdx = -1;
  let tableDelim = '';
  for (let i = 0; i < Math.min(lines.length, 10); i++) {
    const ln = lines[i].trim();
    if (!ln) continue;
    for (const delim of ['\t', ',', ';']) {
      const cols = ln.split(delim).map((c) => c.trim().replace(/^["']|["']$/g, ''));
      if (cols.length >= 3) {
        const idx = cols.findIndex((c) => /^(证券|股票|标的)?代码$|^code$|^symbol$/i.test(c));
        if (idx >= 0) {
          codeColIdx = idx;
          tableDelim = delim;
          break;
        }
      }
    }
    if (codeColIdx >= 0) break;
  }

  if (codeColIdx >= 0 && tableDelim) {
    for (const rawLine of lines) {
      const ln = rawLine.trim();
      if (!ln) continue;
      const cols = ln.split(tableDelim);
      if (cols.length <= codeColIdx) continue;
      const s = parseTokenToSymbol(cols[codeColIdx]);
      if (s) pushSym(s);
    }
    return { format: 'csv-table', symbols, groups, unresolved_names: [] };
  }

  for (const rawLine of lines) {
    const ln = rawLine.trim();
    if (!ln || ln.startsWith('#') || ln.startsWith('//') || ln.startsWith(';')) continue;

    // INI section group header `[半导体]` / `[核心持仓]`
    const secMatch = !binary && ln.match(/^\[([^\]]{1,20})\]$/);
    if (secMatch) {
      const gName = secMatch[1].trim();
      if (gName && !/^(stock|config|header|system|setting|default)/i.test(gName)) {
        activeGroup = { name: gName, symbols: [] };
        groups.push(activeGroup);
      }
      continue;
    }

    // Single-token line (`.blk` / `.ebk` / 1-code-per-line `.txt`)
    if (/^[A-Za-z0-9._^$#-]{4,14}$/.test(ln)) {
      const s = parseTokenToSymbol(ln, { strictBinary: binary });
      if (s) {
        pushSym(s);
        continue;
      }
    }

    // Multi-column row without header (e.g. `600519  贵州茅台  1531.00  +0.31%`):
    // check first 2 columns first so price/volume columns aren't mistaken for stock codes!
    const cols = ln.split(/[\t,;]+|\s{2,}/).map((c) => c.trim()).filter(Boolean);
    if (!binary && cols.length >= 3) {
      const s0 = parseTokenToSymbol(cols[0]);
      const s1 = !s0 ? parseTokenToSymbol(cols[1]) : '';
      if (s0 || s1) {
        pushSym(s0 || s1);
        continue;
      }
    }

    // Token scan across line (clipboard lists, Eastmoney `.dat` blocks, mixed text)
    const tokens = ln.match(
      /(?:0|1|116|105|106|107)[.$][A-Za-z0-9._^]{4,8}|\d{1,3}#[A-Za-z0-9._]{2,8}|(?:sh|sz|bj)\d{6}|\d{6}\.(?:SH|SS|SZ|BJ)|\d{1,5}\.HK|hk\d{4,5}|[A-Za-z]{1,6}\.US|yh_[A-Za-z0-9.^=-]{1,10}|[012]\d{6}|\d{6}|[\u4e00-\u9fa5]{2,8}(?:ETF[\u4e00-\u9fa5]{0,4}|-[A-Z]+)?|[A-Z]{2,5}/gi
    );
    if (tokens) {
      for (const tok of tokens) {
        const s = parseTokenToSymbol(tok, { strictBinary: binary });
        if (s) {
          pushSym(s);
        } else if (!binary && /^[\u4e00-\u9fa5]{2,10}/.test(tok) && unresolvedNames.length < 24) {
          if (!['自选股', '股票代码', '股票名称', '证券代码', '证券简称', '最新价', '涨跌幅', '换手率', '成交额', '总市值'].includes(tok)) {
            if (!unresolvedNames.includes(tok)) unresolvedNames.push(tok);
          }
        }
      }
    }
  }

  const detectedFmt =
    ext === '.blk' ? 'tdx-blk' :
    ext === '.ebk' ? 'em-ebk' :
    ext === '.dat' ? (binary ? 'em-binary-dat' : 'em-text-dat') :
    ext === '.sel' ? 'ths-sel' :
    ext === '.csv' ? 'csv' :
    'text';

  return {
    format: detectedFmt,
    symbols,
    groups: groups.filter((g) => g.symbols.length > 0),
    unresolved_names: unresolvedNames,
  };
}

export function parseWatchlistBuffer(rawBuf, ext = '') {
  const buf = Buffer.isBuffer(rawBuf) ? rawBuf : Buffer.from(String(rawBuf || ''), 'utf8');
  const cleanExt = String(ext || '').toLowerCase();
  const payloads = tryDecompressBuffer(buf);
  const allSyms = [];
  const allGroups = [];
  let fmt = cleanExt.replace(/^\./, '') || 'text';
  for (const pbuf of payloads) {
    const dec = decodeSingleBuffer(pbuf);
    const part = extractCandidatesFromText(dec.text, { ext: cleanExt, binary: dec.binary });
    fmt = part.format || fmt;
    for (const s of part.symbols) {
      if (!allSyms.includes(s)) allSyms.push(s);
    }
    for (const g of part.groups) allGroups.push(g);
  }
  return { format: fmt, symbols: allSyms, groups: allGroups };
}

export async function previewWatchlistImport(
  stateDir,
  { file_path = '', raw_text = '', text = '', resolve_quotes = true } = {}
) {
  let ext = '';
  let extracted = { format: 'text', symbols: [], groups: [], unresolved_names: [] };
  let sourceLabel = '粘贴文本';
  let suggestedGroup = '';

  const fp = String(file_path || '').trim();
  const effText = String(raw_text || text || '');
  if (fp) {
    const resolved = path.resolve(fp);
    if (!fs.existsSync(resolved)) {
      throw new Error(`文件不存在: ${fp}`);
    }
    ext = path.extname(resolved).toLowerCase();
    sourceLabel = path.basename(resolved);
    const baseName = path.basename(resolved, ext).trim();
    if (baseName && !/^(zxg|user|stock|watchlist|export|default)/i.test(baseName)) {
      suggestedGroup = baseName.slice(0, 12);
    }
    const parsed = parseWatchlistBuffer(fs.readFileSync(resolved), ext);
    extracted = { ...parsed, unresolved_names: [] };
    if (!suggestedGroup && parsed.groups[0]?.name) {
      suggestedGroup = parsed.groups[0].name;
    }
  } else {
    extracted = extractCandidatesFromText(effText, { ext: '', binary: false });
    if (extracted.groups[0]?.name) suggestedGroup = extracted.groups[0].name;
  }

  // Resolve up to 20 Chinese stock names in pasted text via symbol suggest
  if (resolve_quotes && !fp && extracted.unresolved_names.length > 0 && extracted.symbols.length < 100) {
    await Promise.all(
      extracted.unresolved_names.slice(0, 20).map(async (nm) => {
        try {
          const s = await resolveSymbol(nm);
          if (s && !extracted.symbols.includes(s)) extracted.symbols.push(s);
        } catch { /* ignore non-symbol words */ }
      })
    );
  }

  const candidates = extracted.symbols.slice(0, 300);
  const existingSet = new Set(loadWatchlist(stateDir));
  const qmap =
    resolve_quotes && candidates.length
      ? await fetchQuotesMap(candidates).catch(() => ({}))
      : {};

  const validItems = [];
  let rejectedCount = 0;
  for (const sym of candidates) {
    const q = qmap[sym];
    const hasLiveQuote = q && (q.last !== null || (q.name && q.name !== sym));
    if (resolve_quotes && !hasLiveQuote && extracted.format === 'em-binary-dat') {
      rejectedCount += 1;
      continue;
    }
    const inWl = existingSet.has(sym);
    validItems.push({
      symbol: sym,
      name: getCanonicalName(sym, stateDir) || q?.name || sym,
      market: q?.market || marketTagOf(sym),
      type_label: inferDirectTypeLabel(sym),
      decimals: q?.decimals ?? (isCnFundSym(sym) ? 3 : null),
      last: q?.last ?? null,
      change_pct: q?.change_pct ?? null,
      in_watchlist: inWl,
      already_in_watchlist: inWl,
    });
  }

  const newCount = validItems.filter((it) => !it.in_watchlist).length;
  const dupCount = validItems.length - newCount;
  return {
    source: sourceLabel,
    format: extracted.format,
    total: validItems.length,
    total_count: validItems.length,
    new_count: newCount,
    existing_count: dupCount,
    dup_count: dupCount,
    rejected_count: rejectedCount,
    suggested_group: suggestedGroup,
    detected_groups: extracted.groups,
    symbols: validItems.map((it) => it.symbol),
    items: validItems,
  };
}

export async function commitWatchlistImport(
  stateDir,
  { file_path = '', raw_text = '', text = '', symbols = null, target_mode = 'merge', group_name = '', resolve_quotes = true } = {}
) {
  let incoming = Array.isArray(symbols) && symbols.length ? symbols : null;
  let detectedGroups = [];
  if (!incoming) {
    const prev = await previewWatchlistImport(stateDir, {
      file_path,
      raw_text: raw_text || text,
      resolve_quotes,
    });
    incoming = prev.symbols;
    detectedGroups = prev.detected_groups || [];
  }
  const cleanIncoming = [];
  for (const s of incoming || []) {
    const norm = normalizeSync(s) || String(s || '').trim();
    if (norm && !cleanIncoming.includes(norm)) cleanIncoming.push(norm);
  }
  if (!cleanIncoming.length) {
    throw new Error('未识别到可导入的有效证券代码');
  }

  const curWl = loadWatchlist(stateDir);
  const curSet = new Set(curWl);
  const addedCount = cleanIncoming.filter((s) => !curSet.has(s)).length;
  const nextWl =
    target_mode === 'replace'
      ? cleanIncoming
      : [...cleanIncoming, ...curWl.filter((s) => !cleanIncoming.includes(s))];
  const savedWl = saveWatchlist(stateDir, nextWl);

  let groups = loadWatchlistGroups(stateDir);
  let activeGroupId = null;
  const trimmedGrp = String(group_name || '').trim();
  if (target_mode === 'group' || trimmedGrp) {
    const gnm = trimmedGrp || '导入';
    const existingGrp = groups.find((g) => g.name === gnm);
    if (existingGrp) {
      existingGrp.symbols = [...new Set([...cleanIncoming, ...existingGrp.symbols])];
      activeGroupId = existingGrp.id;
    } else {
      activeGroupId = `grp_${Date.now() % 100000}`;
      groups.push({ id: activeGroupId, name: gnm, symbols: cleanIncoming });
    }
    groups = saveWatchlistGroups(stateDir, groups);
  } else if (detectedGroups.length > 0) {
    for (const dg of detectedGroups) {
      const validGSyms = dg.symbols.filter((s) => savedWl.includes(s));
      if (!validGSyms.length) continue;
      const ex = groups.find((g) => g.name === dg.name);
      if (ex) {
        ex.symbols = [...new Set([...validGSyms, ...ex.symbols])];
      } else {
        groups.push({
          id: `grp_${Date.now() % 100000}_${groups.length}`,
          name: dg.name,
          symbols: validGSyms,
        });
      }
    }
    groups = saveWatchlistGroups(stateDir, groups);
  }

  const qmap = resolve_quotes ? await fetchQuotesMap(savedWl).catch(() => ({})) : {};
  return {
    imported_count: cleanIncoming.length,
    added_count: addedCount,
    total_watchlist: savedWl.length,
    group_id: activeGroupId,
    active_group_id: activeGroupId,
    watchlist_groups: groups,
    watchlist: savedWl.map((s) => qmap[s] || { symbol: s, name: getCanonicalName(s, stateDir) || s, market: marketTagOf(s) }),
  };
}

function symbolToTdxBlkLine(sym) {
  if (/^sh\d{6}$/.test(sym)) return `1${sym.slice(2)}`;
  if (/^sz\d{6}$/.test(sym)) return `0${sym.slice(2)}`;
  if (/^bj\d{6}$/.test(sym)) return `2${sym.slice(2)}`;
  if (/^hk\d{5}$/.test(sym)) return `31#${sym.slice(2)}`;
  if (sym.startsWith('yh_')) return `74#${sym.slice(3)}`;
  return sym;
}

function symbolToStandardCode(sym) {
  if (/^sh\d{6}$/.test(sym)) return `${sym.slice(2)}.SH`;
  if (/^sz\d{6}$/.test(sym)) return `${sym.slice(2)}.SZ`;
  if (/^bj\d{6}$/.test(sym)) return `${sym.slice(2)}.BJ`;
  if (/^hk\d{5}$/.test(sym)) return `${sym.slice(2)}.HK`;
  if (sym.startsWith('yh_')) return `${sym.slice(3)}.US`;
  return sym;
}

function symbolToEmSecid(sym) {
  if (/^sh\d{6}$/.test(sym)) return `1.${sym.slice(2)}`;
  if (/^(sz|bj)\d{6}$/.test(sym)) return `0.${sym.slice(2)}`;
  if (/^hk\d{5}$/.test(sym)) return `116.${sym.slice(2)}`;
  if (sym.startsWith('yh_')) return `105.${sym.slice(3)}`;
  return sym;
}

export async function exportWatchlistToFile(
  stateDir,
  { file_path = '', format = '', group_id = '', resolve_quotes = true } = {}
) {
  const fp = String(file_path || '').trim();
  const resolved = fp ? path.resolve(fp) : '';
  if (resolved) ensureDir(path.dirname(resolved));
  const ext = resolved ? path.extname(resolved).toLowerCase() : '';
  const effFmt =
    format ||
    (ext === '.ebk' ? 'ebk' :
     ext === '.blk' ? 'blk' :
     ext === '.dat' ? 'dat' :
     ext === '.csv' ? 'csv' : 'txt');

  const fullWl = loadWatchlist(stateDir);
  const groups = loadWatchlistGroups(stateDir);
  const targetGrp = group_id ? groups.find((g) => g.id === String(group_id)) : null;
  const wl = targetGrp && Array.isArray(targetGrp.symbols) ? targetGrp.symbols : fullWl;

  let content = '';
  if (effFmt === 'blk' || effFmt === 'ebk') {
    content = wl.map(symbolToTdxBlkLine).join('\r\n') + '\r\n';
  } else if (effFmt === 'dat') {
    const payload = {
      schema: 'egaf-market-watchlist-v1',
      exported_at: new Date().toISOString(),
      secids: wl.map(symbolToEmSecid),
      symbols: wl,
      groups,
    };
    content = JSON.stringify(payload, null, 2) + '\n';
  } else if (effFmt === 'csv') {
    const qmap = resolve_quotes && wl.length ? await fetchQuotesMap(wl).catch(() => ({})) : {};
    const grpMap = new Map();
    for (const g of groups) {
      for (const s of g.symbols || []) {
        const prev = grpMap.get(s) || [];
        prev.push(g.name);
        grpMap.set(s, prev);
      }
    }
    const rows = ['\uFEFF代码,名称,市场,类型,最新价,涨跌幅%,所属分组'];
    for (const s of wl) {
      const q = qmap[s];
      const nm = String(getCanonicalName(s, stateDir) || q?.name || s).replace(/,/g, ' ');
      const mkt = q?.market || marketTagOf(s);
      const tp = inferDirectTypeLabel(s);
      const px = q?.last ?? '';
      const pct = q?.change_pct ?? '';
      const gs = (grpMap.get(s) || []).join('/');
      rows.push(`${symbolToStandardCode(s)},${nm},${mkt},${tp},${px},${pct},${gs}`);
    }
    content = rows.join('\r\n') + '\r\n';
  } else {
    content = wl.map(symbolToStandardCode).join('\n') + '\n';
  }

  if (resolved) {
    fs.writeFileSync(resolved, content, 'utf8');
  }

  return {
    path: resolved,
    file_path: resolved,
    format: effFmt,
    count: wl.length,
    content,
  };
}
