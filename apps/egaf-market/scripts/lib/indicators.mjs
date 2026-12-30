// Pure, deterministic Technical Indicator, VPVR & Rule Backtest Kernel for `egaf-market'.
// Shared by K-line rendering, background technical alerts, multi-factor screening, and inline chart backtest.

function toNum(v, fallback = null) {
  if (v === null || v === undefined || v === '' || v === '-') return fallback;
  const n = Number(v);
  return Number.isFinite(n) ? n : fallback;
}

function roundN(v, digits = 4) {
  if (!Number.isFinite(v)) return null;
  const f = 10 ** digits;
  return Math.round(v * f) / f;
}

export const DEFAULT_INDICATOR_CFG = {
  ma: [5, 10, 20, 60],
  boll_n: 20,
  boll_k: 2.0,
};

export function normalizeIndicatorConfig(raw) {
  const maRaw = Array.isArray(raw?.ma) ? raw.ma : DEFAULT_INDICATOR_CFG.ma;
  const ma = maRaw
    .map((x) => Math.max(2, Math.min(500, Math.round(Number(x) || 0))))
    .filter((x) => Number.isFinite(x) && x >= 2);
  const maList = ma.length >= 2 ? [...new Set(ma)].slice(0, 6) : DEFAULT_INDICATOR_CFG.ma.slice();
  const boll_n = Math.max(5, Math.min(120, Math.round(Number(raw?.boll_n) || 20)));
  const boll_k = Math.max(0.5, Math.min(4.0, Number(raw?.boll_k) || 2.0));
  return { ma: maList, boll_n, boll_k };
}

export function computeMA(vals, period) {
  const out = new Array(vals.length).fill(null);
  let sum = 0;
  for (let i = 0; i < vals.length; i++) {
    const v = toNum(vals[i], 0);
    sum += v;
    if (i >= period) sum -= toNum(vals[i - period], 0);
    if (i >= period - 1) out[i] = roundN(sum / period, 4);
  }
  return out;
}

export function computeEMA(vals, period) {
  const out = new Array(vals.length).fill(null);
  const k = 2 / (period + 1);
  let ema = null;
  for (let i = 0; i < vals.length; i++) {
    const v = toNum(vals[i]);
    if (v === null) continue;
    ema = ema === null ? v : v * k + ema * (1 - k);
    out[i] = roundN(ema, 4);
  }
  return out;
}

export function computeSessionVWAP(bars) {
  const out = new Array(bars.length).fill(null);
  let curDate = '';
  let cumPV = 0;
  let cumV = 0;
  for (let i = 0; i < bars.length; i++) {
    const b = bars[i];
    const dt = String(b.full_time || b.day || '').slice(0, 10);
    if (dt && dt !== curDate && dt.length >= 5) {
      curDate = dt;
      cumPV = 0;
      cumV = 0;
    }
    const tp = ((toNum(b.high, b.close) ?? 0) + (toNum(b.low, b.close) ?? 0) + (toNum(b.close, 0) ?? 0)) / 3;
    const vol = Math.max(0, toNum(b.volume, 0));
    cumPV += tp * vol;
    cumV += vol;
    out[i] = cumV > 0 ? roundN(cumPV / cumV, 4) : roundN(toNum(b.close), 4);
  }
  return out;
}

