// Real broker holdings valuation, isolated paper trading engine & alert quote evaluator.
import fs from 'node:fs';
import { toNum, roundN, nowStamp } from './http.mjs';
import {
  migrateLegacyRealHoldingsIfNeeded, listRealTxns, insertRealTxn, deleteRealTxn,
  deleteRealTxnsBySymbol, clearAllRealTxns, listExistingDedupKeys,
  upsertDailyNav, listDailyNav,
} from './storage.mjs';
import { evaluatePriceAlerts } from './alerts-engine.mjs';
import { normalizeSync, resolveSymbol, marketTagOf, inferMultiplier } from './symbols.mjs';
import {
  loadRealHoldingsRaw, saveRealHoldingsRaw, loadLedger, saveLedger,
} from './state-files.mjs';
import { fetchQuotesMap, fetchF5Snapshot } from './quotes.mjs';
import { readBrokerCredentials, toLongPortSymbol, longPortRequest } from './broker-adapter.mjs';

function evaluateAlertsAgainstQuotes(stateDir, quotesMap) {
  return evaluatePriceAlerts(stateDir, quotesMap);
}

const VALID_TXN_ACTIONS = new Set(['init', 'buy', 'sell', 'dividend', 'split', 'deposit', 'withdraw']);

function rebuildHoldingsFromTxns(txns) {
  const posMap = new Map();
  const realizedBySym = new Map();
  let cashCny = 0;
  let totalFees = 0;

  for (const t of txns || []) {
    const act = String(t.action || 'buy').toLowerCase();
    const sym = String(t.symbol || '').trim();
    const qty = Math.max(0, toNum(t.qty, 0) || 0);
    const price = Math.max(0, toNum(t.price, 0) || 0);
    const fee = Math.max(0, toNum(t.fee, 0) || 0);
    const cashDelta = toNum(t.cash_delta, 0) || 0;
    const splitRatio = toNum(t.split_ratio, 1) || 1;
    totalFees += fee;

    if (act === 'deposit') {
      cashCny += Math.abs(cashDelta || price || qty);
      continue;
    }
    if (act === 'withdraw') {
      cashCny -= Math.abs(cashDelta || price || qty);
      continue;
    }
    if (!sym) continue;

    let cur = posMap.get(sym);
    if (!cur) {
      cur = {
        symbol: sym,
        name: t.name || '',
        market: t.market || marketTagOf(sym),
        qty: 0,
        cost: 0,
        note: t.note || '',
      };
      posMap.set(sym, cur);
    }
    if (t.name && !cur.name) cur.name = t.name;
    if (t.note) cur.note = t.note;

    if (act === 'init' || act === 'buy') {
      if (qty > 0) {
        const prevCostTot = cur.qty * cur.cost;
        const addCostTot = qty * price + (act === 'buy' ? fee : 0);
        const nextQty = cur.qty + qty;
        cur.cost = nextQty > 0 ? roundN((prevCostTot + addCostTot) / nextQty, 4) : 0;
        cur.qty = roundN(nextQty, 4);
        if (act === 'buy') cashCny -= qty * price + fee;
      }
    } else if (act === 'sell') {
      const sellQty = Math.min(cur.qty, qty);
      if (sellQty > 0) {
        const pnl = (price - cur.cost) * sellQty - fee;
        realizedBySym.set(sym, (realizedBySym.get(sym) || 0) + pnl);
        cur.qty = roundN(Math.max(0, cur.qty - sellQty), 4);
        cashCny += sellQty * price - fee;
      }
    } else if (act === 'dividend') {
      const divAmt = Math.abs(cashDelta) > 0 ? Math.abs(cashDelta) : qty > 0 && price > 0 ? qty * price : Math.abs(price);
      if (divAmt > 0) {
        realizedBySym.set(sym, (realizedBySym.get(sym) || 0) + divAmt - fee);
        cashCny += divAmt - fee;
      }
    } else if (act === 'split') {
      if (splitRatio > 0 && cur.qty > 0) {
        cur.qty = roundN(cur.qty * splitRatio, 4);
        cur.cost = roundN(cur.cost / splitRatio, 4);
      }
    }
  }

  const active = [];
  for (const h of posMap.values()) {
    if (h.qty > 1e-6) active.push(h);
  }
  return {
    holdings: active,
    realizedBySym,
    cash_cny: roundN(cashCny, 2),
    total_fees: roundN(totalFees, 2),
  };
}

function mirrorHoldingsToLegacyJson(stateDir) {
  const txns = listRealTxns(stateDir);
  const { holdings } = rebuildHoldingsFromTxns(txns);
  saveRealHoldingsRaw(
    stateDir,
    holdings.map((h) => ({
      symbol: h.symbol,
      name: h.name || '',
      qty: h.qty,
      cost: h.cost,
      note: h.note || '',
    }))
  );
}

