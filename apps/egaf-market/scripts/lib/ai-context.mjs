// Data-Grounded Financial Context Engine & Two-Stage Deterministic NL Screener for `egaf-market'.
// Assembles real multi-source quotes, F5 order book, multi-period technicals, CYQ chip profile,
// F9 financials/valuation bands, 12-dimension PK matrix, market breadth, and local portfolio
// into compact, zero-hallucination prompts.

import { toNum, roundN } from './http.mjs';
import { resolveSymbol, normalizeSync, normalizePeriodCode } from './symbols.mjs';
import { loadSymbolNotes, loadRealHoldingsRaw } from './state-files.mjs';
import { fetchQuotesMap, fetchF5Snapshot } from './quotes.mjs';
import { fetchKline } from './kline.mjs';
import { aggregateDailyBars, enrichTechnicalIndicators } from './indicators.mjs';
import {
  fetchF9Profile, fetchMultiStockPk, fetchScreener,
  fetchSectorsAndBreadth, fetchReviewDispatch, fetchMarketRadar,
} from './research.mjs';
import { buildRealHoldingsSnapshot, buildPortfolioSnapshot } from './portfolio.mjs';
import {
  AI_STYLE_PROMPTS, resolveAiConfig, completeAiJson, streamAiCompletion,
} from './ai-engine.mjs';

function fmtNum(v, digits = 2, suffix = '') {
  const n = toNum(v);
  return n === null ? '—' : `${n.toFixed(digits)}${suffix}`;
}

function fmtSigned(v, digits = 2, suffix = '') {
  const n = toNum(v);
  if (n === null) return '—';
  return `${n >= 0 ? '+' : ''}${n.toFixed(digits)}${suffix}`;
}

// Compute volume-weighted CYQ chip cost distribution from daily OHLCV bars.
export function computeCyqSummary(dailyBars, currentPrice) {
  const bars = Array.isArray(dailyBars) ? dailyBars.slice(-120) : [];
  const px = toNum(currentPrice);
  if (bars.length < 15 || !px || px <= 0) return null;

  let minLow = Infinity;
  let maxHigh = -Infinity;
  for (const b of bars) {
    const lo = toNum(b.low, b.close);
    const hi = toNum(b.high, b.close);
    if (lo && lo < minLow) minLow = lo;
    if (hi && hi > maxHigh) maxHigh = hi;
  }
  if (!Number.isFinite(minLow) || !Number.isFinite(maxHigh) || maxHigh <= minLow) return null;

  const bins = 48;
  const step = (maxHigh - minLow) / bins;
  const weights = new Float64Array(bins);

  for (const b of bars) {
    const lo = toNum(b.low, b.close) || px;
    const hi = Math.max(lo, toNum(b.high, b.close) || px);
    const cl = toNum(b.close) || px;
    const turn = Math.min(0.35, Math.max(0.01, (toNum(b.turnover, 2.0) || 2.0) / 100));
    for (let k = 0; k < bins; k++) {
      weights[k] *= 1 - turn;
    }
    const i0 = Math.max(0, Math.min(bins - 1, Math.floor((lo - minLow) / step)));
    const i1 = Math.max(i0, Math.min(bins - 1, Math.floor((hi - minLow) / step)));
    const span = i1 - i0 + 1;
    for (let k = i0; k <= i1; k++) {
      const binPx = minLow + (k + 0.5) * step;
      const dist = Math.abs(binPx - cl) / Math.max(step, hi - lo);
      const tri = Math.max(0.2, 1.2 - dist);
      weights[k] += (turn * tri) / span;
    }
  }

  let totalW = 0;
  let sumPxW = 0;
  let profitW = 0;
  let peakIdx = 0;
  for (let k = 0; k < bins; k++) {
    const w = weights[k];
    const binPx = minLow + (k + 0.5) * step;
    totalW += w;
    sumPxW += w * binPx;
    if (binPx <= px) profitW += w;
    if (w > weights[peakIdx]) peakIdx = k;
  }
  if (totalW <= 1e-9) return null;

  let cum = 0;
  let p05 = minLow;
  let p95 = maxHigh;
  for (let k = 0; k < bins; k++) {
    const prev = cum / totalW;
    cum += weights[k];
    const cur = cum / totalW;
    const binPx = minLow + (k + 0.5) * step;
    if (prev < 0.05 && cur >= 0.05) p05 = binPx;
    if (prev < 0.95 && cur >= 0.95) p95 = binPx;
  }
  const avgCost = sumPxW / totalW;
  const conc90 = avgCost > 0 ? ((p95 - p05) / (p95 + p05)) * 100 : 0;

  return {
    profit_ratio_pct: roundN((profitW / totalW) * 100, 1),
    avg_cost: roundN(avgCost, px < 5 ? 3 : 2),
    peak_price: roundN(minLow + (peakIdx + 0.5) * step, px < 5 ? 3 : 2),
    cost_90_low: roundN(p05, px < 5 ? 3 : 2),
    cost_90_high: roundN(p95, px < 5 ? 3 : 2),
    concentration_90_pct: roundN(conc90, 1),
  };
}

function baseSystemInstruction(cfg) {
  const styleLine = AI_STYLE_PROMPTS[cfg.style] || AI_STYLE_PROMPTS.balanced;
  const customLine = cfg.custom_prompt ? `\n用户附加交易原则：${cfg.custom_prompt}` : '';
  return [
    '你是专业机构级量化与基本面投研分析师，内嵌于 EGAF Market 实时交易研究工作站。',
    '铁律：',
    '1. 严格基于下方提供的【实时盘口/K线技术指标/筹码分布/F9财报快照】客观推理，严禁编造快照中不存在的股价、财报数字或公告。',
    '2. 表达精炼锋利、结论先行，用【小标题】分段，要点用 `- ` 列出；禁止输出空洞客套、免责套话或多余寒暄。',
    '3. 给出单股关键价位时，明确写出「支撑位 X.XX」「压力位 X.XX」「防守位 X.XX」（使用精确数字），工作站会自动将其渲染为一键设预警与画水平线按钮。',
    `4. 分析风格：${styleLine}${customLine}`,
  ].join('\n');
}