export function enrichTechnicalIndicators(bars, rawCfg = null) {
  if (!bars.length) return bars;
  const cfg = normalizeIndicatorConfig(rawCfg);
  const closes = bars.map((b) => toNum(b.close, 0));
  const highs = bars.map((b) => toNum(b.high, b.close));
  const lows = bars.map((b) => toNum(b.low, b.close));
  const vols = bars.map((b) => toNum(b.volume, 0));

  const ma5 = computeMA(closes, cfg.ma[0] ?? 5);
  const ma10 = computeMA(closes, cfg.ma[1] ?? 10);
  const ma20 = computeMA(closes, cfg.ma[2] ?? 20);
  const ma60 = computeMA(closes, cfg.ma[3] ?? 60);
  const ma120 = cfg.ma[4] ? computeMA(closes, cfg.ma[4]) : null;
  const ma250 = cfg.ma[5] ? computeMA(closes, cfg.ma[5]) : null;
  const ema12 = computeEMA(closes, 12);
  const ema26 = computeEMA(closes, 26);
  const ema50 = computeEMA(closes, 50);
  const vma5 = computeMA(vols, 5);
  const vma10 = computeMA(vols, 10);
  const vwap = computeSessionVWAP(bars);

  const bollMid = computeMA(closes, cfg.boll_n);
  const bollUp = new Array(bars.length).fill(null);
  const bollDn = new Array(bars.length).fill(null);
  for (let i = cfg.boll_n - 1; i < bars.length; i++) {
    const mid = bollMid[i];
    if (mid === null) continue;
    let sq = 0;
    for (let j = i - (cfg.boll_n - 1); j <= i; j++) {
      const diff = closes[j] - mid;
      sq += diff * diff;
    }
    const sd = Math.sqrt(sq / cfg.boll_n);
    bollUp[i] = roundN(mid + cfg.boll_k * sd, 4);
    bollDn[i] = roundN(mid - cfg.boll_k * sd, 4);
  }

  const dif = closes.map((_, i) =>
    ema12[i] !== null && ema26[i] !== null ? roundN(ema12[i] - ema26[i], 4) : null
  );
  const dea = computeEMA(dif.map((x) => x ?? 0), 9);
  const macd = dif.map((d, i) =>
    d !== null && dea[i] !== null ? roundN((d - dea[i]) * 2, 4) : null
  );

  let kVal = 50;
  let dVal = 50;
  const kdK = new Array(bars.length).fill(null);
  const kdD = new Array(bars.length).fill(null);
  const kdJ = new Array(bars.length).fill(null);
  for (let i = 0; i < bars.length; i++) {
    const st = Math.max(0, i - 8);
    let hi = -Infinity;
    let lo = Infinity;
    for (let j = st; j <= i; j++) {
      if (highs[j] > hi) hi = highs[j];
      if (lows[j] < lo) lo = lows[j];
    }
    const rsv = hi > lo ? ((closes[i] - lo) / (hi - lo)) * 100 : 50;
    kVal = (2 / 3) * kVal + (1 / 3) * rsv;
    dVal = (2 / 3) * dVal + (1 / 3) * kVal;
    kdK[i] = roundN(kVal, 2);
    kdD[i] = roundN(dVal, 2);
    kdJ[i] = roundN(3 * kVal - 2 * dVal, 2);
  }

  const computeRsi = (period) => {
    const out = new Array(bars.length).fill(null);
    let avgGain = 0;
    let avgLoss = 0;
    for (let i = 1; i < bars.length; i++) {
      const chg = closes[i] - closes[i - 1];
      const gain = chg > 0 ? chg : 0;
      const loss = chg < 0 ? -chg : 0;
      if (i <= period) {
        avgGain += gain;
        avgLoss += loss;
        if (i === period) {
          avgGain /= period;
          avgLoss /= period;
          const rs = avgLoss === 0 ? 100 : avgGain / avgLoss;
          out[i] = roundN(100 - 100 / (1 + rs), 2);
        }
      } else {
        avgGain = (avgGain * (period - 1) + gain) / period;
        avgLoss = (avgLoss * (period - 1) + loss) / period;
        const rs = avgLoss === 0 ? 100 : avgGain / avgLoss;
        out[i] = roundN(100 - 100 / (1 + rs), 2);
      }
    }
    return out;
  };
  const rsi6 = computeRsi(6);
  const rsi12 = computeRsi(12);
  const rsi24 = computeRsi(24);

  for (let i = 0; i < bars.length; i++) {
    bars[i].ma5 = ma5[i];
    bars[i].ma10 = ma10[i];
    bars[i].ma20 = ma20[i];
    bars[i].ma60 = ma60[i];
    if (ma120) bars[i].ma120 = ma120[i];
    if (ma250) bars[i].ma250 = ma250[i];
    bars[i].ema12 = ema12[i];
    bars[i].ema26 = ema26[i];
    bars[i].ema50 = ema50[i];
    bars[i].vwap = vwap[i];
    bars[i].vol_ma5 = vma5[i];
    bars[i].vol_ma10 = vma10[i];
    bars[i].vma5 = vma5[i];
    bars[i].vma10 = vma10[i];
    bars[i].boll_mid = bollMid[i];
    bars[i].boll_up = bollUp[i];
    bars[i].boll_dn = bollDn[i];
    bars[i].macd_dif = dif[i];
    bars[i].macd_dea = dea[i];
    bars[i].macd_hist = macd[i];
    bars[i].dif = dif[i];
    bars[i].dea = dea[i];
    bars[i].macd = macd[i];
    bars[i].kdj_k = kdK[i];
    bars[i].kdj_d = kdD[i];
    bars[i].kdj_j = kdJ[i];
    bars[i].rsi6 = rsi6[i];
    bars[i].rsi12 = rsi12[i];
    bars[i].rsi24 = rsi24[i];
  }
  return bars;
}