function computeNavRiskMetrics(navSeries) {
  if (!Array.isArray(navSeries) || navSeries.length < 2) {
    return { max_drawdown_pct: 0, sharpe_ratio: null };
  }
  let peak = -Infinity;
  let maxDd = 0;
  const rets = [];
  for (let i = 0; i < navSeries.length; i++) {
    const nv = toNum(navSeries[i].nav, 1.0);
    if (nv > peak) peak = nv;
    if (peak > 0) {
      const dd = ((nv - peak) / peak) * 100;
      if (dd < maxDd) maxDd = dd;
    }
    if (i > 0) {
      const prev = toNum(navSeries[i - 1].nav, 1.0);
      if (prev > 0) rets.push((nv - prev) / prev);
    }
  }
  let sharpe = null;
  if (rets.length >= 5) {
    const mean = rets.reduce((a, b) => a + b, 0) / rets.length;
    const varSum = rets.reduce((a, r) => a + (r - mean) ** 2, 0) / rets.length;
    const sd = Math.sqrt(varSum);
    if (sd > 1e-8) {
      sharpe = roundN((mean / sd) * Math.sqrt(252), 2);
    }
  }
  return {
    max_drawdown_pct: roundN(maxDd, 2),
    sharpe_ratio: sharpe,
  };
}

async function buildRealHoldingsSnapshot(stateDir) {
  const legacyRaw = loadRealHoldingsRaw(stateDir);
  migrateLegacyRealHoldingsIfNeeded(stateDir, legacyRaw);
  const txns = listRealTxns(stateDir);
  const rebuilt = txns.length
    ? rebuildHoldingsFromTxns(txns)
    : { holdings: legacyRaw, realizedBySym: new Map(), cash_cny: 0, total_fees: 0 };
  const raw = rebuilt.holdings;
  const navHist0 = listDailyNav(stateDir, 180);

  if (!raw.length && !txns.length) {
    return {
      count: 0,
      total_value_cny: 0,
      total_cost_cny: 0,
      today_pnl_cny: 0,
      today_pct: 0,
      total_pnl_cny: 0,
      total_return_pct: 0,
      realized_pnl_cny: 0,
      cash_cny: 0,
      total_fees_cny: 0,
      nav: 1.0,
      max_drawdown_pct: 0,
      sharpe_ratio: null,
      top_weight_pct: 0,
      concentration_warning: false,
      fx_usdcny: 7.18,
      fx_hkdcny: 0.92,
      items: [],
      industries: [],
      currencies: [],
      nav_series: navHist0,
      txns: [],
      txns_count: 0,
    };
  }

  const allSyms = [
    ...new Set([
      ...raw.map((r) => r.symbol),
      ...rebuilt.realizedBySym.keys(),
      'yh_USDCNH=X',
      'sh000300',
      'yh_^GSPC',
    ]),
  ];
  const qmap = await fetchQuotesMap(allSyms).catch(() => ({}));
  const usdRate = toNum(qmap['yh_USDCNH=X']?.last) || 7.18;
  const hkdRate = roundN(usdRate / 7.78, 4);
  const fxForSym = (sym, mkt) => {
    const m = mkt || marketTagOf(sym);
    if (m === 'US') return { currency: 'USD', fx: usdRate };
    if (m === 'HK') return { currency: 'HKD', fx: hkdRate };
    return { currency: 'CNY', fx: 1.0 };
  };

  let totalValCny = 0;
  let totalCostCny = 0;
  let todayPnlCny = 0;
  let realizedPnlCny = 0;
  for (const [rsym, rpnl] of rebuilt.realizedBySym.entries()) {
    const { fx } = fxForSym(rsym);
    realizedPnlCny += rpnl * fx;
  }

  const enriched = raw.map((it) => {
    const q = qmap[it.symbol] || {};
    const mkt = q.market || it.market || marketTagOf(it.symbol);
    const { currency, fx } = fxForSym(it.symbol, mkt);
    const last = toNum(q.last) ?? it.cost;
    const prev = toNum(q.prev_close) ?? last;
    const chgPct = toNum(q.change_pct) ?? (prev > 0 ? ((last - prev) / prev) * 100 : 0);
    const valNative = last * it.qty;
    const costNative = it.cost * it.qty;
    const valCny = valNative * fx;
    const costCny = costNative * fx;
    const dayPnlCny = (last - prev) * it.qty * fx;
    const totPnlCny = valCny - costCny;
    const retPct = costNative > 0 ? ((valNative - costNative) / costNative) * 100 : 0;
    totalValCny += valCny;
    totalCostCny += costCny;
    todayPnlCny += dayPnlCny;
    return {
      symbol: it.symbol,
      code: it.symbol.replace(/^(sh|sz|bj|hk|yh_|hf_|nf_)/i, ''),
      name: q.name || it.name || it.symbol,
      market: mkt,
      currency,
      fx: roundN(fx, 4),
      qty: it.qty,
      cost: it.cost,
      last: roundN(last, 4),
      change_pct: roundN(chgPct, 2),
      value_cny: roundN(valCny, 2),
      cost_cny: roundN(costCny, 2),
      today_pnl_cny: roundN(dayPnlCny, 2),
      pnl_cny: roundN(totPnlCny, 2),
      pnl_pct: roundN(retPct, 2),
      note: it.note || '',
    };
  });

  enriched.sort((a, b) => b.value_cny - a.value_cny);
  let topWeight = 0;
  const mktBuckets = new Map();
  const ccyBuckets = new Map();
  for (const row of enriched) {
    row.weight_pct = totalValCny > 0 ? roundN((row.value_cny / totalValCny) * 100, 1) : 0;
    if (row.weight_pct > topWeight) topWeight = row.weight_pct;
    const bkey = row.market === 'US' ? '美股资产' : row.market === 'HK' ? '港股资产' : '沪深A股/ETF';
    mktBuckets.set(bkey, (mktBuckets.get(bkey) || 0) + row.value_cny);
    ccyBuckets.set(row.currency, (ccyBuckets.get(row.currency) || 0) + row.value_cny);
  }
  const industries = [...mktBuckets.entries()]
    .map(([name, val]) => ({
      name,
      value_cny: roundN(val, 2),
      weight_pct: totalValCny > 0 ? roundN((val / totalValCny) * 100, 1) : 0,
    }))
    .sort((a, b) => b.value_cny - a.value_cny);
  const currencies = [...ccyBuckets.entries()]
    .map(([name, val]) => ({
      name,
      value_cny: roundN(val, 2),
      weight_pct: totalValCny > 0 ? roundN((val / totalValCny) * 100, 1) : 0,
    }))
    .sort((a, b) => b.value_cny - a.value_cny);

  const unrealizedPnlCny = totalValCny - totalCostCny;
  const totalReturnPct = totalCostCny > 0 ? ((unrealizedPnlCny + realizedPnlCny) / totalCostCny) * 100 : 0;
  const nav = roundN(1.0 + totalReturnPct / 100, 4);
  const todayStr = nowStamp().slice(0, 10);
  if (totalValCny > 0 || Math.abs(rebuilt.cash_cny) > 0) {
    upsertDailyNav(stateDir, {
      date: todayStr,
      total_value_cny: roundN(totalValCny, 2),
      total_cost_cny: roundN(totalCostCny, 2),
      cash_cny: rebuilt.cash_cny,
      realized_pnl_cny: roundN(realizedPnlCny, 2),
      unrealized_pnl_cny: roundN(unrealizedPnlCny, 2),
      nav,
      bench_hs300: toNum(qmap['sh000300']?.last),
      bench_sp500: toNum(qmap['yh_^GSPC']?.last),
    });
  }
  const navSeries = listDailyNav(stateDir, 180);
  const riskMetrics = computeNavRiskMetrics(navSeries);
  const prevValCny = totalValCny - todayPnlCny;

  return {
    count: enriched.length,
    total_value_cny: roundN(totalValCny, 2),
    total_cost_cny: roundN(totalCostCny, 2),
    today_pnl_cny: roundN(todayPnlCny, 2),
    today_pct: prevValCny > 0 ? roundN((todayPnlCny / prevValCny) * 100, 2) : 0,
    total_pnl_cny: roundN(unrealizedPnlCny, 2),
    total_return_pct: roundN(totalCostCny > 0 ? (unrealizedPnlCny / totalCostCny) * 100 : 0, 2),
    realized_pnl_cny: roundN(realizedPnlCny, 2),
    cash_cny: rebuilt.cash_cny,
    total_fees_cny: rebuilt.total_fees,
    nav,
    max_drawdown_pct: riskMetrics.max_drawdown_pct,
    sharpe_ratio: riskMetrics.sharpe_ratio,
    top_weight_pct: topWeight,
    concentration_warning: topWeight > 35.0,
    fx_usdcny: roundN(usdRate, 4),
    fx_hkdcny: roundN(hkdRate, 4),
    items: enriched,
    industries,
    currencies,
    nav_series: navSeries,
    txns: txns.slice().reverse().slice(0, 120),
    txns_count: txns.length,
  };
}