export async function buildSingleStockMessages(stateDir, params = {}, cfg = {}) {
  const sym = await resolveSymbol(params.symbol || 'sh601899');
  const period = normalizePeriodCode(params.period || '1D');
  const adj = params.adj || 'qfq';

  const [qmap, f5, activeKl, dailyKl, f9, radar] = await Promise.all([
    fetchQuotesMap([sym]).catch(() => ({})),
    fetchF5Snapshot(sym, null, stateDir).catch(() => null),
    fetchKline(sym, { period, adj, days: 180, state_dir: stateDir }).catch(() => null),
    period === '1D'
      ? Promise.resolve(null)
      : fetchKline(sym, { period: '1D', adj, days: 200, state_dir: stateDir }).catch(() => null),
    fetchF9Profile(sym, stateDir).catch(() => null),
    fetchMarketRadar(sym).catch(() => null),
  ]);

  const dailyData = period === '1D' ? activeKl : dailyKl;
  const q = qmap[sym] || activeKl?.quote || f9?.quote || { symbol: sym, name: sym };
  const name = q.name || f9?.overview?.name || activeKl?.name || sym;
  const dec = Number.isInteger(q.decimals) ? q.decimals : toNum(q.last, 10) < 5 ? 3 : 2;
  const lastPx = toNum(q.last) ?? toNum(activeKl?.bars?.at?.(-1)?.close);

  const dBars = Array.isArray(dailyData?.bars) ? dailyData.bars : [];
  const lastD = dBars.at(-1) || {};
  const prevD = dBars.at(-2) || {};
  const recent20 = dBars.slice(-20);
  const recent60 = dBars.slice(-60);
  const hi20 = recent20.length ? Math.max(...recent20.map((b) => toNum(b.high, 0))) : null;
  const lo20 = recent20.length ? Math.min(...recent20.map((b) => toNum(b.low, 1e12))) : null;
  const hi60 = recent60.length ? Math.max(...recent60.map((b) => toNum(b.high, 0))) : null;
  const lo60 = recent60.length ? Math.min(...recent60.map((b) => toNum(b.low, 1e12))) : null;
  const cyq = computeCyqSummary(dBars, lastPx);

  const wBarsRaw = dBars.length >= 20 ? aggregateDailyBars(dBars, '1W') : [];
  const wBars = wBarsRaw.length ? enrichTechnicalIndicators(wBarsRaw) : [];
  const lastW = wBars.at(-1) || {};

  const ov = f9?.overview || {};
  const vband = f9?.valuation_band || {};
  const fins = Array.isArray(f9?.financials) ? f9.financials.slice(0, 4) : [];
  const ffdays = Array.isArray(f9?.capital_flow_days) ? f9.capital_flow_days.slice(0, 10) : [];
  const ffSum5 = ffdays.slice(0, 5).reduce((s, x) => s + (toNum(x.main_wan, 0) || 0), 0);
  const anns = Array.isArray(f9?.announcements) ? f9.announcements.slice(0, 4) : [];

  const liveAmt = toNum(f5?.total_amount, 0) > 0 ? toNum(f5.total_amount) : toNum(q.amount, 0);
  const effAmt = liveAmt > 0 ? liveAmt : toNum(lastD.amount, 0);
  const amtNote = liveAmt > 0 ? '成交额' : lastD.day ? `最近交易日(${lastD.day})成交额` : '成交额';
  const effOpen = toNum(q.open, 0) > 0 ? q.open : lastD.open;
  const effHigh = toNum(q.high, 0) > 0 ? q.high : lastD.high;
  const effLow = toNum(q.low, 0) > 0 ? q.low : lastD.low;
  const effTurn = toNum(f5?.turnover_pct, 0) > 0 ? f5.turnover_pct : lastD.turnover;

  const lines = [
    `## 标的：${name} (${sym}) · 当前查看周期：${period} (${adj})`,
    `### 1. 实时报价与 F5 盘口微观结构`,
    `- 最新价: ${fmtNum(lastPx, dec)} (${fmtSigned(q.change_pct ?? lastD.change_pct, 2, '%')} / ${fmtSigned(q.change, dec)}) · 开盘 ${fmtNum(effOpen, dec)} · 最高 ${fmtNum(effHigh, dec)} · 最低 ${fmtNum(effLow, dec)} · 昨收 ${fmtNum(q.prev_close, dec)}`,
    `- 量能与盘口: ${amtNote} ${effAmt > 0 ? fmtNum(effAmt / 1e8, 2, '亿') : '—'} · 换手率 ${fmtNum(effTurn, 2, '%')} · 量比 ${fmtNum(f5?.vol_ratio, 2)} · 振幅 ${fmtNum(f5?.amplitude_pct, 2, '%')} · 委比 ${fmtSigned(f5?.weibi, 2, '%')} · 外盘/内盘 ${f5?.outer_vol ?? '—'}/${f5?.inner_vol ?? '—'}`,
  ];

  if (f5?.capital_flow) {
    const cf = f5.capital_flow;
    lines.push(
      `- 当日资金流: 主力净流入 ${fmtSigned(toNum(cf.main_net, 0) / 1e4, 0, '万')} (超大单 ${fmtSigned(toNum(cf.super_net, 0) / 1e4, 0, '万')} · 大单 ${fmtSigned(toNum(cf.big_net, 0) / 1e4, 0, '万')}) · 近5日主力累计 ${fmtSigned(ffSum5, 0, '万')}`
    );
  }
  if (Array.isArray(radar?.items) && radar.items.length) {
    lines.push(
      `- 盘中异动雷达: ${radar.items.slice(0, 4).map((r) => `${r.time || ''} ${r.type || ''} ${r.detail || ''}`).join(' | ')}`
    );
  }

  lines.push(`### 2. 多周期技术形态与 CYQ 筹码结构`);
  if (dBars.length) {
    lines.push(
      `- 日K均线与布林: MA5=${fmtNum(lastD.ma5, dec)} (前一日${fmtNum(prevD.ma5, dec)}) · MA10=${fmtNum(lastD.ma10, dec)} · MA20=${fmtNum(lastD.ma20, dec)} · MA60=${fmtNum(lastD.ma60, dec)} · BOLL下/中/上=${fmtNum(lastD.boll_dn, dec)}/${fmtNum(lastD.boll_mid, dec)}/${fmtNum(lastD.boll_up, dec)}`
    );
    lines.push(
      `- 日K动量与区间: MACD(DIF=${fmtNum(lastD.macd_dif, 3)}, DEA=${fmtNum(lastD.macd_dea, 3)}, 柱=${fmtSigned(lastD.macd_hist, 3)}) · KDJ(${fmtNum(lastD.kdj_k, 1)}/${fmtNum(lastD.kdj_d, 1)}/${fmtNum(lastD.kdj_j, 1)}) · RSI6/12/24=${fmtNum(lastD.rsi6, 1)}/${fmtNum(lastD.rsi12, 1)}/${fmtNum(lastD.rsi24, 1)} · 20日高低=${fmtNum(lo20, dec)}..${fmtNum(hi20, dec)} · 60日高低=${fmtNum(lo60, dec)}..${fmtNum(hi60, dec)}`
    );
    lines.push(
      `- 近10个交易日收盘与量: ${dBars.slice(-10).map((b) => `${String(b.day).slice(5)}:${fmtNum(b.close, dec)}(${fmtSigned(b.change_pct, 1, '%')})`).join(', ')}`
    );
  }
  if (wBars.length) {
    lines.push(
      `- 周K大级别趋势: 周MA5=${fmtNum(lastW.ma5, dec)} · 周MA20=${fmtNum(lastW.ma20, dec)} · 周MACD柱=${fmtSigned(lastW.macd_hist, 3)} · 周RSI6=${fmtNum(lastW.rsi6, 1)}`
    );
  }
  if (period !== '1D' && Array.isArray(activeKl?.bars) && activeKl.bars.length) {
    const ab = activeKl.bars.at(-1) || {};
    lines.push(
      `- 当前视图周期 (${period}) 末端: 收=${fmtNum(ab.close, dec)} · MA5=${fmtNum(ab.ma5, dec)} · MA20=${fmtNum(ab.ma20, dec)} · MACD柱=${fmtSigned(ab.macd_hist, 3)} · RSI6=${fmtNum(ab.rsi6, 1)}`
    );
  }
  if (cyq) {
    lines.push(
      `- CYQ筹码分布: 获利盘比例 ${cyq.profit_ratio_pct}% · 平均成本 ${cyq.avg_cost} · 主筹码峰 ${cyq.peak_price} · 90%筹码区间 ${cyq.cost_90_low}..${cyq.cost_90_high} (集中度 ${cyq.concentration_90_pct}%)`
    );
  }

  lines.push(`### 3. F9 基本面、历史估值分位与最新公告`);
  lines.push(
    `- 核心估值与盈利: 行业=${ov.industry || q.market || '—'} · 总市值=${fmtNum(ov.total_cap_yi, 1, '亿')} · PE(TTM)=${fmtNum(ov.pe_ttm ?? f5?.pe_ttm, 2)} · PB=${fmtNum(ov.pb ?? f5?.pb, 2)} · ROE=${fmtNum(ov.roe, 2, '%')} · 毛利率=${fmtNum(ov.gross_margin, 2, '%')} · 净利率=${fmtNum(ov.net_margin, 2, '%')} · 资产负债率=${fmtNum(ov.debt_ratio, 2, '%')}`
  );
  if (vband?.pe) {
    lines.push(
      `- 近3年PE历史分位: ${vband.zone || ''} · 分位 ${fmtNum(vband.pe.percentile, 1, '%')} (P20=${fmtNum(vband.pe.p20, 1)}, 中位数=${fmtNum(vband.pe.median, 1)}, P80=${fmtNum(vband.pe.p80, 1)})`
    );
  }
  if (fins.length) {
    lines.push(
      `- 近期财报趋势: ${fins.map((f) => `${f.report}: 营收${fmtNum(f.revenue_yi, 1, '亿')}(同比${fmtSigned(f.rev_yoy, 1, '%')}), 归母净利${fmtNum(f.profit_yi, 2, '亿')}(同比${fmtSigned(f.profit_yoy, 1, '%')})`).join(' | ')}`
    );
  }
  if (anns.length) {
    lines.push(`- 最新公司公告: ${anns.map((a) => `[${a.date}] ${a.title}`).join('；')}`);
  }

  if (cfg.include_holdings) {
    const holds = loadRealHoldingsRaw(stateDir);
    const myHold = holds.find((h) => h.symbol === sym);
    if (myHold && myHold.qty > 0) {
      const pnlPct = myHold.cost > 0 && lastPx ? ((lastPx - myHold.cost) / myHold.cost) * 100 : null;
      lines.push(
        `### 4. 用户当前实盘持仓\n- 持仓数量 ${myHold.qty} · 成本价 ${myHold.cost} · 当前浮盈亏 ${fmtSigned(pnlPct, 2, '%')}${myHold.note ? ` · 备注: ${myHold.note}` : ''}`
      );
    }
  }
  if (cfg.include_notes) {
    const notes = loadSymbolNotes(stateDir, sym).slice(0, 3);
    if (notes.length) {
      lines.push(
        `### 盘面随手记历史记录\n${notes.map((n) => `- [${n.date || ''}] ${String(n.text || n.content || '').slice(0, 120)}`).join('\n')}`
      );
    }
  }

  const userQuestion = params.prompt
    ? String(params.prompt).trim()
    : '请按【核心定调】【技术与筹码关键位】【盘口与资金博弈】【基本面与估值安全垫】【操作与风控纪律】五块给出深度研判，并明确标出支撑位、压力位与防守位价格。';

  return {
    scope: 'stock',
    symbolsKey: sym,
    cacheKey: `stock:${sym}`,
    title: `${name} (${sym.replace(/^[a-z]+_?/i, '')}) 深度诊股`,
    contextMeta: {
      symbol: sym,
      name,
      ref_price: lastPx,
      decimals: dec,
      known_symbols: [{ symbol: sym, name }],
      summary_line: `${name} 现价 ${fmtNum(lastPx, dec)} (${fmtSigned(q.change_pct, 2, '%')}) · PE ${fmtNum(ov.pe_ttm ?? f5?.pe_ttm, 1)} · 获利盘 ${cyq ? cyq.profit_ratio_pct + '%' : '—'}`,
    },
    messages: [
      { role: 'system', content: baseSystemInstruction(cfg) },
      { role: 'user', content: `${lines.join('\n')}\n\n## 研判请求\n${userQuestion}` },
    ],
  };
}