export function ensureIntradayAvg(bars) {
  if (!Array.isArray(bars) || !bars.length) return bars;
  let curDate = '';
  let cumPxW = 0;
  let cumW = 0;
  let leadBias = 0;
  for (let i = 0; i < bars.length; i++) {
    const b = bars[i];
    if (!b) continue;
    const rawC = Number(b.close);
    if (!Number.isFinite(rawC) || rawC <= 0) continue;
    const ft = String(b.full_time || b.day || '');
    const dKey =
      /^\d{4}-\d{2}-\d{2}/.test(ft)
        ? ft.slice(0, 10)
        : /^\d{2}-\d{2}\s/.test(ft)
          ? ft.slice(0, 5)
          : '';
    if (dKey && dKey !== curDate) {
      curDate = dKey;
      cumPxW = 0;
      cumW = 0;
      leadBias = 0;
    }
    const v = Number(b.volume);
    const w = Number.isFinite(v) && v > 0 ? v : 1;
    cumPxW += rawC * w;
    cumW += w;
    const calcAvg = cumW > 0 ? cumPxW / cumW : rawC;
    const rawAvg = b.avg === null || b.avg === undefined || b.avg === '' ? NaN : Number(b.avg);
    if (Number.isFinite(rawAvg) && rawAvg > rawC * 0.5 && rawAvg < rawC * 1.5) {
      leadBias = rawAvg - calcAvg;
      b.avg = Math.round(rawAvg * 10000) / 10000;
    } else {
      b.avg = Math.round((calcAvg + leadBias) * 10000) / 10000;
    }
  }
  return bars;
}

export function aggregateDailyBars(dailyBars, period) {
  if (
    !dailyBars.length ||
    (period !== '1W' && period !== '1M' && period !== '1Q' && period !== '1Y')
  ) {
    return dailyBars;
  }
  const buckets = new Map();
  for (const b of dailyBars) {
    const dStr = String(b.day || '').slice(0, 10);
    if (dStr.length < 10) continue;
    let key = dStr.slice(0, 7);
    if (period === '1Y') {
      key = dStr.slice(0, 4);
    } else if (period === '1Q') {
      const m = Number(dStr.slice(5, 7));
      key = `${dStr.slice(0, 4)}-Q${Math.ceil(m / 3)}`;
    } else if (period === '1W') {
      const dt = new Date(`${dStr}T00:00:00Z`);
      const wd = (dt.getUTCDay() + 6) % 7;
      dt.setUTCDate(dt.getUTCDate() - wd);
      key = dt.toISOString().slice(0, 10);
    }
    const cur = buckets.get(key);
    if (!cur) {
      buckets.set(key, { ...b });
    } else {
      cur.day = b.day;
      cur.high = Math.max(cur.high, b.high);
      cur.low = Math.min(cur.low, b.low);
      cur.close = b.close;
      cur.volume = (cur.volume || 0) + (b.volume || 0);
      cur.amount = (cur.amount || 0) + (b.amount || 0);
    }
  }
  return [...buckets.values()];
}

// ------------------------------------------------------------------ Lightweight Deterministic Strategy Backtest

export const BACKTEST_PRESETS = {
  ma_cross: { id: 'ma_cross', label: '均线金叉死叉 (MA5/MA20)', fast: 5, slow: 20 },
  macd_cross: { id: 'macd_cross', label: 'MACD 水上金叉/死叉' },
  rsi_reversion: { id: 'rsi_reversion', label: 'RSI 超卖反弹 (RSI6<25 / >75)', buy_rsi: 25, sell_rsi: 75 },
  boll_break: { id: 'boll_break', label: '布林带回踩下轨买入/上轨卖出' },
  breakout20: { id: 'breakout20', label: '20日唐奇安通道突破 (海龟)' },
};