async function addRealTxn(stateDir, params) {
  const action = String(params.action || 'buy').toLowerCase();
  if (!VALID_TXN_ACTIONS.has(action)) {
    throw new Error(`不支持的流水类型: ${action}`);
  }
  const isCashOnly = action === 'deposit' || action === 'withdraw';
  const sym = isCashOnly ? '' : await resolveSymbol(params.symbol);
  if (!isCashOnly && !sym) throw new Error('标的代码无效');
  const date = String(params.date || nowStamp().slice(0, 10)).slice(0, 10);
  const qty = Math.max(0, toNum(params.qty, 0) || 0);
  const price = Math.max(0, toNum(params.price, 0) || 0);
  const fee = Math.max(0, toNum(params.fee, 0) || 0);
  const splitRatio = Math.max(0.01, toNum(params.split_ratio, 1) || 1);
  const cashDelta = toNum(params.cash_delta, 0) || 0;
  if ((action === 'buy' || action === 'sell' || action === 'init') && qty <= 0) {
    throw new Error('交易数量必须大于 0');
  }
  let name = String(params.name || '').trim();
  if (!name && sym) {
    const qm = await fetchQuotesMap([sym]).catch(() => ({}));
    name = qm[sym]?.name || '';
  }
  insertRealTxn(stateDir, {
    date,
    ts: `${date} ${nowStamp().slice(11, 19)}`,
    symbol: sym,
    name,
    market: sym ? marketTagOf(sym) : 'CN',
    action,
    qty,
    price,
    fee,
    cash_delta: cashDelta,
    split_ratio: splitRatio,
    note: String(params.note || ''),
    dedup_key: params.dedup_key || null,
  });
  mirrorHoldingsToLegacyJson(stateDir);
  return await buildRealHoldingsSnapshot(stateDir);
}

async function removeRealTxn(stateDir, id) {
  deleteRealTxn(stateDir, id);
  mirrorHoldingsToLegacyJson(stateDir);
  return await buildRealHoldingsSnapshot(stateDir);
}