export async function buildPkMessages(stateDir, params = {}, cfg = {}) {
  const rawSyms = Array.isArray(params.symbols) && params.symbols.length
    ? params.symbols
    : ['sh601899', 'hk00700', 'sh600030'];
  const resolved = [];
  for (const s of rawSyms.slice(0, 5)) {
    try {
      const r = await resolveSymbol(s);
      if (r && !resolved.includes(r)) resolved.push(r);
    } catch { /* skip */ }
  }
  const syms = resolved.length >= 2 ? resolved : ['sh601899', 'hk00700'];
  const days = Number(params.days) || 120;
  const pk = await fetchMultiStockPk(stateDir, { symbols: syms, days });
  const rows = Array.isArray(pk?.rows) ? pk.rows : [];
  const names = rows.map((r) => r.name || r.symbol);

  const tableLines = rows.map(
    (r) =>
      `- ${r.name} (${r.symbol}): 现价=${fmtNum(r.last, 2)} (今日${fmtSigned(r.change_pct, 2, '%')}) · 近${days}日收益=${fmtSigned(r.period_return_pct, 2, '%')} · 最大回撤=${fmtSigned(r.max_drawdown_pct, 2, '%')} · 年化波动=${fmtNum(r.volatility_pct, 1, '%')} · 总市值=${fmtNum(r.mcap_yi, 1, '亿')} · PE(TTM)=${fmtNum(r.pe_ttm, 2)} · PB=${fmtNum(r.pb, 2)} · ROE=${fmtNum(r.roe, 2, '%')} · 毛利率=${fmtNum(r.gross_margin, 1, '%')} · 净利率=${fmtNum(r.net_margin, 1, '%')} · 营收=${fmtNum(r.rev_yi, 1, '亿')}(同比${fmtSigned(r.rev_yoy, 1, '%')}) · 净利=${fmtNum(r.profit_yi, 2, '亿')}(同比${fmtSigned(r.profit_yoy, 1, '%')})`
  );

  const sortedKey = [...syms].sort().join(',');
  const userQuestion = params.prompt
    ? String(params.prompt).trim()
    : '请按【横向胜出裁决】【风格与周期定位】【估值与成长性价比】【不同资金偏好的配置取舍】给出鲜明对比结论，明确指出哪只在进攻弹性占优、哪只在估值安全垫占优、哪只存在核心短板。';

  return {
    scope: 'pk',
    symbolsKey: sortedKey,
    cacheKey: `pk:${sortedKey}:${days}`,
    title: `${names.join(' vs ')} 多股横向裁决`,
    contextMeta: {
      symbol: syms[0],
      known_symbols: rows.map((r) => ({ symbol: r.symbol, name: r.name || r.symbol })),
      summary_line: `${rows.length} 股近 ${days} 日 12 维基本面与回撤横向比武`,
    },
    messages: [
      { role: 'system', content: baseSystemInstruction(cfg) },
      {
        role: 'user',
        content: `## 多股横向对比真实数据矩阵（区间：近 ${days} 个交易日）\n${tableLines.join('\n')}\n\n## 对比请求\n${userQuestion}`,
      },
    ],
  };
}