export function runBacktestOnBars(rawBars, params = {}) {
  const bars = Array.isArray(rawBars) ? rawBars.map((b) => ({ ...b })) : [];
  if (bars.length < 25) {
    return {
      strategy: params.strategy || 'ma_cross',
      label: BACKTEST_PRESETS[params.strategy || 'ma_cross']?.label || '策略回测',
      trades: [],
      markers: [],
      stats: {
        trades_count: 0,
        win_rate_pct: 0,
        total_return_pct: 0,
        annual_return_pct: 0,
        buy_hold_pct: 0,
        max_drawdown_pct: 0,
        profit_factor: 0,
      },
    };
  }
  enrichTechnicalIndicators(bars, params.indicator_cfg || null);
  const strat = String(params.strategy || 'ma_cross');
  const feeBps = Number.isFinite(Number(params.fee_bps)) ? Number(params.fee_bps) : 5; // 0.05% each side
  const stopPct = Number.isFinite(Number(params.stop_pct)) && Number(params.stop_pct) > 0 ? Number(params.stop_pct) / 100 : null;
  const targetPct = Number.isFinite(Number(params.target_pct)) && Number(params.target_pct) > 0 ? Number(params.target_pct) / 100 : null;

  let pos = null; // { idx, day, price }
  let equity = 1.0;
  let peak = 1.0;
  let maxDd = 0.0;
  const trades = [];
  const markers = [];

  for (let i = 20; i < bars.length; i++) {
    const b = bars[i];
    const p = bars[i - 1];
    const px = toNum(b.close);
    if (!(px > 0)) continue;

    let buySig = false;
    let sellSig = false;

    if (strat === 'ma_cross') {
      buySig = p.ma5 != null && p.ma20 != null && b.ma5 != null && b.ma20 != null && p.ma5 <= p.ma20 && b.ma5 > b.ma20;
      sellSig = p.ma5 != null && p.ma20 != null && b.ma5 != null && b.ma20 != null && p.ma5 >= p.ma20 && b.ma5 < b.ma20;
    } else if (strat === 'macd_cross') {
      buySig = p.dif != null && p.dea != null && b.dif != null && b.dea != null && p.dif <= p.dea && b.dif > b.dea;
      sellSig = p.dif != null && p.dea != null && b.dif != null && b.dea != null && p.dif >= p.dea && b.dif < b.dea;
    } else if (strat === 'rsi_reversion') {
      const bRsi = Number(params.buy_rsi) || 25;
      const sRsi = Number(params.sell_rsi) || 75;
      buySig = b.rsi6 != null && b.rsi6 <= bRsi;
      sellSig = b.rsi6 != null && b.rsi6 >= sRsi;
    } else if (strat === 'boll_break') {
      buySig = b.boll_dn != null && px <= b.boll_dn * 1.005;
      sellSig = b.boll_up != null && px >= b.boll_up * 0.995;
    } else if (strat === 'breakout20') {
      let hi20 = -Infinity;
      let lo10 = Infinity;
      for (let j = i - 20; j < i; j++) hi20 = Math.max(hi20, toNum(bars[j].high, bars[j].close));
      for (let j = i - 10; j < i; j++) lo10 = Math.min(lo10, toNum(bars[j].low, bars[j].close));
      buySig = px > hi20;
      sellSig = px < lo10;
    }

    if (pos) {
      const curRet = (px - pos.price) / pos.price;
      let exitReason = '';
      if (stopPct !== null && curRet <= -stopPct) exitReason = '止损';
      else if (targetPct !== null && curRet >= targetPct) exitReason = '止盈';
      else if (sellSig) exitReason = '信号平仓';

      if (exitReason) {
        const netRet = (px * (1 - feeBps / 10000)) / (pos.price * (1 + feeBps / 10000)) - 1;
        equity *= 1 + netRet;
        trades.push({
          entry_day: pos.day,
          exit_day: b.day,
          entry_price: roundN(pos.price, 3),
          exit_price: roundN(px, 3),
          ret_pct: roundN(netRet * 100, 2),
          reason: exitReason,
          bars_held: i - pos.idx,
        });
        markers.push({ index: i, day: b.day, price: px, side: 'S', label: exitReason, ret_pct: roundN(netRet * 100, 2) });
        pos = null;
      }
    } else if (buySig) {
      pos = { idx: i, day: b.day, price: px };
      markers.push({ index: i, day: b.day, price: px, side: 'B', label: '买入' });
    }

    const markEq = pos ? equity * (px / pos.price) : equity;
    if (markEq > peak) peak = markEq;
    const dd = (peak - markEq) / peak;
    if (dd > maxDd) maxDd = dd;
  }

  // Mark-to-market open position at final bar for return accuracy
  let finalEq = equity;
  if (pos) {
    const lastPx = toNum(bars[bars.length - 1].close, pos.price);
    finalEq = equity * (lastPx / pos.price);
  }

  const wins = trades.filter((t) => t.ret_pct > 0);
  const losses = trades.filter((t) => t.ret_pct <= 0);
  const grossWin = wins.reduce((s, t) => s + t.ret_pct, 0);
  const grossLoss = Math.abs(losses.reduce((s, t) => s + t.ret_pct, 0));
  const firstPx = toNum(bars[20].close, 1);
  const lastPx = toNum(bars[bars.length - 1].close, firstPx);
  const buyHold = firstPx > 0 ? ((lastPx - firstPx) / firstPx) * 100 : 0;
  const years = Math.max(0.15, (bars.length - 20) / 245);
  const annRet = (Math.pow(Math.max(0.01, finalEq), 1 / years) - 1) * 100;

  return {
    strategy: strat,
    label: BACKTEST_PRESETS[strat]?.label || strat,
    trades: trades.slice(-40),
    markers,
    open_position: pos ? { day: pos.day, price: pos.price } : null,
    stats: {
      trades_count: trades.length,
      win_rate_pct: trades.length ? roundN((wins.length / trades.length) * 100, 1) : 0,
      total_return_pct: roundN((finalEq - 1) * 100, 2),
      annual_return_pct: roundN(annRet, 2),
      buy_hold_pct: roundN(buyHold, 2),
      max_drawdown_pct: roundN(-maxDd * 100, 2),
      profit_factor: grossLoss > 0 ? roundN(grossWin / grossLoss, 2) : grossWin > 0 ? 9.99 : 0,
    },
  };
}