async function upsertRealHoldingCompat(stateDir, params) {
  const sym = await resolveSymbol(params.symbol);
  const qty = toNum(params.qty, 0);
  const cost = toNum(params.cost, 0);
  if (!qty || qty <= 0) throw new Error('持仓数量必须大于 0');
  if (cost === null || cost < 0) throw new Error('成本价无效');
  const legacyRaw = loadRealHoldingsRaw(stateDir);
  migrateLegacyRealHoldingsIfNeeded(stateDir, legacyRaw);
  const qm = await fetchQuotesMap([sym]).catch(() => ({}));
  const nm = String(params.name || qm[sym]?.name || '');
  const note = String(params.note ?? '');
  deleteRealTxnsBySymbol(stateDir, sym);
  insertRealTxn(stateDir, {
    id: `INIT-${sym}-${Date.now() % 100000}`,
    date: nowStamp().slice(0, 10),
    ts: nowStamp(),
    symbol: sym,
    name: nm,
    market: marketTagOf(sym),
    action: 'init',
    qty,
    price: cost,
    fee: 0,
    note,
  });
  mirrorHoldingsToLegacyJson(stateDir);
  return await buildRealHoldingsSnapshot(stateDir);
}

async function deleteRealHoldingCompat(stateDir, rawSymbol) {
  const sym = normalizeSync(rawSymbol) || String(rawSymbol || '').trim();
  const legacyRaw = loadRealHoldingsRaw(stateDir);
  migrateLegacyRealHoldingsIfNeeded(stateDir, legacyRaw);
  deleteRealTxnsBySymbol(stateDir, sym);
  mirrorHoldingsToLegacyJson(stateDir);
  return await buildRealHoldingsSnapshot(stateDir);
}

async function replaceAllRealHoldingsCompat(stateDir, items) {
  clearAllRealTxns(stateDir);
  const today = nowStamp().slice(0, 10);
  const seen = new Set();
  for (let i = 0; i < (items || []).length; i++) {
    const it = items[i];
    try {
      const sym = await resolveSymbol(it.symbol);
      const qty = toNum(it.qty, 0);
      const cost = toNum(it.cost, 0);
      if (!sym || qty <= 0 || cost < 0 || seen.has(sym)) continue;
      seen.add(sym);
      insertRealTxn(stateDir, {
        id: `INIT-${sym}-${i}`,
        date: today,
        ts: `${today} 09:30:00`,
        symbol: sym,
        name: String(it.name || ''),
        market: marketTagOf(sym),
        action: 'init',
        qty,
        price: cost,
        fee: 0,
        note: String(it.note || ''),
      });
    } catch { /* skip invalid */ }
  }
  mirrorHoldingsToLegacyJson(stateDir);
  return await buildRealHoldingsSnapshot(stateDir);
}

function splitCsvLine(line, delim) {
  const out = [];
  let cur = '';
  let inQ = false;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (ch === '"') {
      if (inQ && line[i + 1] === '"') {
        cur += '"';
        i++;
      } else {
        inQ = !inQ;
      }
    } else if (ch === delim && !inQ) {
      out.push(cur.trim());
      cur = '';
    } else {
      cur += ch;
    }
  }
  out.push(cur.trim());
  return out;
}

function normalizeCsvAction(raw) {
  const s = String(raw || '').trim().toLowerCase();
  if (/^(buy|b|long)$/.test(s) || /买入|申购/.test(s)) return 'buy';
  if (/^(sell|s|short)$/.test(s) || /卖出|赎回/.test(s)) return 'sell';
  if (/^(div|dividend)$/.test(s) || /分红|红利|派息/.test(s)) return 'dividend';
  if (/^(split)$/.test(s) || /送股|转增|拆股|合股/.test(s)) return 'split';
  if (/^(init|opening)$/.test(s) || /期初|初始/.test(s)) return 'init';
  if (/^(deposit|in)$/.test(s) || /转入|入金|存入/.test(s)) return 'deposit';
  if (/^(withdraw|out)$/.test(s) || /转出|出金|取出/.test(s)) return 'withdraw';
  return 'buy';
}

