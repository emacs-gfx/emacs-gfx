// Data-Grounded Financial Context Engine, Empirical Backtest Grounding, Trade Behavior Auditor
// & Two-Stage Quantitative + Technical-Pattern NL Screener for `egaf-market'.

import { toNum, roundN } from './http.mjs';
import { resolveSymbol, normalizePeriodCode } from './symbols.mjs';
import { loadSymbolNotes, loadRealHoldingsRaw, loadLedger } from './state-files.mjs';
import { getCachedBars, getPreviousAiAnalysis } from './storage.mjs';
import { fetchQuotesMap, fetchF5Snapshot } from './quotes.mjs';
import { fetchKline } from './kline.mjs';
import {
  aggregateDailyBars, enrichTechnicalIndicators,
  BACKTEST_PRESETS, runBacktestOnBars,
} from './indicators.mjs';
import {
  fetchF9Profile, fetchAnnouncementDetail, fetchMultiStockPk, fetchScreener,
  fetchSectorsAndBreadth, fetchReviewDispatch, fetchMarketRadar,
} from './research.mjs';
import { fetchOptionChainDispatch } from './options.mjs';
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

// Compute 20-day annualized realized Historical Volatility (HV20 %) from daily bars.
export function computeRealizedHv20(dailyBars) {
  const bars = Array.isArray(dailyBars) ? dailyBars.slice(-25) : [];
  if (bars.length < 12) return null;
  const logRets = [];
  for (let i = 1; i < bars.length; i++) {
    const c0 = toNum(bars[i - 1]?.close);
    const c1 = toNum(bars[i]?.close);
    if (c0 && c1 && c0 > 0 && c1 > 0) {
      logRets.push(Math.log(c1 / c0));
    }
  }
  if (logRets.length < 10) return null;
  const mean = logRets.reduce((a, b) => a + b, 0) / logRets.length;
  const variance =
    logRets.reduce((a, r) => a + (r - mean) ** 2, 0) / Math.max(1, logRets.length - 1);
  return roundN(Math.sqrt(variance) * Math.sqrt(252) * 100, 1);
}