export async function buildReviewMessages(stateDir, params = {}, cfg = {}) {
  const [secBr, limitUp, tele, macro] = await Promise.all([
    fetchSectorsAndBreadth('industry', stateDir).catch(() => null),
    fetchReviewDispatch('limitup', stateDir).catch(() => null),
    fetchReviewDispatch('telegraph', stateDir).catch(() => null),
    fetchReviewDispatch('macro', stateDir).catch(() => null),
  ]);

  const br = secBr?.breadth || {};
  const sectors = Array.isArray(secBr?.sectors) ? secBr.sectors : [];
  const topSec = sectors.slice(0, 6);
  const botSec = [...sectors].sort((a, b) => (a.change_pct || 0) - (b.change_pct || 0)).slice(0, 4);
  const teleItems = Array.isArray(tele?.items) ? tele.items.slice(0, 8) : [];
  const ztRows = Array.isArray(limitUp?.rows) ? limitUp.rows.slice(0, 8) : [];

  const knownSyms = [];
  for (const s of topSec) {
    if (s.leader_symbol) knownSyms.push({ symbol: s.leader_symbol, name: String(s.leader || '').replace(/\s*\(.*$/, '') });
  }
  for (const r of ztRows) {
    if (r.symbol) knownSyms.push({ symbol: r.symbol, name: r.name || r.symbol });
  }

  const lines = [
    `## 全市场盘面广度、板块轮动与情绪快照`,
    `- 两市广度: 上涨 ${br.up ?? '—'} 家 / 下跌 ${br.down ?? '—'} 家 / 平盘 ${br.flat ?? '—'} 家 · 实时成交 ${br.turnover_yi ?? '—'} 亿 (较昨日同刻 ${br.turnover_delta_text || '—'} · 预计全天 ${br.preview_turnover_text || '—'})`,
    `- 涨跌停情绪: 涨停 ${limitUp?.zt_count ?? br.limit_up ?? '—'} 家 · 跌停 ${limitUp?.dt_count ?? br.limit_down ?? '—'} 家 · 封板率 ${fmtNum(limitUp?.seal_rate_pct, 1, '%')} · 最高连板 ${limitUp?.max_boards ?? '—'} 板`,
    `- 领涨行业板块: ${topSec.map((s) => `${s.name}(${fmtSigned(s.change_pct, 2, '%')}, 领涨:${s.leader || '—'})`).join(' | ')}`,
    `- 领跌行业板块: ${botSec.map((s) => `${s.name}(${fmtSigned(s.change_pct, 2, '%')})`).join(' | ')}`,
  ];
  if (ztRows.length) {
    lines.push(`- 核心连板高标: ${ztRows.map((r) => `${r.name}(${r.boards || 1}板, ${r.reason || r.industry || ''})`).join(' · ')}`);
  }
  if (macro?.cn10y || macro?.us10y) {
    lines.push(`- 宏观利率锚: 中国10Y国债 ${fmtNum(macro.cn10y, 3, '%')} · 美国10Y国债 ${fmtNum(macro.us10y, 3, '%')}`);
  }
  if (teleItems.length) {
    lines.push(`- 7x24 核心电报: ${teleItems.map((t) => `[${t.time || ''}] ${String(t.title || t.content || '').slice(0, 70)}`).join('；')}`);
  }

  const today = new Date().toISOString().slice(0, 10);
  const userQuestion = params.prompt
    ? String(params.prompt).trim()
    : '请按【盘面量能与情绪周期定调】【主线板块持续性与轮动方向】【情绪风险点与次日应对策略】给出复盘结论。';

  return {
    scope: 'review',
    symbolsKey: today,
    cacheKey: `review:${today}`,
    title: `全市场盘面广度与主线复盘 (${today})`,
    contextMeta: {
      known_symbols: knownSyms,
      summary_line: `上涨 ${br.up ?? 0} / 下跌 ${br.down ?? 0} · 两市 ${br.turnover_yi ?? '—'} 亿 (${br.turnover_delta_text || '—'})`,
    },
    messages: [
      { role: 'system', content: baseSystemInstruction(cfg) },
      { role: 'user', content: `${lines.join('\n')}\n\n## 复盘请求\n${userQuestion}` },
    ],
  };
}

export async function buildPortfolioMessages(stateDir, params = {}, cfg = {}) {
  const mode = params.paper_mode === 'sim' ? 'sim' : 'real';
  const [realSnap, simSnap, secBr] = await Promise.all([
    buildRealHoldingsSnapshot(stateDir).catch(() => null),
    buildPortfolioSnapshot(stateDir).catch(() => null),
    fetchSectorsAndBreadth('industry', stateDir).catch(() => null),
  ]);

  const useReal = mode === 'real' && Array.isArray(realSnap?.items) && realSnap.items.length > 0;
  const items = useReal
    ? realSnap.items.map((it) => ({
        symbol: it.symbol,
        name: it.name || it.symbol,
        market: it.market || 'CN',
        qty: it.qty,
        cost: it.cost,
        last: it.last,
        mv_cny: it.market_value_cny,
        pnl_cny: it.pnl_cny,
        pnl_pct: it.pnl_pct,
        weight_pct: it.weight_pct,
        change_pct: it.change_pct,
      }))
    : (simSnap?.positions || []).map((p) => ({
        symbol: p.symbol,
        name: p.name || p.symbol,
        market: p.market || 'CN',
        qty: p.qty,
        cost: p.avg_price,
        last: p.last,
        mv_cny: p.market_value,
        pnl_cny: p.unrealized_pnl,
        pnl_pct: p.unrealized_pct,
        weight_pct: simSnap?.equity > 0 ? roundN((p.market_value / simSnap.equity) * 100, 1) : null,
        change_pct: p.today_pct,
      }));

  const br = secBr?.breadth || {};
  const lines = [
    `## ${useReal ? '实盘持仓账本' : '模拟盘账户'}诊断快照`,
    useReal
      ? `- 组合总市值(折人民币): ${fmtNum(realSnap.total_value_cny, 2)} · 总成本: ${fmtNum(realSnap.total_cost_cny, 2)} · 累计浮盈亏: ${fmtSigned(realSnap.total_pnl_cny, 2)} (${fmtSigned(realSnap.total_pnl_pct, 2, '%')}) · 当日盈亏: ${fmtSigned(realSnap.today_pnl_cny, 2)}`
      : `- 账户总权益: ${fmtNum(simSnap?.equity, 2)} · 可用现金: ${fmtNum(simSnap?.cash, 2)} · 持仓市值: ${fmtNum(simSnap?.market_value, 2)} · 浮动盈亏: ${fmtSigned(simSnap?.unrealized_pnl, 2)}`,
    `- 当日市场环境: 上涨 ${br.up ?? '—'} / 下跌 ${br.down ?? '—'} · 两市成交 ${br.turnover_yi ?? '—'} 亿`,
    `### 持仓明细 (${items.length} 只)`,
    ...(items.length
      ? items.map(
          (it) =>
            `- ${it.name} (${it.symbol}, ${it.market}): 仓位权重=${fmtNum(it.weight_pct, 1, '%')} · 成本=${fmtNum(it.cost, 3)} · 现价=${fmtNum(it.last, 3)} · 今日=${fmtSigned(it.change_pct, 2, '%')} · 浮盈亏=${fmtSigned(it.pnl_pct, 2, '%')} (${fmtSigned(it.pnl_cny, 0)}元)`
        )
      : ['- 当前暂无持仓记录（可结合空仓环境给出建仓方向与仓位管理建议）。']),
  ];

  const userQuestion = params.prompt
    ? String(params.prompt).trim()
    : '请按【仓位结构与行业/市场集中度评估】【盈亏归因与强弱去留建议】【组合回撤风控与调仓优先级】给出具体可执行诊断。';

  return {
    scope: 'portfolio',
    symbolsKey: useReal ? 'real' : 'sim',
    cacheKey: `portfolio:${useReal ? 'real' : 'sim'}`,
    title: `${useReal ? '实盘持仓组合' : '模拟盘持仓组合'}深度体检`,
    contextMeta: {
      symbol: items[0]?.symbol || '',
      known_symbols: items.map((it) => ({ symbol: it.symbol, name: it.name })),
      summary_line: `${useReal ? '实盘' : '模拟盘'} ${items.length} 只持仓组合集中度与风控体检`,
    },
    messages: [
      { role: 'system', content: baseSystemInstruction(cfg) },
      { role: 'user', content: `${lines.join('\n')}\n\n## 诊断请求\n${userQuestion}` },
    ],
  };
}

// ------------------------------------------------------------------ Two-Stage Deterministic NL Screener (`Text-to-Filter' + Real Execution)

const BOARD_KEYWORDS = [
  ['医药', '医药生物'], ['医疗', '医疗服务'], ['创新药', '化学制药'], ['中药', '中药'],
  ['半导体', '半导体'], ['芯片', '半导体'], ['算力', '计算机设备'], ['人工智能', '人工智能'],
  ['AI', '人工智能'], ['软件', '软件开发'], ['通信', '通信设备'], ['光模块', '通信设备'],
  ['银行', '银行'], ['券商', '证券'], ['证券', '证券'], ['保险', '保险'],
  ['白酒', '酿酒行业'], ['消费', '食品饮料'], ['食品', '食品饮料'], ['家电', '家电行业'],
  ['新能源', '电池'], ['电池', '电池'], ['锂电', '电池'], ['光伏', '光伏设备'],
  ['汽车', '汽车整车'], ['智驾', '汽车零部件'], ['机器人', '通用设备'], ['机械', '专用设备'],
  ['军工', '航天航空'], ['有色', '有色金属'], ['黄金', '贵金属'], ['煤炭', '煤炭行业'],
  ['电力', '电力行业'], ['石油', '石油行业'], ['化工', '化学制品'], ['地产', '房地产开发'],
];

export function parseScreenerQueryDeterministic(rawQuery) {
  const q = String(rawQuery || '').trim();
  const out = {
    preset: 'cn_inflow',
    board_name: '',
    min_pe: null,
    max_pe: null,
    min_pb: null,
    max_pb: null,
    min_roe: null,
    min_mcap: null,
    max_mcap: null,
    min_chg: null,
    max_chg: null,
    min_turn: null,
    min_inflow_wan: null,
    sort_by: '',
    summary_tags: [],
  };
  if (!q) return out;

  // Universe presets
  if (/可转债|转债|双低/i.test(q)) {
    out.preset = 'cbond';
    out.summary_tags.push('品种: 可转债双低');
    return out;
  }
  if (/港股|恒生|恒科/i.test(q)) {
    out.preset = 'hk_hot';
    out.summary_tags.push('市场: 港股');
  } else if (/美股|纳指|中概/i.test(q)) {
    out.preset = 'us_hot';
    out.summary_tags.push('市场: 美股/中概');
  } else if (/\betf\b|指数基金/i.test(q)) {
    out.preset = 'etf_core';
    out.summary_tags.push('品种: 核心ETF');
  } else if (/科创/i.test(q)) {
    out.preset = 'cn_kcb';
    out.summary_tags.push('板块: 科创板');
  } else if (/创业板/i.test(q)) {
    out.preset = 'cn_cyb';
    out.summary_tags.push('板块: 创业板');
  } else if (/低估|红利|高股息|价值|破净/i.test(q)) {
    out.preset = 'cn_value';
  } else if (/领涨|强势|突破|打板|连板/i.test(q)) {
    out.preset = 'cn_gainers';
  } else if (/活跃|放量|高换手/i.test(q)) {
    out.preset = 'cn_active';
  }

  // Industry / board extraction
  for (const [kw, canonical] of BOARD_KEYWORDS) {
    if (q.toLowerCase().includes(kw.toLowerCase())) {
      out.board_name = canonical;
      out.summary_tags.push(`行业: ${canonical}`);
      break;
    }
  }

  // PE bounds (`PE<20`, `市盈率低于25`, `PE 10-25`)
  const peRange = q.match(/(?:pe|市盈率?)\s*(?:在|介于|:)?\s*(\d+(?:\.\d+)?)\s*(?:[-~到至])\s*(\d+(?:\.\d+)?)/i);
  if (peRange) {
    out.min_pe = Number(peRange[1]);
    out.max_pe = Number(peRange[2]);
    out.summary_tags.push(`PE: ${out.min_pe}..${out.max_pe}`);
  } else {
    const peMax = q.match(/(?:pe|市盈率?)\s*(?:<=|<|小于|低于|不超过|以内)\s*(\d+(?:\.\d+)?)/i);
    if (peMax) {
      out.max_pe = Number(peMax[1]);
      out.min_pe = 0.1;
      out.summary_tags.push(`PE ≤ ${out.max_pe}`);
    } else if (/低估|低市盈|便宜/.test(q)) {
      out.max_pe = 25;
      out.min_pe = 0.1;
      out.summary_tags.push('PE ≤ 25');
    }
  }

  // PB bounds
  const pbMax = q.match(/(?:pb|市净率?)\s*(?:<=|<|小于|低于|不超过)\s*(\d+(?:\.\d+)?)/i);
  if (pbMax) {
    out.max_pb = Number(pbMax[1]);
    out.summary_tags.push(`PB ≤ ${out.max_pb}`);
  } else if (/破净/.test(q)) {
    out.max_pb = 1.0;
    out.summary_tags.push('PB ≤ 1.0 (破净)');
  }

  // ROE bounds (`ROE>15`, `ROE高于12%`)
  const roeMin = q.match(/(?:roe|净资产收益率)\s*(?:>=|>|大于|高于|超|超过|不低于)\s*(\d+(?:\.\d+)?)/i);
  if (roeMin) {
    out.min_roe = Number(roeMin[1]);
    out.summary_tags.push(`ROE ≥ ${out.min_roe}%`);
    if (!out.sort_by) out.sort_by = 'roe';
  } else if (/高roe|绩优|现金牛|高盈利/i.test(q)) {
    out.min_roe = 12;
    out.summary_tags.push('ROE ≥ 12%');
    if (!out.sort_by) out.sort_by = 'roe';
  }

  // Market cap bounds (`市值>300亿`, `千亿`, `小盘`)
  const mcapMin = q.match(/市值\s*(?:>=|>|大于|高于|超|超过|不低于)\s*(\d+(?:\.\d+)?)\s*亿?/);
  const mcapMax = q.match(/市值\s*(?:<=|<|小于|低于|不超过|以内)\s*(\d+(?:\.\d+)?)\s*亿?/);
  if (mcapMin) {
    out.min_mcap = Number(mcapMin[1]);
    out.summary_tags.push(`市值 ≥ ${out.min_mcap}亿`);
  } else if (/千亿|大白马|巨头|大盘龙头/.test(q)) {
    out.min_mcap = 800;
    out.summary_tags.push('市值 ≥ 800亿');
  } else if (/中大盘|龙头/.test(q)) {
    out.min_mcap = 200;
    out.summary_tags.push('市值 ≥ 200亿');
  }
  if (mcapMax) {
    out.max_mcap = Number(mcapMax[1]);
    out.summary_tags.push(`市值 ≤ ${out.max_mcap}亿`);
  } else if (/小盘|微盘/.test(q)) {
    out.max_mcap = 150;
    out.summary_tags.push('市值 ≤ 150亿');
  }

  // Change % & Turnover & Capital Inflow
  const chgMin = q.match(/涨幅?\s*(?:>=|>|大于|超|超过)\s*(\d+(?:\.\d+)?)%?/);
  if (chgMin) {
    out.min_chg = Number(chgMin[1]);
    out.summary_tags.push(`涨幅 ≥ ${out.min_chg}%`);
  } else if (/回调|下跌|绿盘|阴线|缩量回踩/.test(q)) {
    out.max_chg = 0;
    out.summary_tags.push('今日回调 (涨跌 ≤ 0%)');
  } else if (/红盘|上涨/.test(q)) {
    out.min_chg = 0.01;
    out.summary_tags.push('今日红盘');
  }

  const turnMin = q.match(/换手率?\s*(?:>=|>|大于|超|超过)\s*(\d+(?:\.\d+)?)%?/);
  if (turnMin) {
    out.min_turn = Number(turnMin[1]);
    out.summary_tags.push(`换手 ≥ ${out.min_turn}%`);
  }

  if (/主力净?流入|资金净?流入|大单流入|抢筹/.test(q)) {
    out.min_inflow_wan = 1;
    if (!out.sort_by) out.sort_by = 'inflow';
    out.summary_tags.push('主力净流入 > 0');
  }

  return out;
}

export async function runAiNaturalScreener(stateDir, params = {}) {
  const rawQuery = String(params.query || '').trim();
  if (!rawQuery) {
    throw new Error('请输入自然语言选股条件，例如：PE<20 ROE>15% 主力净流入的医药股');
  }
  const cfg = resolveAiConfig(stateDir, params.ai_config || {});
  const localParsed = parseScreenerQueryDeterministic(rawQuery);
  let merged = { ...localParsed };

  // Stage 1b: When AI is configured & allowed, refine via fast model JSON compiler
  if (cfg.configured && params.use_llm !== false && merged.preset !== 'cbond') {
    try {
      const llmJson = await completeAiJson(stateDir, {
        config: params.ai_config || {},
        timeoutMs: 8500,
        system: [
          '你是金融量化选股条件编译器。把用户的自然语言选股描述编译成严格 JSON 对象，不要输出任何额外解释。',
          '可用字段：',
          '- preset: "cn_inflow" | "cn_gainers" | "cn_active" | "cn_value" | "cn_kcb" | "cn_cyb" | "hk_hot" | "us_hot" | "etf_core" | "cbond"',
          '- board_name: A股行业或概念标准短名（如 "半导体"、"银行"、"化学制药"、"电力行业"，无特定行业则置 ""）',
          '- min_pe, max_pe, min_pb, max_pb, min_roe, min_mcap(亿), max_mcap(亿), min_chg(%), max_chg(%), min_turn(%), min_inflow_wan(万元，要求主力净流入时填 1): 数字或 null',
          '- sort_by: "inflow" | "roe" | "pe_asc" | "pb_asc" | "change_pct" | "mcap" | "turnover" | "amount" | ""',
          '- summary_tags: 字符串数组，列出 2 到 5 个简短中文生效条件标签（如 ["行业: 医药", "PE ≤ 20", "ROE ≥ 15%"]）',
        ].join('\n'),
        user: `用户选股输入：${rawQuery}`,
      });
      if (llmJson && typeof llmJson === 'object') {
        const pickNum = (a, b) => (toNum(a) !== null ? toNum(a) : toNum(b));
        merged = {
          preset: typeof llmJson.preset === 'string' && llmJson.preset ? llmJson.preset : localParsed.preset,
          board_name: localParsed.board_name || (typeof llmJson.board_name === 'string' ? llmJson.board_name.trim() : ''),
          min_pe: pickNum(localParsed.min_pe, llmJson.min_pe),
          max_pe: pickNum(localParsed.max_pe, llmJson.max_pe),
          min_pb: pickNum(localParsed.min_pb, llmJson.min_pb),
          max_pb: pickNum(localParsed.max_pb, llmJson.max_pb),
          min_roe: pickNum(localParsed.min_roe, llmJson.min_roe),
          min_mcap: pickNum(localParsed.min_mcap, llmJson.min_mcap),
          max_mcap: pickNum(localParsed.max_mcap, llmJson.max_mcap),
          min_chg: pickNum(localParsed.min_chg, llmJson.min_chg),
          max_chg: pickNum(localParsed.max_chg, llmJson.max_chg),
          min_turn: pickNum(localParsed.min_turn, llmJson.min_turn),
          min_inflow_wan: pickNum(localParsed.min_inflow_wan, llmJson.min_inflow_wan),
          sort_by: localParsed.sort_by || (typeof llmJson.sort_by === 'string' ? llmJson.sort_by : ''),
          summary_tags:
            Array.isArray(llmJson.summary_tags) && llmJson.summary_tags.length
              ? llmJson.summary_tags.map((x) => String(x)).slice(0, 6)
              : localParsed.summary_tags,
        };
      }
    } catch {
      // Degrade seamlessly to deterministic local rule compiler
    }
  }

  if (!merged.summary_tags.length) {
    merged.summary_tags = [`语义筛选: ${rawQuery.slice(0, 24)}`];
  }

  // Stage 2: Execute deterministic filter against REAL market data
  let scr = await fetchScreener(stateDir, merged);
  if ((!scr?.rows || scr.rows.length === 0) && merged.board_name) {
    // Relax strict secondary bounds if board pool had 0 exact hits while keeping board + primary sort
    const relaxed = {
      preset: merged.preset,
      board_name: merged.board_name,
      max_pe: merged.max_pe ? merged.max_pe * 1.35 : null,
      min_roe: merged.min_roe ? merged.min_roe * 0.75 : null,
      sort_by: merged.sort_by || 'inflow',
      summary_tags: [...merged.summary_tags, '已适度放宽边界'],
    };
    const retryScr = await fetchScreener(stateDir, relaxed);
    if (retryScr?.rows?.length) {
      merged = relaxed;
      scr = retryScr;
    }
  }

  // Optionally stream concise AI highlights of top matched real candidates
  if (params.stream_commentary !== false && cfg.configured && Array.isArray(scr?.rows) && scr.rows.length > 0) {
    const topRows = scr.rows.slice(0, 10);
    const reqId = String(params.req_id || `ai_scr_${Date.now()}`);
    const rowLines = topRows.map(
      (r, idx) =>
        `${idx + 1}. ${r.name} (${r.symbol}): 现价=${fmtNum(r.last, 2)} (${fmtSigned(r.change_pct, 2, '%')}) · 行业=${r.industry || '—'} · 市值=${fmtNum(r.mcap_yi, 1, '亿')} · PE=${fmtNum(r.pe_ttm, 1)} · PB=${fmtNum(r.pb, 2)} · ROE=${fmtNum(r.roe, 1, '%')} · 主力净流入=${fmtSigned(r.inflow_wan, 0, '万')}`
    );
    streamAiCompletion(stateDir, {
      reqId,
      cacheKey: `screener:${rawQuery.slice(0, 40)}`,
      scope: 'screener',
      symbolsKey: rawQuery.slice(0, 40),
      title: `AI 选股精评：${rawQuery.slice(0, 22)}`,
      tier: 'fast',
      config: params.ai_config || {},
      contextMeta: {
        known_symbols: topRows.map((r) => ({ symbol: r.symbol, name: r.name })),
        summary_line: `匹配 ${scr.total} 只真实标的 · ${merged.summary_tags.join(' · ')}`,
      },
      messages: [
        { role: 'system', content: baseSystemInstruction(cfg) },
        {
          role: 'user',
          content: `用户选股条件：${rawQuery}\n已生效筛选因子：${merged.summary_tags.join(' · ')}（共命中 ${scr.total} 只真实市场标的）\n\n## 前排真实候选标的\n${rowLines.join('\n')}\n\n请用精炼语言按【筛选结果总览】【前排重点标的亮点拆解（挑 2-3 只最契合条件的标的对比估值与资金面）】【排雷与择时留意点】输出点评。`,
        },
      ],
    }).catch(() => { /* emitted via ai_error */ });
  }

  return {
    query: rawQuery,
    filters: merged,
    applied_tags: merged.summary_tags,
    screener: scr,
  };
}

export async function dispatchAiAnalyze(stateDir, params = {}) {
  const reqId = String(params.req_id || `ai_${Date.now()}`);
  const scope = String(params.scope || 'stock');
  const aiCfgOverrides = params.ai_config || {};
  const cfg = resolveAiConfig(stateDir, aiCfgOverrides);

  let built;
  if (scope === 'pk') {
    built = await buildPkMessages(stateDir, params, cfg);
  } else if (scope === 'review') {
    built = await buildReviewMessages(stateDir, params, cfg);
  } else if (scope === 'portfolio') {
    built = await buildPortfolioMessages(stateDir, params, cfg);
  } else {
    built = await buildSingleStockMessages(stateDir, params, cfg);
  }

  // Append multi-turn follow-up conversation history if present
  const history = Array.isArray(params.history) ? params.history : [];
  let finalMessages = built.messages;
  let saveToDb = !params.is_followup;
  if (history.length > 0 && params.followup_question) {
    finalMessages = [
      ...built.messages,
      ...history.slice(-6).map((m) => ({
        role: m.role === 'assistant' ? 'assistant' : 'user',
        content: String(m.content || '').slice(0, 2400),
      })),
      { role: 'user', content: String(params.followup_question).trim() },
    ];
    saveToDb = false;
  }

  const tier = params.tier === 'fast' ? 'fast' : 'deep';

  // Launch streaming asynchronously; return immediate ack so RPC loop stays non-blocking!
  streamAiCompletion(stateDir, {
    reqId,
    cacheKey: built.cacheKey,
    scope: built.scope,
    symbolsKey: built.symbolsKey,
    title: built.title,
    tier,
    messages: finalMessages,
    contextMeta: built.contextMeta,
    config: aiCfgOverrides,
    saveToDb,
  }).catch(() => { /* handled inside streamAiCompletion */ });

  return {
    started: true,
    req_id: reqId,
    cache_key: built.cacheKey,
    scope: built.scope,
    symbols_key: built.symbolsKey,
    title: built.title,
    summary_line: built.contextMeta.summary_line || '',
    provider: cfg.provider,
    model: tier === 'fast' ? cfg.fast_model : cfg.deep_model,
  };
}