function parseBrokerCsv(csvText) {
  const clean = String(csvText || '').replace(/^\uFEFF/, '');
  const lines = clean.split(/\r?\n/).map((l) => l.trim()).filter(Boolean);
  if (!lines.length) return [];
  const delim = lines[0].includes('\t') ? '\t' : ',';
  const hdr = splitCsvLine(lines[0], delim).map((h) => h.toLowerCase().replace(/\s+/g, ''));
  const findCol = (pats) => hdr.findIndex((h) => pats.some((p) => p.test(h)));

  const hasHeader = hdr.some((h) =>
    /date|symbol|code|action|qty|price|日期|代码|标的|方向|操作|数量|价格|成交/.test(h)
  );
  const cDate = hasHeader ? findCol([/^date$/, /日期|时间/]) : 0;
  const cSym = hasHeader ? findCol([/^symbol$/, /^code$/, /代码|标的/]) : 1;
  const cName = hasHeader ? findCol([/^name$/, /名称|简称/]) : -1;
  const cAct = hasHeader ? findCol([/^action$/, /^side$/, /方向|操作|买卖|业务/]) : 2;
  const cQty = hasHeader ? findCol([/^qty$/, /^quantity$/, /^shares$/, /数量|股数/]) : 3;
  const cPrice = hasHeader ? findCol([/^price$/, /^cost$/, /价格|均价|成交价|成本/]) : 4;
  const cFee = hasHeader ? findCol([/^fee$/, /^commission$/, /手续费|佣金|费用|税费/]) : 5;
  const cSplit = hasHeader ? findCol([/^split/, /拆|比例/]) : -1;
  const cNote = hasHeader ? findCol([/^note$/, /^memo$/, /备注|说明/]) : 6;

  const startRow = hasHeader ? 1 : 0;
  const out = [];
  for (let i = startRow; i < lines.length; i++) {
    const cols = splitCsvLine(lines[i], delim);
    if (cols.length < 3) continue;
    let rawDate = cDate >= 0 ? cols[cDate] || '' : '';
    if (/^\d{8}$/.test(rawDate)) {
      rawDate = `${rawDate.slice(0, 4)}-${rawDate.slice(4, 6)}-${rawDate.slice(6, 8)}`;
    } else if (/^\d{4}\/\d{1,2}\/\d{1,2}/.test(rawDate)) {
      const [y, mo, da] = rawDate.slice(0, 10).split('/');
      rawDate = `${y}-${mo.padStart(2, '0')}-${da.padStart(2, '0')}`;
    } else if (rawDate.length >= 10 && /^\d{4}-\d{2}-\d{2}/.test(rawDate)) {
      rawDate = rawDate.slice(0, 10);
    } else {
      rawDate = nowStamp().slice(0, 10);
    }
    const rawSym = cSym >= 0 ? cols[cSym] || '' : '';
    const name = cName >= 0 ? cols[cName] || '' : '';
    const action = normalizeCsvAction(cAct >= 0 ? cols[cAct] : 'buy');
    const qty = Math.abs(toNum(cQty >= 0 ? cols[cQty] : 0, 0) || 0);
    const price = Math.abs(toNum(cPrice >= 0 ? cols[cPrice] : 0, 0) || 0);
    const fee = Math.abs(toNum(cFee >= 0 ? cols[cFee] : 0, 0) || 0);
    const splitRatio = cSplit >= 0 ? Math.max(0.01, toNum(cols[cSplit], 1) || 1) : 1;
    const note = cNote >= 0 ? cols[cNote] || '' : '';
    out.push({
      line: i + 1,
      date: rawDate,
      raw_symbol: rawSym,
      symbol: normalizeSync(rawSym) || rawSym,
      name,
      action,
      qty,
      price,
      fee,
      split_ratio: splitRatio,
      note,
    });
  }
  return out;
}

async function previewBrokerCsv(stateDir, csvText, filePath = '') {
  const rawText = filePath ? fs.readFileSync(filePath, 'utf8') : String(csvText || '');
  const parsed = parseBrokerCsv(rawText);
  const existingKeys = listExistingDedupKeys(stateDir);
  const seenInBatch = new Set();
  const rows = [];
  let validCount = 0;
  let dupCount = 0;
  let errorCount = 0;

  for (const r of parsed) {
    let sym = r.symbol;
    let err = '';
    const isCash = r.action === 'deposit' || r.action === 'withdraw';
    if (!isCash) {
      if (!sym) {
        err = '缺少代码';
      } else if (!/^(sh|sz|bj|hk|yh_|hf_|nf_)/.test(sym)) {
        try { sym = await resolveSymbol(sym); } catch { err = `无法识别代码 ${r.raw_symbol}`; }
      }
      if (!err && ['init', 'buy', 'sell'].includes(r.action) && r.qty <= 0) {
        err = '数量需大于 0';
      }
    }
    const dedupKey = `csv:${r.date}:${sym}:${r.action}:${r.qty}:${r.price}:${r.fee}:${r.line}`;
    const isDup = !err && (existingKeys.has(dedupKey) || seenInBatch.has(dedupKey));
    if (!err && !isDup) seenInBatch.add(dedupKey);
    const status = err ? 'error' : isDup ? 'duplicate' : 'valid';
    if (status === 'valid') validCount++;
    else if (status === 'duplicate') dupCount++;
    else errorCount++;
    rows.push({
      ...r,
      symbol: sym,
      market: sym ? marketTagOf(sym) : 'CN',
      dedup_key: dedupKey,
      status,
      error: err,
    });
  }
  return { rows, total: rows.length, valid_count: validCount, dup_count: dupCount, error_count: errorCount };
}

async function importBrokerCsv(stateDir, csvText, filePath = '') {
  const prev = await previewBrokerCsv(stateDir, csvText, filePath);
  let imported = 0;
  let skipped = 0;
  for (const r of prev.rows) {
    if (r.status !== 'valid') {
      skipped++;
      continue;
    }
    const res = insertRealTxn(stateDir, {
      date: r.date,
      ts: `${r.date} 15:00:00`,
      symbol: r.symbol,
      name: r.name,
      market: r.market,
      action: r.action,
      qty: r.qty,
      price: r.price,
      fee: r.fee,
      split_ratio: r.split_ratio,
      note: r.note,
      dedup_key: r.dedup_key,
    });
    if (res.inserted) imported++;
    else skipped++;
  }
  mirrorHoldingsToLegacyJson(stateDir);
  const snapshot = await buildRealHoldingsSnapshot(stateDir);
  return { imported, skipped, errors: prev.error_count, snapshot };
}