// Run all 5 deterministic technical strategies on local daily bars (< 1 ms) so AI grounds
// technical commentary in actual empirical win rates instead of textbook clichés.
export function computeEmpiricalBacktestSummary(dailyBars) {
  const bars = Array.isArray(dailyBars) ? dailyBars.slice(-260) : [];
  if (bars.length < 40) return null;
  const keys = Object.keys(BACKTEST_PRESETS);
  const items = [];
  for (const k of keys) {
    const res = runBacktestOnBars(bars, { strategy: k });
    const st = res?.stats || {};
    items.push({
      strategy: k,
      label: BACKTEST_PRESETS[k].label,
      trades: Number(st.trades_count) || 0,
      win_rate_pct: toNum(st.win_rate_pct, 0) || 0,
      total_return_pct: toNum(st.total_return_pct, 0) || 0,
      buy_hold_pct: toNum(st.buy_hold_pct, 0) || 0,
      max_drawdown_pct: toNum(st.max_drawdown_pct, 0) || 0,
      profit_factor: toNum(st.profit_factor, 0) || 0,
    });
  }
  const active = items.filter((x) => x.trades >= 2);
  if (!active.length) return null;
  const sorted = [...active].sort(
    (a, b) => b.total_return_pct * 0.6 + b.win_rate_pct * 0.4 - (a.total_return_pct * 0.6 + a.win_rate_pct * 0.4)
  );
  const best = sorted[0];
  const worst = sorted[sorted.length - 1];
  const trendAvg =
    items
      .filter((x) => x.strategy === 'ma_cross' || x.strategy === 'macd_cross' || x.strategy === 'breakout20')
      .reduce((s, x) => s + x.total_return_pct, 0) / 3;
  const revAvg =
    items
      .filter((x) => x.strategy === 'rsi_reversion' || x.strategy === 'boll_break')
      .reduce((s, x) => s + x.total_return_pct, 0) / 2;
  const regime =
    trendAvg > revAvg + 4 && best.win_rate_pct >= 45
      ? '趋势动量主导（突破/顺势策略历史期望占优）'
      : revAvg > trendAvg + 4
        ? '箱体均值回归主导（追突破易吃假突破，回踩下轨/超卖低吸胜率更高）'
        : '震荡轮动体质（单一均线追涨胜率一般，需严控买点赔率）';
  return {
    bars_count: bars.length,
    buy_hold_pct: items[0]?.buy_hold_pct ?? 0,
    regime,
    best,
    worst,
    items,
  };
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

// Deterministic behavioral audit of real historical buy/sell transactions (`real_txns`).
export function analyzeTradingBehavior(txns = [], liveQuotes = {}) {
  if (!Array.isArray(txns) || txns.length < 2) return null;
  const sorted = [...txns].sort((a, b) => String(a.date || '').localeCompare(String(b.date || '')));
  const openLots = new Map(); // sym -> [{ qty, price, dateMs }]
  const closedRounds = [];
  let buyCount = 0;
  let sellCount = 0;
  let totalFees = 0;

  const parseDateMs = (s) => {
    const d = Date.parse(String(s || '').slice(0, 10));
    return Number.isFinite(d) ? d : null;
  };

  for (const t of sorted) {
    const act = String(t.action || '').toLowerCase();
    const sym = String(t.symbol || '').trim();
    const qty = toNum(t.qty, 0) || 0;
    const px = toNum(t.price, 0) || 0;
    const fee = toNum(t.fee, 0) || 0;
    const dtMs = parseDateMs(t.date);
    totalFees += fee;
    if (!sym || qty <= 0 || px <= 0) continue;

    if (act === 'buy' || act === 'init') {
      if (act === 'buy') buyCount += 1;
      const qList = openLots.get(sym) || [];
      qList.push({ qty, price: px, dateMs: dtMs });
      openLots.set(sym, qList);
    } else if (act === 'sell') {
      sellCount += 1;
      const qList = openLots.get(sym) || [];
      let rem = qty;
      let costSum = 0;
      let matchedQty = 0;
      let weightedDays = 0;
      let daysQty = 0;
      while (rem > 1e-6 && qList.length > 0) {
        const head = qList[0];
        const take = Math.min(rem, head.qty);
        costSum += take * head.price;
        matchedQty += take;
        if (dtMs && head.dateMs && dtMs >= head.dateMs) {
          weightedDays += take * ((dtMs - head.dateMs) / 86400000);
          daysQty += take;
        }
        head.qty -= take;
        rem -= take;
        if (head.qty <= 1e-6) qList.shift();
      }
      if (matchedQty > 0) {
        const avgEntry = costSum / matchedQty;
        const retPct = avgEntry > 0 ? ((px - avgEntry) / avgEntry) * 100 : 0;
        const pnl = (px - avgEntry) * matchedQty - fee;
        const holdDays = daysQty > 0 ? weightedDays / daysQty : null;
        closedRounds.push({ sym, pnl, ret_pct: retPct, hold_days: holdDays });
      }
    }
  }

  // Also check unrealized holding duration of deep losers vs winners
  const nowMs = Date.now();
  const unrealizedLoserDays = [];
  for (const [sym, lots] of openLots.entries()) {
    const remQty = lots.reduce((s, l) => s + l.qty, 0);
    if (remQty <= 1e-6) continue;
    const avgCost = lots.reduce((s, l) => s + l.qty * l.price, 0) / remQty;
    const curPx = toNum(liveQuotes[sym]?.last);
    const oldestMs = lots.find((l) => l.dateMs)?.dateMs;
    if (curPx && avgCost > 0 && curPx < avgCost * 0.92 && oldestMs) {
      unrealizedLoserDays.push(Math.round((nowMs - oldestMs) / 86400000));
    }
  }

  if (!closedRounds.length && !buyCount) return null;
  const wins = closedRounds.filter((r) => r.pnl > 0);
  const losses = closedRounds.filter((r) => r.pnl < 0);
  const winRate = closedRounds.length ? roundN((wins.length / closedRounds.length) * 100, 1) : null;
  const avgWinPct = wins.length ? roundN(wins.reduce((s, r) => s + r.ret_pct, 0) / wins.length, 2) : null;
  const avgLossPct = losses.length ? roundN(losses.reduce((s, r) => s + r.ret_pct, 0) / losses.length, 2) : null;
  const winHold = wins.filter((r) => r.hold_days !== null);
  const lossHold = losses.filter((r) => r.hold_days !== null);
  const avgWinDays = winHold.length ? roundN(winHold.reduce((s, r) => s + r.hold_days, 0) / winHold.length, 1) : null;
  const avgLossDays = lossHold.length ? roundN(lossHold.reduce((s, r) => s + r.hold_days, 0) / lossHold.length, 1) : null;

  const biases = [];
  if (avgWinPct !== null && avgLossPct !== null && Math.abs(avgLossPct) > avgWinPct * 1.25) {
    biases.push(`盈亏幅度倒挂（平均止盈 +${avgWinPct}% vs 平均止损 ${avgLossPct}%，存在赚小钱亏大钱倾向）`);
  }
  if (avgWinDays !== null && avgLossDays !== null && avgLossDays > avgWinDays * 1.6 + 3) {
    biases.push(`处置效应明显（盈利单平均仅拿 ${avgWinDays} 天就卖飞，亏损单平均扛单 ${avgLossDays} 天）`);
  }
  if (unrealizedLoserDays.length > 0 && Math.max(...unrealizedLoserDays) >= 25) {
    biases.push(`当前存在浮亏超 8% 且持仓达 ${Math.max(...unrealizedLoserDays)} 天的被动套牢仓位`);
  }

  return {
    buy_count: buyCount,
    sell_count: sellCount,
    closed_count: closedRounds.length,
    win_rate_pct: winRate,
    avg_win_pct: avgWinPct,
    avg_loss_pct: avgLossPct,
    avg_win_days: avgWinDays,
    avg_loss_days: avgLossDays,
    total_fees: roundN(totalFees, 2),
    biases,
  };
}

function resolveReferenceEquityAndFx(stateDir, sym, quoteMap = {}) {
  let equityCny = 200000;
  try {
    const ledger = loadLedger(stateDir);
    if (toNum(ledger?.cash, 0) > 10000) equityCny = toNum(ledger.cash);
  } catch { /* ignore */ }
  const holds = loadRealHoldingsRaw(stateDir);
  if (Array.isArray(holds) && holds.length > 0) {
    let realSum = 0;
    for (const h of holds) {
      const q = toNum(h.qty, 0) || 0;
      const c = toNum(quoteMap[h.symbol]?.last) ?? toNum(h.cost, 0) ?? 0;
      const fx = h.symbol?.startsWith('yh_') ? 7.18 : h.symbol?.startsWith('hk') ? 0.92 : 1.0;
      realSum += q * c * fx;
    }
    if (realSum >= 20000) equityCny = realSum;
  }
  const fxRate = sym.startsWith('yh_')
    ? toNum(quoteMap['yh_USDCNH=X']?.last, 7.18) || 7.18
    : sym.startsWith('hk')
      ? 0.92
      : 1.0;
  return { equityCny: roundN(equityCny, 0), fxRate };
}

function baseSystemInstruction(cfg, mode = 'standard') {
  const styleLine = AI_STYLE_PROMPTS[cfg.style] || AI_STYLE_PROMPTS.balanced;
  const customLine = cfg.custom_prompt ? `\n用户附加交易纪律：${cfg.custom_prompt}` : '';
  const devilRule =
    mode === 'devil'
      ? '\n5. 当前为【反方挑刺 / 做空与风控压力测试模式】：严禁顺从看多情绪说好话，必须站在苛刻的机构风控官与空头视角，专门拆解多头逻辑最脆弱的假设、筹码派发嫌疑、估值杀跌空间与止损纪律。'
      : '';
  return [
    '你是专业机构级量化与基本面投研决策副驾，内嵌于 EGAF Market 实时交易研究工作站。',
    '铁律：',
    '1. 严格基于下方提供的【实时盘口/多周期指标/本地真实回测胜率/筹码分布/F9同业估值与财报快照】客观推理，严禁编造快照中不存在的股价、财报数字、回测胜率或公告，严禁输出「建议立即买入/满仓抄底」等主观喊单字眼。',
    '2. 表达精炼锋利、结论先行，用【小标题】分段，要点用 `- ` 列出；严禁输出空洞客套、免责套话或教科书废话。',
    '3. 给出单股关键价位时，明确写出「支撑位 X.XX」「压力位 X.XX」「防守位 X.XX」（使用精确数字），工作站会自动将其编译为扣费净赔率（R:R）、风控上限手数、一键条件计划单、预警与水平画线。',
    `4. 分析视角：${styleLine}${customLine}${devilRule}`,
  ].join('\n');
}

export async function buildSingleStockMessages(stateDir, params = {}, cfg = {}) {
  const sym = await resolveSymbol(params.symbol || 'sh601899');
  const period = normalizePeriodCode(params.period || '1D');
  const adj = params.adj || 'qfq';
  const isDevil = params.mode === 'devil';

  const [qmap, f5, activeKl, dailyKl, f9, radar] = await Promise.all([
    fetchQuotesMap([sym, 'yh_USDCNH=X']).catch(() => ({})),
    fetchF5Snapshot(sym, null, stateDir).catch(() => null),
    fetchKline(sym, { period, adj, days: 260, state_dir: stateDir }).catch(() => null),
    period === '1D'
      ? Promise.resolve(null)
      : fetchKline(sym, { period: '1D', adj, days: 260, state_dir: stateDir }).catch(() => null),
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
  const bt = computeEmpiricalBacktestSummary(dBars);

  const wBarsRaw = dBars.length >= 20 ? aggregateDailyBars(dBars, '1W') : [];
  const wBars = wBarsRaw.length ? enrichTechnicalIndicators(wBarsRaw) : [];
  const lastW = wBars.at(-1) || {};

  const ov = f9?.overview || {};
  const vband = f9?.valuation_band || {};
  const fins = Array.isArray(f9?.financials) ? f9.financials.slice(0, 4) : [];
  const peers = Array.isArray(f9?.peers) ? f9.peers : [];
  const holders = Array.isArray(f9?.shareholders) ? f9.shareholders.slice(0, 6) : [];
  const reports = Array.isArray(f9?.reports) ? f9.reports.slice(0, 4) : [];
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

  lines.push(`### 2. 多周期技术形态、CYQ 筹码与本地真实历史回测胜率`);
  if (dBars.length) {
    lines.push(
      `- 日K均线与布林: MA5=${fmtNum(lastD.ma5, dec)} (前一日${fmtNum(prevD.ma5, dec)}) · MA10=${fmtNum(lastD.ma10, dec)} · MA20=${fmtNum(lastD.ma20, dec)} · MA60=${fmtNum(lastD.ma60, dec)} · BOLL下/中/上=${fmtNum(lastD.boll_dn, dec)}/${fmtNum(lastD.boll_mid, dec)}/${fmtNum(lastD.boll_up, dec)}`
    );
    lines.push(
      `- 日K动量与区间: MACD(DIF=${fmtNum(lastD.macd_dif, 3)}, DEA=${fmtNum(lastD.macd_dea, 3)}, 柱=${fmtSigned(lastD.macd_hist, 3)}) · KDJ(${fmtNum(lastD.kdj_k, 1)}/${fmtNum(lastD.kdj_d, 1)}/${fmtNum(lastD.kdj_j, 1)}) · RSI6/12/24=${fmtNum(lastD.rsi6, 1)}/${fmtNum(lastD.rsi12, 1)}/${fmtNum(lastD.rsi24, 1)} · 20日高低=${fmtNum(lo20, dec)}..${fmtNum(hi20, dec)} · 60日高低=${fmtNum(lo60, dec)}..${fmtNum(hi60, dec)}`
    );
    lines.push(
      `- 近10个交易日收盘: ${dBars.slice(-10).map((b) => `${String(b.day).slice(5)}:${fmtNum(b.close, dec)}(${fmtSigned(b.change_pct, 1, '%')})`).join(', ')}`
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
  if (bt) {
    lines.push(
      `- 近${bt.bars_count}日5策略真实回测验证 (买入持有基准 ${fmtSigned(bt.buy_hold_pct, 1, '%')}): 股性诊断=${bt.regime} · 最优策略=${bt.best.label}(${bt.best.trades}次, 胜率${bt.best.win_rate_pct}%, 累计${fmtSigned(bt.best.total_return_pct, 1, '%')}) · 最劣策略=${bt.worst.label}(${bt.worst.trades}次, 胜率${bt.worst.win_rate_pct}%, 累计${fmtSigned(bt.worst.total_return_pct, 1, '%')})`
    );
    lines.push(
      `  全策略分布: ${bt.items.map((x) => `${x.label.split(' ')[0]}[胜率${x.win_rate_pct}%/收益${fmtSigned(x.total_return_pct, 1, '%')}/${x.trades}笔]`).join(' · ')}`
    );
  }

  lines.push(`### 3. F9 基本面、同业可比估值、股东动向与研报一致预期`);
  lines.push(
    `- 核心估值与盈利: 行业=${ov.industry || q.market || '—'} · 总市值=${fmtNum(ov.total_cap_yi, 1, '亿')} · PE(TTM)=${fmtNum(ov.pe_ttm ?? f5?.pe_ttm, 2)} · PB=${fmtNum(ov.pb ?? f5?.pb, 2)} · ROE=${fmtNum(ov.roe, 2, '%')} · 毛利率=${fmtNum(ov.gross_margin, 2, '%')} · 净利率=${fmtNum(ov.net_margin, 2, '%')} · 资产负债率=${fmtNum(ov.debt_ratio, 2, '%')}`
  );
  if (vband?.pe) {
    lines.push(
      `- 近3年PE历史分位: ${vband.zone || ''} · 分位 ${fmtNum(vband.pe.percentile, 1, '%')} (P20=${fmtNum(vband.pe.p20, 1)}, 中位数=${fmtNum(vband.pe.median, 1)}, P80=${fmtNum(vband.pe.p80, 1)})`
    );
  }
  if (peers.length >= 2) {
    const peerComps = peers.filter((p) => !p.is_self && !p.is_avg && toNum(p.pe_ttm, 0) > 0);
    const peerPes = peerComps.map((p) => toNum(p.pe_ttm)).filter(Boolean).sort((a, b) => a - b);
    const medPe = peerPes.length ? peerPes[Math.floor(peerPes.length / 2)] : null;
    lines.push(
      `- 同行业可比公司估值${medPe ? ` (可比PE中位数 ${fmtNum(medPe, 1)})` : ''}: ${peers.filter((p) => !p.is_avg).slice(0, 5).map((p) => `${p.name}${p.is_self ? '[本股]' : ''}(市值${fmtNum(p.mcap_yi, 0, '亿')}/PE=${fmtNum(p.pe_ttm, 1)}/PB=${fmtNum(p.pb, 2)}/ROE=${fmtNum(p.roe, 1, '%')})`).join(' | ')}`
    );
  }
  if (fins.length) {
    lines.push(
      `- 近期财报趋势: ${fins.map((f) => `${f.report}: 营收${fmtNum(f.revenue_yi, 1, '亿')}(同比${fmtSigned(f.rev_yoy, 1, '%')}), 归母净利${fmtNum(f.profit_yi, 2, '亿')}(同比${fmtSigned(f.profit_yoy, 1, '%')})`).join(' | ')}`
    );
  }
  if (holders.length) {
    lines.push(
      `- 前排流通股东变动: ${holders.slice(0, 5).map((h) => `${String(h.name || '').slice(0, 14)}(${fmtNum(h.ratio_pct, 2, '%')}, ${h.change || '不变'})`).join(' · ')}`
    );
  }
  if (reports.length) {
    lines.push(
      `- 近期券商研报评级: ${reports.map((r) => `[${r.date}] ${r.org}:${r.rating}${r.pe_next ? `(预测PE=${r.pe_next})` : ''}《${String(r.title || '').slice(0, 26)}》`).join(' | ')}`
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

  // Post-Mortem Thesis Continuity: inject previous saved AI thesis if available!
  const prevThesis = !isDevil ? getPreviousAiAnalysis(stateDir, `stock:${sym}`) : null;
  if (prevThesis && prevThesis.content) {
    const prevPx = toNum(prevThesis.ref_price) ?? toNum(prevThesis.meta?.ref_price);
    const driftPct = prevPx && prevPx > 0 && lastPx ? roundN(((lastPx - prevPx) / prevPx) * 100, 2) : null;
    const prevLv = (prevThesis.meta?.actions?.levels || [])
      .map((l) => `${l.tag}${l.price_text || l.price}`)
      .join('/');
    lines.push(
      `### 上次 AI 研判快照回溯（后验复盘锚点）`,
      `- 上次研判日期: ${prevThesis.trade_date || '近期'} · 当时基准价: ${fmtNum(prevPx, dec)}${driftPct !== null ? ` · 至今真实涨跌: ${fmtSigned(driftPct, 2, '%')}` : ''}${prevLv ? ` · 原定关键位: ${prevLv}` : ''}`,
      `- 上次核心摘要: ${String(prevThesis.content).replace(/\s+/g, ' ').slice(0, 220)}…`
    );
  }

  const { equityCny, fxRate } = resolveReferenceEquityAndFx(stateDir, sym, qmap);
  const knownSyms = [
    { symbol: sym, name },
    ...peers.filter((p) => p.symbol && !p.is_self && !p.is_avg).slice(0, 4).map((p) => ({ symbol: p.symbol, name: p.name })),
  ];

  const defaultQuestion = isDevil
    ? '请启动【反方挑刺与做空风控压力测试】，严格按【多头逻辑最脆弱的 3 个死穴】【筹码派发或技术假突破隐患（结合本地回测最劣策略）】【同业估值对比与业绩杀估值下行空间】【硬性止损防守位与交易纪律检查清单 Checklist】四块冷酷审视，并标出支撑位、压力位与防守位价格。'
    : prevThesis
      ? '请按【1. 前次复盘与多空/相对板块强弱评分（核验上次关键位得失与预期差）】【2. 实证回测股性与关键价位（明确写出支撑位、压力位与失效防守位价格）】【3. 资金催化与近端排雷（财报/解禁/同业估值分位）】【4. 交易纪律检查清单 Checklist（列明客观入场确认条件、以损定仓盈亏比门槛与观望不交易边界）】四段决策结构给出深度研判。'
      : '请按【1. 多空趋势与相对板块强弱评分】【2. 实证回测股性与关键价位（明确写出支撑位、压力位与失效防守位价格）】【3. 资金催化与近端排雷（财报/解禁/同业估值分位）】【4. 交易纪律检查清单 Checklist（列明客观入场确认条件、以损定仓盈亏比门槛与观望不交易边界）】四段决策结构给出深度研判。';

  const userQuestion = params.prompt ? String(params.prompt).trim() : defaultQuestion;
  const shortCode = sym.replace(/^[a-z]+_?/i, '');

  return {
    scope: 'stock',
    symbolsKey: sym,
    cacheKey: isDevil ? `devil:${sym}` : `stock:${sym}`,
    title: isDevil ? `${name} (${shortCode}) 反方挑刺与风控压力测试` : `${name} (${shortCode}) 深度诊股`,
    contextMeta: {
      symbol: sym,
      name,
      ref_price: lastPx,
      decimals: dec,
      equity_cny: equityCny,
      fx_rate: fxRate,
      risk_pct: cfg.risk_pct || 1.0,
      known_symbols: knownSyms,
      summary_line: `${name} 现价 ${fmtNum(lastPx, dec)} (${fmtSigned(q.change_pct ?? lastD.change_pct, 2, '%')}) · PE ${fmtNum(ov.pe_ttm ?? f5?.pe_ttm, 1)} · 获利盘 ${cyq ? cyq.profit_ratio_pct + '%' : '—'}${bt ? ` · 最优回测 ${bt.best.win_rate_pct}%` : ''}`,
    },
    messages: [
      { role: 'system', content: baseSystemInstruction(cfg, isDevil ? 'devil' : 'standard') },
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
      enable_trade_plan: false,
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
    `- 沪深京三市广度: 上涨 ${br.up ?? '—'} 家 / 下跌 ${br.down ?? '—'} 家 / 平盘 ${br.flat ?? '—'} 家 · 三市成交 ${br.turnover_yi ?? '—'} 亿 (较昨日同刻 ${br.turnover_delta_text || '—'} · 预计全天 ${br.preview_turnover_text || '—'})`,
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
    : '请按【1. 盘面量能与多空情绪周期评分】【2. 主线板块相对强弱与持续性甄别】【3. 退潮/亏钱效应排雷项】【4. 次日交易纪律检查清单 Checklist（仓位上限、出手前提与风控禁区）】四段结构给出复盘结论。';

  return {
    scope: 'review',
    symbolsKey: today,
    cacheKey: `review:${today}`,
    title: `全市场盘面广度与主线复盘 (${today})`,
    contextMeta: {
      enable_trade_plan: false,
      known_symbols: knownSyms,
      summary_line: `上涨 ${br.up ?? 0} / 下跌 ${br.down ?? 0} · 三市 ${br.turnover_yi ?? '—'} 亿 (${br.turnover_delta_text || '—'})`,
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
        industry: it.industry || it.market || 'CN',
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
        industry: p.market || 'CN',
        qty: p.qty,
        cost: p.avg_price ?? p.entry,
        last: p.last,
        mv_cny: p.market_value,
        pnl_cny: p.unrealized_pnl ?? p.pnl,
        pnl_pct: p.unrealized_pct ?? p.pnl_pct,
        weight_pct: simSnap?.equity > 0 ? roundN((p.market_value / simSnap.equity) * 100, 1) : null,
        change_pct: p.today_pct,
      }));

  const br = secBr?.breadth || {};
  const lines = [
    `## ${useReal ? '实盘持仓账本与历史交割行为' : '模拟盘账户'}深度诊断快照`,
    useReal
      ? `- 组合总市值(折人民币): ${fmtNum(realSnap.total_value_cny, 2)} · 总成本: ${fmtNum(realSnap.total_cost_cny, 2)} · 累计浮盈亏: ${fmtSigned(realSnap.total_pnl_cny, 2)} (${fmtSigned(realSnap.total_return_pct ?? realSnap.total_pnl_pct, 2, '%')}) · 已实现盈亏: ${fmtSigned(realSnap.realized_pnl_cny, 2)} · 当日盈亏: ${fmtSigned(realSnap.today_pnl_cny, 2)}`
      : `- 账户总权益: ${fmtNum(simSnap?.equity, 2)} · 可用现金: ${fmtNum(simSnap?.cash, 2)} · 持仓市值: ${fmtNum(simSnap?.market_value, 2)} · 浮动盈亏: ${fmtSigned(simSnap?.unrealized_pnl, 2)} · 历史胜率: ${fmtNum(simSnap?.win_rate, 1, '%')}`,
    `- 当日市场环境: 上涨 ${br.up ?? '—'} / 下跌 ${br.down ?? '—'} · 三市成交 ${br.turnover_yi ?? '—'} 亿`,
  ];

  if (useReal) {
    lines.push(
      `- 组合净值风险指标: 单位净值 ${fmtNum(realSnap.nav, 4)} · 历史最大回撤 ${fmtSigned(realSnap.max_drawdown_pct, 2, '%')} · 年化夏普 ${fmtNum(realSnap.sharpe_ratio, 2)} · 第一大重仓占比 ${fmtNum(realSnap.top_weight_pct, 1, '%')} · 累计交易税费 ¥${fmtNum(realSnap.total_fees_cny, 2)}`
    );
    if (Array.isArray(realSnap.industries) && realSnap.industries.length) {
      lines.push(
        `- 真实行业暴露分布: ${realSnap.industries.slice(0, 6).map((ind) => `${ind.name || ind.industry}(${fmtNum(ind.weight_pct, 1, '%')})`).join(' · ')}`
      );
    }
    if (Array.isArray(realSnap.currencies) && realSnap.currencies.length > 1) {
      lines.push(
        `- 跨币种敞口: ${realSnap.currencies.map((c) => `${c.currency}(${fmtNum(c.weight_pct, 1, '%')})`).join(' · ')}`
      );
    }
    const qLookup = {};
    for (const it of items) qLookup[it.symbol] = { last: it.last };
    const behav = analyzeTradingBehavior(realSnap.txns || [], qLookup);
    if (behav) {
      lines.push(
        `### 历史交割单交易行为体检 (共买 ${behav.buy_count} 笔 / 卖 ${behav.sell_count} 笔 / 完结 ${behav.closed_count} 轮)`,
        `- 已平仓胜率: ${fmtNum(behav.win_rate_pct, 1, '%')} · 平均盈利幅度: ${fmtSigned(behav.avg_win_pct, 2, '%')} (平均持股 ${fmtNum(behav.avg_win_days, 1, '天')}) · 平均亏损幅度: ${fmtSigned(behav.avg_loss_pct, 2, '%')} (平均持股 ${fmtNum(behav.avg_loss_days, 1, '天')})`
      );
      if (behav.biases.length) {
        lines.push(`- 识别到的行为偏差预警: ${behav.biases.join('；')}`);
      }
    }
  }

  lines.push(
    `### 当前持仓明细 (${items.length} 只)`,
    ...(items.length
      ? items.map(
          (it) =>
            `- ${it.name} (${it.symbol}, 行业:${it.industry}): 仓位权重=${fmtNum(it.weight_pct, 1, '%')} · 成本=${fmtNum(it.cost, 3)} · 现价=${fmtNum(it.last, 3)} · 今日=${fmtSigned(it.change_pct, 2, '%')} · 浮盈亏=${fmtSigned(it.pnl_pct, 2, '%')} (${fmtSigned(it.pnl_cny, 0)}元)`
        )
      : ['- 当前暂无持仓记录（可结合空仓环境给出建仓方向与仓位管理建议）。'])
  );

  const userQuestion = params.prompt
    ? String(params.prompt).trim()
    : '请按【行业/币种集中度与组合风险评估】【历史交割单行为偏差与盈亏归因】【持仓强弱去留与调仓风控纪律】给出具体可执行诊断。';

  return {
    scope: 'portfolio',
    symbolsKey: useReal ? 'real' : 'sim',
    cacheKey: `portfolio:${useReal ? 'real' : 'sim'}`,
    title: `${useReal ? '实盘持仓与交易行为' : '模拟盘持仓组合'}深度体检`,
    contextMeta: {
      symbol: items[0]?.symbol || '',
      enable_trade_plan: false,
      known_symbols: items.map((it) => ({ symbol: it.symbol, name: it.name })),
      summary_line: `${useReal ? '实盘' : '模拟盘'} ${items.length} 只持仓 · 首仓 ${fmtNum(realSnap?.top_weight_pct, 1, '%')}${realSnap?.sharpe_ratio != null ? ` · 夏普 ${realSnap.sharpe_ratio}` : ''}`,
    },
    messages: [
      { role: 'system', content: baseSystemInstruction(cfg) },
      { role: 'user', content: `${lines.join('\n')}\n\n## 诊断请求\n${userQuestion}` },
    ],
  };
}

// Workspace 5: Options Chain, IV vs HV20 Pricing & Multi-Leg Strategy Copilot (`scope: 'options'`)
export async function buildOptionsMessages(stateDir, params = {}, cfg = {}) {
  const underlying = String(params.underlying || '510050').trim();
  const expiry = String(params.expiry || '').trim();
  const chain = await fetchOptionChainDispatch(underlying, expiry, stateDir);
  const spotSym = chain?.spot_symbol || (underlying.match(/^\d{6}$/) ? (underlying.startsWith('15') ? `sz${underlying}` : `sh${underlying}`) : `yh_${underlying.toUpperCase()}`);
  const spotKl = await fetchKline(spotSym, { period: '1D', adj: 'qfq', days: 60, include_f5: false, state_dir: stateDir }).catch(() => null);
  const hv20 = computeRealizedHv20(spotKl?.bars || []);

  const spot = toNum(chain?.spot);
  const atmStrike = toNum(chain?.atm_strike);
  const atmIv = toNum(chain?.atm_iv);
  const ivSpread = atmIv !== null && hv20 !== null ? roundN(atmIv - hv20, 1) : null;
  const rows = Array.isArray(chain?.rows) ? chain.rows : [];
  const atmIdx = Math.max(0, rows.findIndex((r) => r.is_atm));
  const nearRows = rows.slice(Math.max(0, atmIdx - 3), Math.min(rows.length, atmIdx + 4));

  const lines = [
    `## 期权链与波动率曲面快照：${chain?.name || underlying} · 到期日 ${chain?.expiry || expiry || '当月'} (剩余 ${chain?.days_left ?? '—'} 天)`,
    `- 标的最新价: ${fmtNum(spot, 3)} · 平值行权价(ATM): ${fmtNum(atmStrike, 3)} · 合约乘数: ${chain?.multiplier ?? '—'}`,
    `- 波动率定价对比: 平值隐波 ATM IV=${fmtNum(atmIv, 1, '%')} · 标的20日历史实际波动率 HV20=${fmtNum(hv20, 1, '%')}${ivSpread !== null ? ` · 隐波溢价(IV-HV20)=${fmtSigned(ivSpread, 1, '%')} (${ivSpread > 3 ? '期权偏贵，卖方/价差占优' : ivSpread < -2 ? '期权折价便宜，买方性价比高' : '隐波定价合理'})` : ''}`,
    `- 情绪与痛点: 持仓PCR=${fmtNum(chain?.pcr_oi, 2)} · 成交PCR=${fmtNum(chain?.pcr_vol, 2)} · 最大痛点(Max Pain)=${fmtNum(chain?.max_pain, 3)} · 认购总持仓=${chain?.total_call_oi ?? '—'} / 认沽总持仓=${chain?.total_put_oi ?? '—'}`,
    `### 平值附近核心行权价 T 型矩阵与 Greeks`,
    ...nearRows.map(
      (r) =>
        `- 行权价 ${r.strike}${r.is_atm ? '[ATM]' : ''}: 购Call=${fmtNum(r.C_last, 4)}(IV=${fmtNum(r.C_iv, 1, '%')}, Δ=${fmtNum(r.C_delta, 2)}, Θ=${fmtNum(r.C_theta, 4)}, OI=${r.C_oi ?? 0}) | 沽Put=${fmtNum(r.P_last, 4)}(IV=${fmtNum(r.P_iv, 1, '%')}, Δ=${fmtNum(r.P_delta, 2)}, Θ=${fmtNum(r.P_theta, 4)}, OI=${r.P_oi ?? 0})`
    ),
  ];

  const optLegs = Array.isArray(params.opt_legs) ? params.opt_legs : [];
  if (optLegs.length) {
    lines.push(
      `### 用户当前正在试算的策略组合腿 (${params.strategy_preset || '自定义'})`,
      ...optLegs.map(
        (lg) =>
          `- ${lg.dir === 'short' ? '卖出' : '买入'} ${lg.qty || 1}张 ${lg.side === 'put' ? '认沽Put' : '认购Call'} 行权价=${lg.strike} 权利金=${fmtNum(lg.price, 4)} (Δ=${fmtNum(lg.delta, 3)}, Θ=${fmtNum(lg.theta, 4)}, Vega=${fmtNum(lg.vega, 4)})`
      )
    );
  }

  const userQuestion = params.prompt
    ? String(params.prompt).trim()
    : '请按【隐含波动率定价高低与多空持仓墙解读(对比 IV 与 HV20、Max Pain)】【不同预期下的最优期权策略选型(直股 vs 垂直价差 vs 备兑 vs 跨式，给出具体行权价搭配)】【Theta 时间衰减与 Vega/Gamma 风控要点】给出专业期权策略建议。';

  const expKey = chain?.expiry || expiry || 'near';
  return {
    scope: 'options',
    symbolsKey: `${underlying}:${expKey}`,
    cacheKey: `options:${underlying}:${expKey}`,
    title: `${chain?.name || underlying} (${expKey}) 期权策略与波动率研判`,
    contextMeta: {
      symbol: spotSym,
      enable_trade_plan: false,
      known_symbols: spotSym ? [{ symbol: spotSym, name: chain?.name || underlying }] : [],
      summary_line: `现价 ${fmtNum(spot, 3)} · ATM IV ${fmtNum(atmIv, 1, '%')}${hv20 !== null ? ` vs HV20 ${hv20}%` : ''} · 痛点 ${fmtNum(chain?.max_pain, 3)} · ${chain?.days_left ?? '—'}天到期`,
    },
    messages: [
      { role: 'system', content: baseSystemInstruction(cfg) },
      { role: 'user', content: `${lines.join('\n')}\n\n## 期权研判请求\n${userQuestion}` },
    ],
  };
}

// Announcement Full-Text Deep Dissection (`scope: 'announcement'`)
export async function buildAnnouncementMessages(stateDir, params = {}, cfg = {}) {
  const sym = await resolveSymbol(params.symbol || 'sh601899');
  const artCode = String(params.art_code || '').trim();
  const [qmap, kl, doc] = await Promise.all([
    fetchQuotesMap([sym]).catch(() => ({})),
    fetchKline(sym, { period: '1D', adj: 'qfq', days: 30, include_f5: false, state_dir: stateDir }).catch(() => null),
    artCode ? fetchAnnouncementDetail(artCode, stateDir).catch(() => null) : Promise.resolve(null),
  ]);

  const q = qmap[sym] || kl?.quote || { symbol: sym, name: sym };
  const title = String(params.ann_title || doc?.title || '公司公告').trim();
  const annDate = String(params.ann_date || doc?.date || '').trim();
  const rawBody = String(params.ann_body || doc?.content || '').trim();
  const bodyExcerpt = rawBody
    ? rawBody.slice(0, 3800)
    : '（该公告原文为扫描 PDF 附件，请基于公告标准标题语义与近期股价提前反应程度拆解核心关注点与核查清单）';

  const bars = Array.isArray(kl?.bars) ? kl.bars : [];
  const cLast = toNum(q.last) ?? toNum(bars.at(-1)?.close);
  const c5Ago = bars.length >= 6 ? toNum(bars.at(-6)?.close) : null;
  const ret5d = cLast && c5Ago && c5Ago > 0 ? roundN(((cLast - c5Ago) / c5Ago) * 100, 2) : null;

  const lines = [
    `## 标的：${q.name || sym} (${sym}) · 现价 ${fmtNum(cLast, 2)} (今日 ${fmtSigned(q.change_pct, 2, '%')}${ret5d !== null ? ` · 近5日累计 ${fmtSigned(ret5d, 2, '%')}` : ''})`,
    `## 公告标题：[${annDate || '最新'}] ${title}`,
    `### 公告正文摘录`,
    bodyExcerpt,
  ];

  const userQuestion = params.prompt
    ? String(params.prompt).trim()
    : '请按【核心条款与关键数字提炼】【实质利好/利空定性与对业绩/股本摊薄影响】【公告前后股价预期差审视（防利好兑现或排查隐藏风险条款）】【操作应对建议】给出精炼拆解。';

  return {
    scope: 'announcement',
    symbolsKey: sym,
    cacheKey: `ann:${sym}:${artCode || title.slice(0, 24)}`,
    title: `公告深度解读：${title.slice(0, 26)}`,
    contextMeta: {
      symbol: sym,
      name: q.name || sym,
      enable_trade_plan: false,
      known_symbols: [{ symbol: sym, name: q.name || sym }],
      summary_line: `${q.name || sym} · ${annDate || '最新公告'} · 近5日 ${fmtSigned(ret5d, 2, '%')}`,
    },
    messages: [
      { role: 'system', content: baseSystemInstruction(cfg) },
      { role: 'user', content: `${lines.join('\n')}\n\n## 解读请求\n${userQuestion}` },
    ],
  };
}

// Event-Driven Intraday Alert Attribution (`scope: 'alert'`)
export async function buildAlertAttributionMessages(stateDir, params = {}, cfg = {}) {
  const sym = await resolveSymbol(params.symbol || 'sh601899');
  const ruleLabel = String(params.rule_label || '异动触发').trim();
  const trigMsg = String(params.alert_message || '').trim();
  const trigAt = String(params.triggered_at || '').trim();

  const [qmap, f5, secBr, tele, radar] = await Promise.all([
    fetchQuotesMap([sym]).catch(() => ({})),
    fetchF5Snapshot(sym, null, stateDir).catch(() => null),
    fetchSectorsAndBreadth('industry', stateDir).catch(() => null),
    fetchReviewDispatch('telegraph', stateDir).catch(() => null),
    fetchMarketRadar(sym).catch(() => null),
  ]);

  const q = qmap[sym] || { symbol: sym, name: sym };
  const name = q.name || sym;
  const ind = f5?.industry || '';
  const sectors = Array.isArray(secBr?.sectors) ? secBr.sectors : [];
  const matchedSector = ind
    ? sectors.find((s) => s.name.includes(ind) || ind.includes(s.name))
    : null;
  const br = secBr?.breadth || {};
  const allTele = Array.isArray(tele?.items) ? tele.items : [];
  const kw = name.slice(0, 2);
  const relTele = allTele
    .filter((t) => {
      const txt = `${t.title || ''} ${t.content || ''}`;
      return (kw && txt.includes(kw)) || (ind && txt.includes(ind.slice(0, 2)));
    })
    .slice(0, 4);
  const topTele = (relTele.length ? relTele : allTele.slice(0, 4)).map(
    (t) => `[${t.time || ''}] ${String(t.title || t.content || '').slice(0, 75)}`
  );

  const lines = [
    `## 预警触发事件：${name} (${sym}) · ${ruleLabel}`,
    `- 触发详情: ${trigMsg || ruleLabel} (时间: ${trigAt || '刚刚'})`,
    `- 标的实时盘口: 现价 ${fmtNum(q.last, 2)} (${fmtSigned(q.change_pct, 2, '%')}) · 量比 ${fmtNum(f5?.vol_ratio, 2)} · 换手 ${fmtNum(f5?.turnover_pct, 2, '%')} · 委比 ${fmtSigned(f5?.weibi, 2, '%')}${f5?.capital_flow ? ` · 当日主力净额 ${fmtSigned(toNum(f5.capital_flow.main_net, 0) / 1e4, 0, '万')}` : ''}`,
    `- 大盘环境对照: 三市上涨 ${br.up ?? '—'} / 下跌 ${br.down ?? '—'} · 成交 ${br.turnover_yi ?? '—'} 亿 (${br.turnover_delta_text || '—'})`,
    matchedSector
      ? `- 所属板块联动 (${matchedSector.name}): 板块涨跌 ${fmtSigned(matchedSector.change_pct, 2, '%')} · 主力净额 ${fmtSigned(matchedSector.inflow_yi, 2, '亿')} · 板块内涨/跌家数 ${matchedSector.up_count}/${matchedSector.down_count} · 领涨股 ${matchedSector.leader || '—'}`
      : `- 行业排位参考: 领涨板块 ${sectors.slice(0, 3).map((s) => `${s.name}(${fmtSigned(s.change_pct, 2, '%')})`).join(' / ')}`,
  ];
  if (Array.isArray(radar?.items) && radar.items.length) {
    lines.push(`- 盘口大单异动: ${radar.items.slice(0, 4).map((r) => `${r.time} ${r.type} ${r.detail}`).join(' | ')}`);
  }
  if (topTele.length) {
    lines.push(`- 关联/最新 7x24 电报: ${topTele.join('；')}`);
  }

  const userQuestion = params.prompt
    ? String(params.prompt).trim()
    : '请快速按【异动驱动归因（区分大盘系统性波动 / 板块共振 / 个股独立资金或消息驱动）】【盘口量价真伪甄别（真突破/主力抢筹 还是 诱多/恐慌假摔）】【即时应对纪律】三块给出果断判断。';

  return {
    scope: 'alert',
    symbolsKey: sym,
    cacheKey: `alert:${sym}:${ruleLabel}`,
    title: `异动预警归因：${name} (${ruleLabel})`,
    contextMeta: {
      symbol: sym,
      name,
      ref_price: toNum(q.last),
      enable_trade_plan: false,
      known_symbols: [{ symbol: sym, name }],
      summary_line: `${name} ${fmtSigned(q.change_pct, 2, '%')}${matchedSector ? ` · ${matchedSector.name} ${fmtSigned(matchedSector.change_pct, 2, '%')}` : ''} · 三市涨${br.up ?? '—'}/跌${br.down ?? '—'}`,
    },
    messages: [
      { role: 'system', content: baseSystemInstruction(cfg) },
      { role: 'user', content: `${lines.join('\n')}\n\n## 归因请求\n${userQuestion}` },
    ],
  };
}

// ------------------------------------------------------------------ Two-Stage Quantitative + Technical-Pattern NL Screener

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

export const TECH_PATTERN_LABELS = {
  ma20_pullback: '技术: 回踩20日线企稳',
  ma_bull: '技术: 均线多头排列',
  macd_golden: '技术: MACD水上金叉/翻红',
  rsi_oversold: '技术: RSI超卖区间',
  breakout20: '技术: 突破20日新高',
  boll_lower: '技术: 回踩布林下轨',
};

export function evaluateBarsTechPattern(rawBars, pattern) {
  if (!pattern || !Array.isArray(rawBars) || rawBars.length < 22) return { matched: false, badge: '' };
  const bars = rawBars.slice(-65).map((b) => ({ ...b }));
  if (bars[bars.length - 1].ma20 === undefined || bars[bars.length - 1].macd_dif === undefined) {
    enrichTechnicalIndicators(bars);
  }
  const cur = bars[bars.length - 1];
  const prev = bars[bars.length - 2] || cur;
  const prev5 = bars[Math.max(0, bars.length - 6)] || prev;
  const c = toNum(cur.close);
  if (!c || c <= 0) return { matched: false, badge: '' };

  switch (pattern) {
    case 'ma20_pullback': {
      const ma20 = toNum(cur.ma20);
      const ma20Prev5 = toNum(prev5.ma20, ma20);
      if (!ma20 || ma20 <= 0) return { matched: false, badge: '' };
      const distPct = ((c - ma20) / ma20) * 100;
      const ok = distPct >= -2.8 && distPct <= 4.0 && ma20 >= ma20Prev5 * 0.992;
      return { matched: ok, badge: ok ? `距MA20 ${distPct >= 0 ? '+' : ''}${distPct.toFixed(1)}%` : '' };
    }
    case 'ma_bull': {
      const ma5 = toNum(cur.ma5);
      const ma10 = toNum(cur.ma10);
      const ma20 = toNum(cur.ma20);
      const ok = Boolean(ma5 && ma10 && ma20 && c >= ma5 * 0.995 && ma5 >= ma10 && ma10 >= ma20);
      return { matched: ok, badge: ok ? 'MA5>10>20多头' : '' };
    }
    case 'macd_golden': {
      const dif = toNum(cur.macd_dif ?? cur.dif);
      const dea = toNum(cur.macd_dea ?? cur.dea);
      const pDif = toNum(prev.macd_dif ?? prev.dif);
      const pDea = toNum(prev.macd_dea ?? prev.dea);
      const hist = toNum(cur.macd_hist, 0);
      const ok = Boolean(dif !== null && dea !== null && dif > dea && (pDif <= pDea || hist > 0));
      return { matched: ok, badge: ok ? 'MACD红柱金叉' : '' };
    }
    case 'rsi_oversold': {
      const r6 = toNum(cur.rsi6);
      const ok = Boolean(r6 !== null && r6 <= 34);
      return { matched: ok, badge: ok ? `RSI6=${r6.toFixed(1)}` : '' };
    }
    case 'breakout20': {
      const prev19 = bars.slice(-20, -1);
      const hi19 = prev19.length ? Math.max(...prev19.map((b) => toNum(b.high, 0))) : 0;
      const ok = hi19 > 0 && c >= hi19 * 0.994;
      return { matched: ok, badge: ok ? '创20日新高突破' : '' };
    }
    case 'boll_lower': {
      const dn = toNum(cur.boll_dn);
      const mid = toNum(cur.boll_mid);
      const ok = Boolean(dn && mid && c <= dn + (mid - dn) * 0.35);
      return { matched: ok, badge: ok ? '近布林下轨支撑' : '' };
    }
    default:
      return { matched: true, badge: '' };
  }
}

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
    tech_pattern: '',
    sort_by: '',
    summary_tags: [],
  };
  if (!q) return out;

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
  } else if (/领涨|强势|打板|连板/i.test(q)) {
    out.preset = 'cn_gainers';
  } else if (/活跃|放量|高换手/i.test(q)) {
    out.preset = 'cn_active';
  }

  for (const [kw, canonical] of BOARD_KEYWORDS) {
    if (q.toLowerCase().includes(kw.toLowerCase())) {
      out.board_name = canonical;
      out.summary_tags.push(`行业: ${canonical}`);
      break;
    }
  }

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

  const pbMax = q.match(/(?:pb|市净率?)\s*(?:<=|<|小于|低于|不超过)\s*(\d+(?:\.\d+)?)/i);
  if (pbMax) {
    out.max_pb = Number(pbMax[1]);
    out.summary_tags.push(`PB ≤ ${out.max_pb}`);
  } else if (/破净/.test(q)) {
    out.max_pb = 1.0;
    out.summary_tags.push('PB ≤ 1.0 (破净)');
  }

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

  // Technical pattern detection (must precede generic pullback negative-%chg check so MA20 pullbacks allow mild +0..2% stabilization!)
  if (/回踩\s*(?:20|二十)?\s*(?:日|均)?线|缩量回踩|回踩企稳/i.test(q)) {
    out.tech_pattern = 'ma20_pullback';
    out.summary_tags.push(TECH_PATTERN_LABELS.ma20_pullback);
  } else if (/多头排列|均线多头/i.test(q)) {
    out.tech_pattern = 'ma_bull';
    out.summary_tags.push(TECH_PATTERN_LABELS.ma_bull);
  } else if (/macd\s*(?:水上)?\s*(?:金叉|翻红|拐头)/i.test(q)) {
    out.tech_pattern = 'macd_golden';
    out.summary_tags.push(TECH_PATTERN_LABELS.macd_golden);
  } else if (/超卖|rsi\s*(?:<|低于|超卖)/i.test(q)) {
    out.tech_pattern = 'rsi_oversold';
    out.summary_tags.push(TECH_PATTERN_LABELS.rsi_oversold);
  } else if (/突破\s*(?:20日|平台|新高)|创(?:近期|20日)?新高/i.test(q)) {
    out.tech_pattern = 'breakout20';
    out.summary_tags.push(TECH_PATTERN_LABELS.breakout20);
  } else if (/布林下轨|boll下轨/i.test(q)) {
    out.tech_pattern = 'boll_lower';
    out.summary_tags.push(TECH_PATTERN_LABELS.boll_lower);
  }

  const chgMin = q.match(/涨幅?\s*(?:>=|>|大于|超|超过)\s*(\d+(?:\.\d+)?)%?/);
  if (chgMin) {
    out.min_chg = Number(chgMin[1]);
    out.summary_tags.push(`涨幅 ≥ ${out.min_chg}%`);
  } else if (!out.tech_pattern && /回调|下跌|绿盘|阴线/.test(q)) {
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

async function applyTechnicalPatternFilter(stateDir, rows, pattern) {
  if (!pattern || !TECH_PATTERN_LABELS[pattern] || !Array.isArray(rows) || !rows.length) {
    return rows;
  }
  const candidates = rows.slice(0, 32);
  const checked = await Promise.all(
    candidates.map(async (row) => {
      try {
        const localHit = getCachedBars(stateDir, row.symbol, '1D', 'qfq', 90);
        let bars = localHit?.bars;
        if (!Array.isArray(bars) || bars.length < 22) {
          const kl = await fetchKline(row.symbol, {
            period: '1D',
            adj: 'qfq',
            days: 90,
            include_f5: false,
            state_dir: stateDir,
          }).catch(() => null);
          bars = kl?.bars;
        }
        const ev = evaluateBarsTechPattern(bars, pattern);
        if (!ev.matched) return null;
        return {
          ...row,
          tech_badge: ev.badge,
          industry: ev.badge && row.industry ? `${row.industry} · ${ev.badge}` : row.industry,
        };
      } catch {
        return null;
      }
    })
  );
  return checked.filter(Boolean);
}

export async function runAiNaturalScreener(stateDir, params = {}) {
  const rawQuery = String(params.query || '').trim();
  if (!rawQuery) {
    throw new Error('请输入自然语言选股条件，例如：PE<20 ROE>15% 回踩20日线 医药');
  }
  const cfg = resolveAiConfig(stateDir, params.ai_config || {});
  const localParsed = parseScreenerQueryDeterministic(rawQuery);
  let merged = { ...localParsed };

  if (cfg.configured && params.use_llm !== false && merged.preset !== 'cbond') {
    try {
      const llmJson = await completeAiJson(stateDir, {
        config: params.ai_config || {},
        timeoutMs: 8500,
        system: [
          '你是金融量化选股条件编译器。把用户的自然语言选股描述编译成严格 JSON 对象，不要输出额外解释。',
          '可用字段：',
          '- preset: "cn_inflow" | "cn_gainers" | "cn_active" | "cn_value" | "cn_kcb" | "cn_cyb" | "hk_hot" | "us_hot" | "etf_core" | "cbond"',
          '- board_name: A股行业标准短名（如 "半导体"、"银行"、"化学制药"、"电力行业"，无特定行业置 ""）',
          '- min_pe, max_pe, min_pb, max_pb, min_roe, min_mcap(亿), max_mcap(亿), min_chg(%), max_chg(%), min_turn(%), min_inflow_wan(要求主力净流入时填 1): 数字或 null',
          '- tech_pattern: "ma20_pullback" | "ma_bull" | "macd_golden" | "rsi_oversold" | "breakout20" | "boll_lower" | ""',
          '- sort_by: "inflow" | "roe" | "pe_asc" | "pb_asc" | "change_pct" | "mcap" | "turnover" | "amount" | ""',
          '- summary_tags: 字符串数组，列出 2 到 5 个简短中文生效条件标签',
        ].join('\n'),
        user: `用户选股输入：${rawQuery}`,
      });
      if (llmJson && typeof llmJson === 'object') {
        const pickNum = (a, b) => (toNum(a) !== null ? toNum(a) : toNum(b));
        const llmTech =
          typeof llmJson.tech_pattern === 'string' && TECH_PATTERN_LABELS[llmJson.tech_pattern]
            ? llmJson.tech_pattern
            : '';
        const effTech = localParsed.tech_pattern || llmTech;
        const baseTags =
          Array.isArray(llmJson.summary_tags) && llmJson.summary_tags.length
            ? llmJson.summary_tags.map((x) => String(x)).slice(0, 6)
            : localParsed.summary_tags;
        if (effTech && !baseTags.some((t) => t.includes('技术') || t.includes('MA') || t.includes('MACD') || t.includes('RSI') || t.includes('突破') || t.includes('回踩'))) {
          baseTags.push(TECH_PATTERN_LABELS[effTech]);
        }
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
          tech_pattern: effTech,
          sort_by: localParsed.sort_by || (typeof llmJson.sort_by === 'string' ? llmJson.sort_by : ''),
          summary_tags: baseTags,
        };
      }
    } catch {
      // Degrade seamlessly to deterministic rule compiler
    }
  }

  if (!merged.summary_tags.length) {
    merged.summary_tags = [`语义筛选: ${rawQuery.slice(0, 24)}`];
  }

  let scr = await fetchScreener(stateDir, merged);
  if ((!scr?.rows || scr.rows.length === 0) && merged.board_name) {
    const relaxed = {
      preset: merged.preset,
      board_name: merged.board_name,
      max_pe: merged.max_pe ? merged.max_pe * 1.35 : null,
      min_roe: merged.min_roe ? merged.min_roe * 0.75 : null,
      tech_pattern: merged.tech_pattern,
      sort_by: merged.sort_by || 'inflow',
      summary_tags: [...merged.summary_tags, '已适度放宽估值边界'],
    };
    const retryScr = await fetchScreener(stateDir, relaxed);
    if (retryScr?.rows?.length) {
      merged = relaxed;
      scr = retryScr;
    }
  }

  // Stage 2b: Apply local SQLite + daily K-line technical pattern precision filter!
  if (merged.tech_pattern && Array.isArray(scr?.rows) && scr.rows.length > 0) {
    const techMatched = await applyTechnicalPatternFilter(stateDir, scr.rows, merged.tech_pattern);
    if (techMatched.length > 0) {
      scr = {
        ...scr,
        total: techMatched.length,
        rows: techMatched,
      };
    } else {
      merged.summary_tags = [...merged.summary_tags, '技术形态暂无严格命中(展示基本面候选)'];
      scr = { ...scr, applied_tags: merged.summary_tags };
    }
  }

  if (params.stream_commentary !== false && cfg.configured && Array.isArray(scr?.rows) && scr.rows.length > 0) {
    const topRows = scr.rows.slice(0, 10);
    const reqId = String(params.req_id || `ai_scr_${Date.now()}`);
    const rowLines = topRows.map(
      (r, idx) =>
        `${idx + 1}. ${r.name} (${r.symbol}): 现价=${fmtNum(r.last, 2)} (${fmtSigned(r.change_pct, 2, '%')}) · 行业/形态=${r.industry || '—'} · 市值=${fmtNum(r.mcap_yi, 1, '亿')} · PE=${fmtNum(r.pe_ttm, 1)} · PB=${fmtNum(r.pb, 2)} · ROE=${fmtNum(r.roe, 1, '%')} · 主力净流入=${fmtSigned(r.inflow_wan, 0, '万')}`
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
        enable_trade_plan: false,
        known_symbols: topRows.map((r) => ({ symbol: r.symbol, name: r.name })),
        summary_line: `匹配 ${scr.total} 只真实标的 · ${merged.summary_tags.join(' · ')}`,
      },
      messages: [
        { role: 'system', content: baseSystemInstruction(cfg) },
        {
          role: 'user',
          content: `用户选股条件：${rawQuery}\n已生效筛选因子：${merged.summary_tags.join(' · ')}（共命中 ${scr.total} 只真实市场标的）\n\n## 前排真实候选标的\n${rowLines.join('\n')}\n\n请用精炼语言按【筛选结果总览】【前排重点标的亮点与性价比拆解（挑 2-3 只对比估值、资金面与技术位置）】【潜在估值陷阱与择时风控】输出点评。`,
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
  } else if (scope === 'options') {
    built = await buildOptionsMessages(stateDir, params, cfg);
  } else if (scope === 'announcement') {
    built = await buildAnnouncementMessages(stateDir, params, cfg);
  } else if (scope === 'alert') {
    built = await buildAlertAttributionMessages(stateDir, params, cfg);
  } else {
    built = await buildSingleStockMessages(stateDir, params, cfg);
  }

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