// ------------------------------------------------------------------ Local SQLite Technical Pattern Scanner

export const PATTERN_PRESETS = {
  pat_bottom_breakout: { id: 'pat_bottom_breakout', label: '底部放量突破' },
  pat_platform_breakout: { id: 'pat_platform_breakout', label: '长期平台突破' },
  pat_ma_convergence: { id: 'pat_ma_convergence', label: '均线多头粘合' },
  pat_pullback_support: { id: 'pat_pullback_support', label: '上升缩量回踩' },
};

export function evaluateTechnicalPattern(rawBars, patternId = 'pat_bottom_breakout', opts = {}) {
  if (!Array.isArray(rawBars) || rawBars.length < 40) return null;
  const bars = rawBars.slice(-130).map((b) => ({ ...b }));
  enrichTechnicalIndicators(bars);
  const n = bars.length;
  const last = bars[n - 1];
  const prev = bars[n - 2];
  const close = toNum(last?.close);
  const prevClose = toNum(prev?.close);
  if (!(close > 0) || !(prevClose > 0)) return null;

  const chgPct = toNum(last.change_pct) ?? ((close - prevClose) / prevClose) * 100;
  const vol = Math.max(0, toNum(last.volume, 0));
  const vma5 = toNum(last.vol_ma5) || toNum(prev.vol_ma5) || vol;
  const vma10 = toNum(last.vol_ma10) || toNum(prev.vol_ma10) || vma5 || 1;
  const volMult = vma10 > 0 ? vol / vma10 : 1.0;

  const win60 = bars.slice(Math.max(0, n - 65), n - 1);
  let hi60 = -Infinity;
  let lo60 = Infinity;
  for (const b of win60) {
    const h = toNum(b.high, b.close);
    const l = toNum(b.low, b.close);
    if (h > hi60) hi60 = h;
    if (l > 0 && l < lo60) lo60 = l;
  }
  if (!(hi60 > lo60 && lo60 > 0)) return null;
  const preClose = prevClose;
  const prePos60 = Math.max(0, Math.min(100, ((preClose - lo60) / (hi60 - lo60)) * 100));
  const curPos60 = Math.max(0, Math.min(100, ((close - lo60) / (hi60 - lo60)) * 100));

  const allowNear = Boolean(opts.allowNear);
  const pdec = close < 3.0 ? 3 : 2;

  if (patternId === 'pat_bottom_breakout') {
    const baseSlice = bars.slice(Math.max(0, n - 23), n - 1);
    if (baseSlice.length < 15) return null;
    let boxHi = -Infinity;
    let boxLo = Infinity;
    for (const b of baseSlice) {
      const h = toNum(b.high, b.close);
      const c = toNum(b.close, h);
      const l = toNum(b.low, c);
      if (Math.max(h, c) > boxHi) boxHi = Math.max(h, c);
      if (l > 0 && l < boxLo) boxLo = l;
    }
    if (!(boxHi > boxLo && boxLo > 0)) return null;
    const boxAmpPct = ((boxHi - boxLo) / boxLo) * 100;
    const ma20 = toNum(last.ma20, boxLo);
    const brokeOut = close >= boxHi * 0.996 && chgPct >= 1.5 && volMult >= 1.28 && close >= ma20;
    const nearBreak =
      allowNear &&
      !brokeOut &&
      close >= boxHi * 0.965 &&
      chgPct >= 0.4 &&
      volMult >= 1.08 &&
      close >= ma20 * 0.985;
    const lowEnough = prePos60 <= 52 || (boxAmpPct <= 20 && prePos60 <= 62);
    if (!lowEnough || (!brokeOut && !nearBreak)) return null;

    const scoreRaw =
      56 +
      Math.min(18, Math.max(0, (volMult - 1.0) * 11)) +
      Math.min(14, Math.max(0, (55 - prePos60) * 0.34)) +
      Math.min(8, Math.max(0, (24 - boxAmpPct) * 0.45)) +
      (toNum(last.macd_hist, 0) > 0 ? 5 : 0) -
      (nearBreak ? 12 : 0);
    const score = Math.round(Math.max(50, Math.min(99, scoreRaw)));
    const stopLv = Math.max(boxLo, Math.min(close * 0.945, ma20));
    const distPct = ((close - boxHi) / boxHi) * 100;
    return {
      matched: brokeOut,
      near: nearBreak,
      pattern: patternId,
      pattern_label: brokeOut ? '底部放量突破' : '底部蓄势临破',
      score,
      breakout_level: roundN(boxHi, pdec),
      stop_level: roundN(stopLv, pdec),
      vol_mult: roundN(volMult, 2),
      pos_60d_pct: roundN(curPos60, 1),
      box_amp_pct: roundN(boxAmpPct, 1),
      summary: brokeOut
        ? `放量${roundN(volMult, 1)}x破22日箱顶${roundN(boxHi, pdec)} · 60日低位${Math.round(prePos60)}%`
        : `距箱顶${roundN(boxHi, pdec)}差${Math.abs(roundN(distPct, 1))}% · 量比${roundN(volMult, 1)}x蓄势`,
    };
  }

  if (patternId === 'pat_platform_breakout') {
    const platSlice = bars.slice(Math.max(0, n - 36), n - 1);
    if (platSlice.length < 24) return null;
    let platHi = -Infinity;
    let platLo = Infinity;
    for (const b of platSlice) {
      const h = toNum(b.high, b.close);
      const l = toNum(b.low, b.close);
      if (h > platHi) platHi = h;
      if (l > 0 && l < platLo) platLo = l;
    }
    const boxAmpPct = platLo > 0 ? ((platHi - platLo) / platLo) * 100 : 99;
    const ma20 = toNum(last.ma20, platLo);
    const ma60 = toNum(last.ma60, ma20);
    const broke = boxAmpPct <= 28 && close >= platHi * 0.997 && chgPct >= 1.4 && volMult >= 1.22 && ma20 >= ma60 * 0.97;
    const near =
      allowNear &&
      !broke &&
      boxAmpPct <= 30 &&
      close >= platHi * 0.972 &&
      chgPct >= 0.2 &&
      ma20 >= ma60 * 0.96;
    if (!broke && !near) return null;
    const score = Math.round(
      Math.max(
        52,
        Math.min(
          98,
          58 +
            Math.min(16, (volMult - 1.0) * 10) +
            Math.min(14, Math.max(0, (28 - boxAmpPct) * 0.6)) +
            (close > ma60 ? 6 : 0) -
            (near ? 11 : 0)
        )
      )
    );
    return {
      matched: broke,
      near,
      pattern: patternId,
      pattern_label: broke ? '长期平台突破' : '平台上沿蓄势',
      score,
      breakout_level: roundN(platHi, 2),
      stop_level: roundN(Math.max(platLo, ma20 * 0.98), 2),
      vol_mult: roundN(volMult, 2),
      pos_60d_pct: roundN(curPos60, 1),
      box_amp_pct: roundN(boxAmpPct, 1),
      summary: `${platSlice.length}日平台振幅${roundN(boxAmpPct, 1)}% · ${broke ? '突破颈线' : '紧贴上沿'}${roundN(platHi, 2)}`,
    };
  }

  if (patternId === 'pat_ma_convergence') {
    const ma5 = toNum(last.ma5);
    const ma10 = toNum(last.ma10);
    const ma20 = toNum(last.ma20);
    const ma60 = toNum(last.ma60, ma20);
    if (!(ma5 > 0 && ma10 > 0 && ma20 > 0)) return null;
    const hiMa = Math.max(ma5, ma10, ma20);
    const loMa = Math.min(ma5, ma10, ma20);
    const spreadPct = ((hiMa - loMa) / ma20) * 100;
    const prevMa5 = toNum(prev.ma5, ma5);
    const matched = spreadPct <= 2.9 && close >= hiMa && ma5 >= prevMa5 && close >= ma60 * 0.96;
    const near = allowNear && !matched && spreadPct <= 4.0 && close >= ma20 * 0.99;
    if (!matched && !near) return null;
    const score = Math.round(
      Math.max(
        52,
        Math.min(
          97,
          62 + Math.max(0, (3.2 - spreadPct) * 8) + Math.min(10, Math.max(0, (volMult - 1) * 7)) - (near ? 10 : 0)
        )
      )
    );
    return {
      matched,
      near,
      pattern: patternId,
      pattern_label: matched ? '均线多头粘合' : '均线收敛待发',
      score,
      breakout_level: roundN(hiMa, 2),
      stop_level: roundN(loMa * 0.975, 2),
      vol_mult: roundN(volMult, 2),
      pos_60d_pct: roundN(curPos60, 1),
      box_amp_pct: roundN(spreadPct, 2),
      summary: `MA5/10/20乖离仅${roundN(spreadPct, 2)}% · 站上多头簇${roundN(hiMa, 2)}`,
    };
  }

  if (patternId === 'pat_pullback_support') {
    if (n < 50) return null;
    const ma20 = toNum(last.ma20);
    const ma60 = toNum(last.ma60);
    const ma20Prev = toNum(bars[n - 8]?.ma20);
    if (!(ma20 > 0 && ma60 > 0 && ma20Prev > 0)) return null;
    const distMa20Pct = ((close - ma20) / ma20) * 100;
    const uptrend = ma20 > ma60 && ma20 > ma20Prev;
    const shrinkVol = volMult <= 0.92;
    const matched = uptrend && distMa20Pct >= -1.5 && distMa20Pct <= 2.8 && shrinkVol;
    const near = allowNear && !matched && uptrend && distMa20Pct >= -2.5 && distMa20Pct <= 3.8 && volMult <= 1.08;
    if (!matched && !near) return null;
    const score = Math.round(
      Math.max(
        52,
        Math.min(
          96,
          64 + Math.max(0, (1.0 - volMult) * 22) + Math.max(0, (2.8 - Math.abs(distMa20Pct)) * 4.5) - (near ? 10 : 0)
        )
      )
    );
    return {
      matched,
      near,
      pattern: patternId,
      pattern_label: matched ? '上升缩量回踩' : '趋势回踩支撑',
      score,
      breakout_level: roundN(toNum(last.ma5, close * 1.02), 2),
      stop_level: roundN(ma20 * 0.975, 2),
      vol_mult: roundN(volMult, 2),
      pos_60d_pct: roundN(curPos60, 1),
      box_amp_pct: roundN(Math.abs(distMa20Pct), 2),
      summary: `MA20多头上行 · 回踩偏离${distMa20Pct >= 0 ? '+' : ''}${roundN(distMa20Pct, 1)}% · 缩量${roundN(volMult, 2)}x`,
    };
  }

  return null;
}