function exportRealPortfolioCsv(stateDir, filePath = '') {
  const txns = listRealTxns(stateDir);
  const esc = (v) => {
    const s = String(v ?? '');
    return /[,"\r\n]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
  };
  const lines = ['date,symbol,name,market,action,qty,price,fee,split_ratio,note'];
  for (const t of txns) {
    lines.push(
      [t.date, t.symbol, t.name, t.market, t.action, t.qty, t.price, t.fee, t.split_ratio, t.note]
        .map(esc)
        .join(',')
    );
  }
  const csv = `${lines.join('\n')}\n`;
  if (filePath) {
    fs.writeFileSync(filePath, csv, 'utf8');
  }
  return { path: filePath || '', rows_count: txns.length, csv };
}


async function buildPortfolioSnapshot(stateDir) {
  const creds = readBrokerCredentials(stateDir);
  const ledger = loadLedger(stateDir);
  const syms = [
    ...ledger.positions.map((p) => p.symbol),
    ...ledger.plans.map((p) => p.symbol),
  ].filter(Boolean);
  const qmap = syms.length ? await fetchQuotesMap(syms) : {};

  let totalMktValue = 0;
  let totalUnrealized = 0;
  let totalStopRisk = 0;
  const positions = ledger.positions.map((p) => {
    const q = qmap[p.symbol] || {};
    const last = toNum(q.last) ?? toNum(p.last) ?? p.entry;
    const mult = toNum(p.multiplier, 1);
    const sign = p.side === 'short' ? -1 : 1;
    const pnl = roundN((last - p.entry) * p.qty * mult * sign, 2);
    const pnlPct = p.entry > 0 ? roundN(((last - p.entry) / p.entry) * 100 * sign, 2) : 0;
    const mktVal = roundN(last * p.qty * mult, 2);
    const stopRisk =
      p.stop !== null && p.stop !== undefined
        ? roundN((p.stop - p.entry) * p.qty * mult * sign, 2)
        : null;
    totalMktValue += mktVal;
    totalUnrealized += pnl;
    if (stopRisk !== null) totalStopRisk += stopRisk;
    const rules = marketTradeRules(p.symbol);
    const today = nowStamp().slice(0, 10);
    const locked = rules.t1 && p.side === 'long' && p.t0_date === today ? toNum(p.t0_locked_qty, 0) : 0;
    const sellableQty = Math.max(0, roundN(p.qty - locked, 4));
    return {
      ...p,
      name: q.name || p.name || p.symbol,
      last,
      sellable_qty: sellableQty,
      t1_locked: locked > 0,
      market_value: mktVal,
      pnl,
      pnl_pct: pnlPct,
      stop_risk: stopRisk,
    };
  });

  const plans = ledger.plans.map((pl) => {
    const q = qmap[pl.symbol] || {};
    const last = toNum(q.last);
    const distPct = last && pl.trigger ? roundN(((pl.trigger - last) / last) * 100, 2) : null;
    const triggered =
      last !== null &&
      pl.trigger &&
      ((pl.side !== 'short' && last <= pl.trigger) || (pl.side === 'short' && last >= pl.trigger));
    return {
      ...pl,
      name: q.name || pl.name || pl.symbol,
      last,
      dist_pct: distPct,
      triggered,
    };
  });

  const realizedPnl = ledger.trades.reduce((acc, t) => acc + (toNum(t.pnl, 0) || 0), 0);
  const wins = ledger.trades.filter((t) => toNum(t.pnl, 0) > 0).length;
  let brokerAccount = null;
  if (creds.mode === 'longport' && creds.configured) {
    try {
      const [acct, stk, orders] = await Promise.all([
        longPortRequest(creds, 'GET', '/v1/asset/account'),
        longPortRequest(creds, 'GET', '/v1/asset/stock'),
        longPortRequest(creds, 'GET', '/v1/trade/order/today').catch(() => ({ orders: [] })),
      ]);
      brokerAccount = { account: acct, stock: stk, orders: orders?.orders || [] };
    } catch (err) {
      brokerAccount = { error: err.message };
    }
  }

  return {
    mode: creds.mode,
    broker_configured: creds.configured,
    broker_account: brokerAccount,
    cash: roundN(ledger.cash, 2),
    equity: roundN(ledger.cash + totalMktValue, 2),
    market_value: roundN(totalMktValue, 2),
    unrealized_pnl: roundN(totalUnrealized, 2),
    realized_pnl: roundN(realizedPnl, 2),
    stop_risk: roundN(totalStopRisk, 2),
    win_rate: ledger.trades.length ? roundN((wins / ledger.trades.length) * 100, 1) : null,
    positions,
    plans,
    trades: ledger.trades.slice().reverse().slice(0, 60),
  };
}

function marketTradeRules(sym) {
  const s = String(sym || '');
  const isCnEtf = /^(sh51|sh56|sh58|sz15|sz16)\d{4}$/.test(s);
  const isStar = /^sh688\d{3}$/.test(s);
  const isCnStock = /^(sh|sz|bj)\d{6}$/.test(s) && !/^sh000|^sz399|^bj899/.test(s) && !isCnEtf;
  if (isStar) {
    return { lot: 1, min_qty: 200, t1: true, stamp_sell: 0.0005, comm_rate: 0.00025, comm_min: 5, transfer_rate: 0.00001 };
  }
  if (isCnStock) {
    return { lot: 100, min_qty: 100, t1: true, stamp_sell: 0.0005, comm_rate: 0.00025, comm_min: 5, transfer_rate: 0.00001 };
  }
  if (isCnEtf) {
    return { lot: 100, min_qty: 100, t1: false, stamp_sell: 0, comm_rate: 0.00025, comm_min: 5, transfer_rate: 0 };
  }
  if (/^hk\d{5}$/.test(s)) {
    return { lot: 100, min_qty: 100, t1: false, stamp_sell: 0.001, comm_rate: 0.0003, comm_min: 15, transfer_rate: 0 };
  }
  return { lot: 1, min_qty: 1, t1: false, stamp_sell: 0, comm_rate: 0.0002, comm_min: 1, transfer_rate: 0 };
}

function estimateOrderFees(sym, isSell, notional) {
  const r = marketTradeRules(sym);
  const n = Math.max(0, Number(notional) || 0);
  if (n <= 0) return { commission: 0, stamp_duty: 0, transfer_fee: 0, total_fee: 0 };
  const commission = roundN(Math.max(r.comm_min, n * r.comm_rate), 2);
  const stamp_duty = isSell && r.stamp_sell > 0 ? roundN(n * r.stamp_sell, 2) : 0;
  const transfer_fee = r.transfer_rate > 0 ? roundN(n * r.transfer_rate, 2) : 0;
  return {
    commission,
    stamp_duty,
    transfer_fee,
    total_fee: roundN(commission + stamp_duty + transfer_fee, 2),
  };
}

function validateStopPrice(side, refPrice, stop) {
  if (stop === null || stop === undefined || stop === '') return null;
  const st = Number(stop);
  if (!Number.isFinite(st) || st <= 0) throw new Error('止损价必须为正数');
  if (side === 'long' && st >= refPrice) {
    throw new Error(`做多止损价 (${st}) 必须低于入场/触发价 (${refPrice})`);
  }
  if (side === 'short' && st <= refPrice) {
    throw new Error(`做空止损价 (${st}) 必须高于入场/触发价 (${refPrice})`);
  }
  return st;
}

async function placeOrder(stateDir, params) {
  const rawSym = String(params.symbol || '').trim();
  if (!rawSym) throw new Error('标的代码不能为空');
  const sym = rawSym.startsWith('op_') ? rawSym : await resolveSymbol(rawSym);
  const side = params.side === 'short' || params.side === 'sell' ? 'short' : 'long';
  const orderKind = params.order_kind || 'paper'; // 'paper' | 'plan' | 'longport'
  const qty = Number(params.qty);
  if (!Number.isFinite(qty) || qty <= 0) throw new Error('委托数量必须大于 0');

  const qmap = sym.startsWith('op_') ? {} : await fetchQuotesMap([sym]);
  const liveQuote = qmap[sym] || {};
  const name = params.name || liveQuote.name || sym;
  const mult = inferMultiplier(sym, toNum(params.multiplier));

  if (orderKind === 'longport') {
    const creds = readBrokerCredentials(stateDir);
    const lpSym = toLongPortSymbol(sym);
    const lpOrderType = params.price ? 'LO' : 'MO';
    const body = {
      symbol: lpSym,
      order_type: lpOrderType,
      side: side === 'short' ? 'Sell' : 'Buy',
      submitted_quantity: String(qty),
      time_in_force: 'Day',
      remark: params.reason || 'egaf-market',
    };
    if (params.price) body.submitted_price = String(params.price);
    const res = await longPortRequest(creds, 'POST', '/v1/trade/order', null, body);
    return { ok: true, kind: 'longport', order_id: res?.order_id, symbol: lpSym };
  }

  const ledger = loadLedger(stateDir);
  if (orderKind === 'plan') {
    const trigger = toNum(params.price) ?? toNum(params.trigger) ?? toNum(liveQuote.last);
    if (!trigger || trigger <= 0) throw new Error('计划委托必须指定有效的触发价');
    const stop = validateStopPrice(side, trigger, params.stop);
    const target = toNum(params.target);
    const plan = {
      id: `P${Date.now()}`,
      symbol: sym,
      name,
      side,
      qty,
      multiplier: mult,
      trigger,
      stop,
      target,
      created_at: nowStamp(),
      reason: String(params.reason || ''),
    };
    ledger.plans.push(plan);
    saveLedger(stateDir, ledger);
    return { ok: true, kind: 'plan', item: plan, portfolio: await buildPortfolioSnapshot(stateDir) };
  }

  // Paper execution (`paper')
  const rules = marketTradeRules(sym);
  if (side === 'long' && !params.skip_lot_check) {
    if (qty < rules.min_qty) {
      throw new Error(`${name} 最小买入数量为 ${rules.min_qty} 股/份`);
    }
    if (rules.lot > 1 && qty % rules.lot !== 0) {
      throw new Error(`${name} 买入数量需为 ${rules.lot} 的整数倍 (当前 ${qty})`);
    }
  }
  const fillPrice = toNum(params.price) ?? toNum(liveQuote.last);
  if (!fillPrice || fillPrice <= 0) throw new Error('无法获取有效成交价，请手动填写限价');
  const stop = validateStopPrice(side, fillPrice, params.stop);
  const target = toNum(params.target);
  const notional = fillPrice * qty * mult;
  const fees = estimateOrderFees(sym, side === 'short', notional);
  const today = nowStamp().slice(0, 10);

  const existing = ledger.positions.find((p) => p.symbol === sym && p.side === side);
  if (existing) {
    const newQty = existing.qty + qty;
    existing.entry = roundN((existing.qty * existing.entry + qty * fillPrice) / newQty, 4);
    existing.qty = newQty;
    if (rules.t1 && side === 'long') {
      existing.t0_locked_qty = (existing.t0_date === today ? toNum(existing.t0_locked_qty, 0) : 0) + qty;
      existing.t0_date = today;
    }
    if (stop !== null) existing.stop = stop;
    if (target !== null) existing.target = target;
    if (params.reason) existing.reason = [existing.reason, params.reason].filter(Boolean).join('; ');
    existing.updated_at = nowStamp();
  } else {
    ledger.positions.push({
      id: `T${Date.now()}`,
      symbol: sym,
      name,
      side,
      qty,
      multiplier: mult,
      entry: fillPrice,
      last: fillPrice,
      stop,
      target,
      t0_date: rules.t1 && side === 'long' ? today : '',
      t0_locked_qty: rules.t1 && side === 'long' ? qty : 0,
      opened_at: nowStamp(),
      reason: String(params.reason || ''),
    });
  }
  ledger.cash = roundN(ledger.cash - notional - fees.total_fee, 2);
  saveLedger(stateDir, ledger);
  return { ok: true, kind: 'paper', fees, portfolio: await buildPortfolioSnapshot(stateDir) };
}

async function closePosition(stateDir, params) {
  const ledger = loadLedger(stateDir);
  const idx = ledger.positions.findIndex(
    (p) => p.id === params.id || (p.symbol === params.symbol && (!params.side || p.side === params.side))
  );
  if (idx < 0) throw new Error(`未找到持仓: ${params.symbol || params.id}`);
  const pos = ledger.positions[idx];
  const closeQty = toNum(params.qty) ?? pos.qty;
  if (closeQty <= 0 || closeQty > pos.qty) {
    throw new Error(`平仓数量 (${closeQty}) 超出持仓范围 (0, ${pos.qty}]`);
  }
  const rules = marketTradeRules(pos.symbol);
  const today = nowStamp().slice(0, 10);
  const lockedToday = rules.t1 && pos.side === 'long' && pos.t0_date === today ? toNum(pos.t0_locked_qty, 0) : 0;
  const sellableQty = Math.max(0, pos.qty - lockedToday);
  if (rules.t1 && pos.side === 'long' && !params.force_t0 && closeQty > sellableQty) {
    throw new Error(`${pos.name} 遵循 A 股 T+1，当日买入 ${lockedToday} 股次交易日可卖 (当前可卖 ${sellableQty})`);
  }
  const qmap = pos.symbol.startsWith('op_') ? {} : await fetchQuotesMap([pos.symbol]);
  const exitPrice = toNum(params.exit_price) ?? toNum(qmap[pos.symbol]?.last) ?? pos.entry;
  const mult = toNum(pos.multiplier, 1);
  const sign = pos.side === 'short' ? -1 : 1;
  const grossNotional = exitPrice * closeQty * mult;
  const fees = estimateOrderFees(pos.symbol, pos.side !== 'short', grossNotional);
  const pnl = roundN((exitPrice - pos.entry) * closeQty * mult * sign - fees.total_fee, 2);
  let rMult = null;
  if (pos.stop && Math.abs(pos.entry - pos.stop) > 0) {
    const risk = Math.abs(pos.entry - pos.stop) * closeQty * mult;
    rMult = roundN(pnl / risk, 2);
  }
  ledger.trades.push({
    id: `${pos.id}-C${Date.now() % 10000}`,
    symbol: pos.symbol,
    name: pos.name,
    side: pos.side,
    qty: closeQty,
    multiplier: mult,
    entry: pos.entry,
    exit: exitPrice,
    fee: fees.total_fee,
    pnl,
    r_multiple: rMult,
    opened_at: pos.opened_at || '',
    closed_at: nowStamp(),
    reason: String(params.reason || pos.reason || ''),
  });
  ledger.cash = roundN(ledger.cash + grossNotional - fees.total_fee + (pos.side === 'short' ? pnl : 0), 2);
  if (closeQty >= pos.qty) ledger.positions.splice(idx, 1);
  else pos.qty = roundN(pos.qty - closeQty, 4);
  saveLedger(stateDir, ledger);
  return { ok: true, pnl, fees, portfolio: await buildPortfolioSnapshot(stateDir) };
}

async function cancelPlans(stateDir, ids) {
  const idSet = new Set(Array.isArray(ids) ? ids : [ids]);
  const ledger = loadLedger(stateDir);
  ledger.plans = ledger.plans.filter((p) => !idSet.has(p.id) && !idSet.has(p.symbol));
  saveLedger(stateDir, ledger);
  return { ok: true, portfolio: await buildPortfolioSnapshot(stateDir) };
}


export {
  marketTradeRules, estimateOrderFees,
  rebuildHoldingsFromTxns, parseBrokerCsv, previewBrokerCsv, importBrokerCsv, exportRealPortfolioCsv,
  addRealTxn, removeRealTxn, upsertRealHoldingCompat, deleteRealHoldingCompat, replaceAllRealHoldingsCompat,
  evaluateAlertsAgainstQuotes, buildRealHoldingsSnapshot,
  buildPortfolioSnapshot, validateStopPrice, placeOrder, closePosition, cancelPlans,
};
