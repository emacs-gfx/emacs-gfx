// Multi-symbol real-time price, %chg, intraday anomaly & technical indicator alert engine.
// Supports per-rule cooldowns and writes every trigger event into SQLite `alert_history'.

import { toNum, roundN, nowStamp } from './http.mjs';
import {
  appendAlertHistory, getCachedBars, getMeta, setMeta,
  resolveSettledTradeDate, queryPatternScreenerView,
} from './storage.mjs';
import { enrichTechnicalIndicators } from './indicators.mjs';
import { loadAlerts, saveAlerts } from './state-files.mjs';
import { fetchQuotesMap } from './quotes.mjs';
import { fetchKline } from './kline.mjs';
import { fetchSectorsAndBreadth } from './research.mjs';
import { getAiStatus, completeAiJson } from './ai-engine.mjs';

export const ALERT_KINDS = [
  'price_above',
  'price_below',
  'pct_above',
  'pct_below',
  'ma_golden',
  'ma_death',
  'rsi_overbought',
  'rsi_oversold',
  'vol_breakout',
  'limit_open',
  'sector_surge',
  'breakout_push',
];

export const TECH_ALERT_KINDS = new Set([
  'ma_golden',
  'ma_death',
  'rsi_overbought',
  'rsi_oversold',
  'vol_breakout',
]);

const lastTechEvalByDir = new Map();
const lastSectorEvalByDir = new Map();
const lastBreakoutEvalByDir = new Map();
const _sectorPctRing = new Map(); // boardCode -> [{ ts, pct }]

export function defaultCooldownMin(kind) {
  if (kind === 'sector_surge') return 20;
  if (TECH_ALERT_KINDS.has(kind) || kind === 'limit_open') return 30;
  return 0;
}

export function formatAlertRuleLabel(a) {
  const th = toNum(a?.threshold);
  switch (a?.kind) {
    case 'price_above': return `现价 ≥ ${th ?? ''}`;
    case 'price_below': return `现价 ≤ ${th ?? ''}`;
    case 'pct_above': return `日涨幅 ≥ +${th ?? 0}%`;
    case 'pct_below': return `日跌幅 ≤ ${th ?? 0}%`;
    case 'ma_golden': return 'MA5 上穿 MA20 金叉';
    case 'ma_death': return 'MA5 下穿 MA20 死叉';
    case 'rsi_overbought': return `RSI6 ≥ ${th ?? 75} 超买`;
    case 'rsi_oversold': return `RSI6 ≤ ${th ?? 25} 超卖`;
    case 'vol_breakout': return `放量 ≥ ${th ?? 2}×VMA5 突破`;
    case 'limit_open': return '涨停炸板开板';
    case 'sector_surge': return `热门板块急拉 ≥ +${th || 1.8}% & 主力净流入`;
    case 'breakout_push': return '底部放量突破 AI 复核';
    default: return String(a?.kind || '预警');
  }
}

function canTriggerAlert(a, nowMs) {
  if (!a || !a.enabled) return false;
  const cdMin = Math.max(0, Number(a.cooldown_min ?? defaultCooldownMin(a.kind)) || 0);
  if (cdMin <= 0) return !a.triggered;
  const lastMs = Number(a.last_triggered_ms || 0);
  return !lastMs || nowMs - lastMs >= cdMin * 60000;
}

function recordTrigger(stateDir, a, curVal, detailMsg, nowMs, hhmmss, stamp) {
  const cdMin = Math.max(0, Number(a.cooldown_min ?? defaultCooldownMin(a.kind)) || 0);
  a.triggered = cdMin <= 0;
  a.triggered_at = hhmmss;
  a.last_triggered_ms = nowMs;
  a.triggered_val = curVal;
  a.trigger_count = Number(a.trigger_count || 0) + 1;
  const ruleLabel = formatAlertRuleLabel(a);
  const msg = detailMsg || `${a.name || a.symbol} ${ruleLabel}`;
  appendAlertHistory(stateDir, {
    triggered_at: stamp,
    alert_id: a.id,
    symbol: a.symbol,
    name: a.name || a.symbol,
    kind: a.kind,
    rule_label: ruleLabel,
    trigger_price: Number.isFinite(curVal) ? curVal : null,
    message: msg,
  });
  return { ...a, rule_label: ruleLabel, message: msg };
}

export function evaluatePriceAlerts(stateDir, quotesMap) {
  const alerts = loadAlerts(stateDir);
  if (!alerts.length) return { alerts, newly_triggered: [] };
  const newly = [];
  let dirty = false;
  const nowMs = Date.now();
  const stamp = nowStamp();
  const hhmmss = stamp.slice(11, 19);

  for (const a of alerts) {
    if (TECH_ALERT_KINDS.has(a.kind) || a.kind === 'sector_surge') continue;
    if (!canTriggerAlert(a, nowMs)) continue;
    const q = quotesMap[a.symbol];
    if (!q || !Number.isFinite(q.last)) continue;

    let hit = false;
    let curVal = q.last;
    let detailMsg = '';
    const th = toNum(a.threshold);

    if (a.kind === 'price_above' && th !== null && q.last >= th) {
      hit = true;
      detailMsg = `${q.name || a.name || a.symbol} 现价 ${q.last} 突破 ≥ ${th}`;
    } else if (a.kind === 'price_below' && th !== null && q.last <= th) {
      hit = true;
      detailMsg = `${q.name || a.name || a.symbol} 现价 ${q.last} 跌破 ≤ ${th}`;
    } else if (a.kind === 'pct_above' && th !== null && Number.isFinite(q.change_pct) && q.change_pct >= th) {
      hit = true;
      curVal = q.change_pct;
      detailMsg = `${q.name || a.name || a.symbol} 日涨幅 ${q.change_pct >= 0 ? '+' : ''}${q.change_pct}% ≥ +${th}%`;
    } else if (a.kind === 'pct_below' && th !== null && Number.isFinite(q.change_pct) && q.change_pct <= th) {
      hit = true;
      curVal = q.change_pct;
      detailMsg = `${q.name || a.name || a.symbol} 日跌幅 ${q.change_pct}% ≤ ${th}%`;
    } else if (a.kind === 'limit_open') {
      const prev = toNum(q.prev_close);
      const hi = toNum(q.high);
      if (prev && prev > 0 && hi) {
        const ratio = /^(sh688|sz30)/.test(a.symbol) ? 1.20 : /^bj/.test(a.symbol) ? 1.30 : 1.10;
        const limitUp = roundN(prev * ratio, 2);
        if (hi >= limitUp * 0.998 && q.last < limitUp * 0.995) {
          hit = true;
          curVal = q.last;
          detailMsg = `${q.name || a.name || a.symbol} 曾触涨停 ${limitUp}，当前开板回落至 ${q.last}`;
        }
      }
    }

    if (hit) {
      if (!a.name && q.name) a.name = q.name;
      newly.push(recordTrigger(stateDir, a, curVal, detailMsg, nowMs, hhmmss, stamp));
      dirty = true;
    }
  }
  if (dirty) saveAlerts(stateDir, alerts);
  return { alerts, newly_triggered: newly };
}

export function evaluateTechnicalRuleOnBars(rule, rawBars, liveQuote = null) {
  if (!Array.isArray(rawBars) || rawBars.length < 22) return null;
  const bars = rawBars.map((b) => ({ ...b }));
  if (liveQuote && Number.isFinite(liveQuote.last)) {
    const lastB = bars[bars.length - 1];
    const today = nowStamp().slice(0, 10);
    if (String(lastB.day || '').slice(0, 10) === today) {
      lastB.close = liveQuote.last;
      if (Number.isFinite(liveQuote.high)) lastB.high = Math.max(toNum(lastB.high, liveQuote.last), liveQuote.high);
      if (Number.isFinite(liveQuote.low)) lastB.low = Math.min(toNum(lastB.low, liveQuote.last), liveQuote.low);
      if (Number.isFinite(liveQuote.volume) && liveQuote.volume > 0) lastB.volume = liveQuote.volume;
    }
  }
  if (bars[bars.length - 1].ma5 === undefined || bars[bars.length - 1].rsi6 === undefined) {
    enrichTechnicalIndicators(bars);
  }
  const cur = bars[bars.length - 1];
  const prev = bars[bars.length - 2];
  const nm = liveQuote?.name || rule.name || rule.symbol;
  const th = toNum(rule.threshold);

  if (rule.kind === 'ma_golden') {
    if (prev.ma5 !== null && prev.ma20 !== null && cur.ma5 !== null && cur.ma20 !== null &&
        prev.ma5 <= prev.ma20 && cur.ma5 > cur.ma20) {
      return { val: cur.close, message: `${nm} MA5(${cur.ma5}) 上穿 MA20(${cur.ma20}) 形成金叉` };
    }
  } else if (rule.kind === 'ma_death') {
    if (prev.ma5 !== null && prev.ma20 !== null && cur.ma5 !== null && cur.ma20 !== null &&
        prev.ma5 >= prev.ma20 && cur.ma5 < cur.ma20) {
      return { val: cur.close, message: `${nm} MA5(${cur.ma5}) 下穿 MA20(${cur.ma20}) 形成死叉` };
    }
  } else if (rule.kind === 'rsi_overbought') {
    const lim = th !== null && th > 0 ? th : 75;
    if (cur.rsi6 !== null && cur.rsi6 >= lim) {
      return { val: cur.rsi6, message: `${nm} RSI6=${cur.rsi6} ≥ ${lim} 进入超买区` };
    }
  } else if (rule.kind === 'rsi_oversold') {
    const lim = th !== null && th > 0 ? th : 25;
    if (cur.rsi6 !== null && cur.rsi6 <= lim) {
      return { val: cur.rsi6, message: `${nm} RSI6=${cur.rsi6} ≤ ${lim} 进入超卖区` };
    }
  } else if (rule.kind === 'vol_breakout') {
    const mult = th !== null && th > 0 ? th : 2.0;
    const chgPct = liveQuote?.change_pct ?? (prev.close > 0 ? ((cur.close - prev.close) / prev.close) * 100 : 0);
    if (cur.vol_ma5 > 0 && cur.volume >= cur.vol_ma5 * mult && chgPct >= 2.0) {
      const ratio = roundN(cur.volume / cur.vol_ma5, 2);
      return { val: cur.close, message: `${nm} 放量 ${ratio}×VMA5 且涨 ${roundN(chgPct, 2)}% (现价 ${cur.close})` };
    }
  }
  return null;
}

export async function evaluateAutoBreakoutPush(stateDir, { force = false, useAi = true } = {}) {
  const nowMs = Date.now();
  const lastAt = lastBreakoutEvalByDir.get(stateDir) || 0;
  if (!force && nowMs - lastAt < 45000) return [];
  lastBreakoutEvalByDir.set(stateDir, nowMs);

  const patRes = queryPatternScreenerView(stateDir, 'pat_bottom_breakout', { limit: 35 });
  if (!patRes || !Array.isArray(patRes.rows) || !patRes.rows.length) return [];

  const settledTd = resolveSettledTradeDate(stateDir, 'sh000001');
  const metaKey = `pushed_breakouts:${settledTd}`;
  const rawMeta = getMeta(stateDir, metaKey);
  const pushedSet = new Set(
    rawMeta
      ? String(rawMeta)
          .split(/[\s,\[\]"]+/)
          .map((s) => s.trim())
          .filter(Boolean)
      : []
  );

  const candidates = patRes.rows
    .filter(
      (r) =>
        r?.symbol &&
        r.pattern_matched &&
        (Number(r.score) || 0) >= 85 &&
        (!r.trade_date || String(r.trade_date) >= settledTd) &&
        !pushedSet.has(r.symbol)
    )
    .slice(0, 3);
  if (!candidates.length) return [];

  for (const c of candidates) pushedSet.add(c.symbol);
  setMeta(stateDir, metaKey, [...pushedSet].join(','));

  let aiReviews = new Map();
  try {
    if (useAi && process.env.EGAF_TEST_OFFLINE !== '1' && getAiStatus(stateDir)?.configured) {
      const briefItems = candidates.map((c) => ({
        symbol: c.symbol,
        name: c.name,
        score: c.score,
        last: c.last,
        change_pct: c.change_pct,
        vol_mult: c.vol_mult,
        breakout_level: c.breakout_level,
        stop_level: c.stop_level,
        pe_ttm: c.pe_ttm,
        pb: c.pb,
        roe: c.roe,
        inflow_wan: c.inflow_wan ?? (c.main_inflow != null ? roundN(c.main_inflow / 1e4, 0) : null),
        industry: c.industry_name || c.industry || '',
      }));
      const aiJson = await completeAiJson(stateDir, {
        system:
          '你是客观严谨的量化形态与基本面复核模块。针对候选底部放量突破标的，仅客观核查估值(PE/PB/ROE)、主力资金与放量结构匹配度；仅当存在明确基本面退市/ST风险或严重亏损且主力大幅净流出时才将 pass 设为 false（字段缺失不判 false），严禁出现“建议买入/抄底/推荐”等投资建议措辞。返回 JSON: {"items":[{"symbol":"...","pass":true,"review":"不超过34字客观量价与基本面复核摘要"}]}',
        user: JSON.stringify({ trade_date: settledTd, candidates: briefItems }),
        timeoutMs: 8500,
      });
      for (const it of Array.isArray(aiJson?.items) ? aiJson.items : []) {
        if (it?.symbol) aiReviews.set(String(it.symbol), it);
      }
    }
  } catch { /* fallback to deterministic factual fundamental summary */ }

  const stamp = nowStamp();
  const hhmmss = stamp.slice(11, 19);
  const out = [];
  for (const r of candidates) {
    const aiIt = aiReviews.get(r.symbol);
    if (aiIt && aiIt.pass === false) continue;
    const inflowWan = r.inflow_wan ?? (r.main_inflow != null ? roundN(r.main_inflow / 1e4, 0) : null);
    const fbReview = [
      r.pe_ttm > 0 ? `PE ${roundN(r.pe_ttm, 1)}` : r.pe_ttm < 0 ? 'PE亏损' : null,
      r.roe != null ? `ROE ${roundN(r.roe, 1)}%` : null,
      inflowWan != null ? `主力${inflowWan >= 0 ? '+' : ''}${roundN(inflowWan / 1e4, 2)}亿` : null,
    ]
      .filter(Boolean)
      .join(' · ');
    const revTxt = String(aiIt?.review || fbReview || r.summary || '').trim();
    const ruleLbl = `底部放量突破 ${r.score}分`;
    const msg = `${r.name || r.symbol}(${r.code || r.symbol}) ${ruleLbl} · 现价 ${r.last} (${r.change_pct >= 0 ? '+' : ''}${r.change_pct}%) · 颈线 ${r.breakout_level} / 防守 ${r.stop_level}${revTxt ? ` · ${revTxt}` : ''}`;
    appendAlertHistory(stateDir, {
      triggered_at: stamp,
      alert_id: 'AUTO_BRK',
      symbol: r.symbol,
      name: r.name || r.symbol,
      kind: 'breakout_push',
      rule_label: ruleLbl,
      trigger_price: Number.isFinite(Number(r.last)) ? Number(r.last) : null,
      message: msg,
    });
    out.push({
      id: `AUTO_BRK_${r.symbol}`,
      symbol: r.symbol,
      name: r.name || r.symbol,
      kind: 'breakout_push',
      triggered: true,
      triggered_at: hhmmss,
      triggered_val: r.last,
      rule_label: ruleLbl,
      message: msg,
    });
  }
  return out;
}

export async function evaluateAllAlerts(stateDir, quotesMap = null, { force = false, autoBreakoutPush = false } = {}) {
  const alerts0 = loadAlerts(stateDir);
  const autoTriggered = autoBreakoutPush
    ? await evaluateAutoBreakoutPush(stateDir, { force }).catch(() => [])
    : [];
  if (!alerts0.length) return { alerts: alerts0, newly_triggered: autoTriggered };

  let qm = quotesMap;
  if (!qm) {
    const syms = [...new Set(alerts0.filter((a) => a.enabled && a.symbol).map((a) => a.symbol))];
    qm = syms.length ? await fetchQuotesMap(syms).catch(() => ({})) : {};
  }

  const priceRes = evaluatePriceAlerts(stateDir, qm);
  const alerts = priceRes.alerts;
  const newly = [...autoTriggered, ...priceRes.newly_triggered];

  const nowMs = Date.now();
  let dirty = false;
  const stamp = nowStamp();
  const hhmmss = stamp.slice(11, 19);

  // Evaluate objective Sector Rapid Surge monitors (`sector_surge`, default off unless user enabled)
  const sectorDue = alerts.filter((a) => a.kind === 'sector_surge' && canTriggerAlert(a, nowMs));
  if (sectorDue.length > 0) {
    const lastSecAt = lastSectorEvalByDir.get(stateDir) || 0;
    if (force || nowMs - lastSecAt >= 20000) {
      lastSectorEvalByDir.set(stateDir, nowMs);
      try {
        const sb = await fetchSectorsAndBreadth('industry', stateDir);
        const sectors = Array.isArray(sb?.sectors) ? sb.sectors : [];
        const candidates = [];
        for (const s of sectors.slice(0, 30)) {
          const code = String(s.code || s.name || '');
          const pct = toNum(s.change_pct);
          if (!code || pct === null) continue;
          let ring = _sectorPctRing.get(code);
          if (!ring) {
            ring = [];
            _sectorPctRing.set(code, ring);
          }
          if (!ring.length || nowMs - ring[ring.length - 1].ts >= 12000) {
            ring.push({ ts: nowMs, pct });
            while (ring.length > 36 && nowMs - ring[0].ts > 360000) ring.shift();
          }
          let ref = ring[0];
          for (let i = ring.length - 1; i >= 0; i--) {
            if (nowMs - ring[i].ts >= 240000) {
              ref = ring[i];
              break;
            }
          }
          const delta5m = ref && nowMs - ref.ts >= 30000 ? roundN(pct - ref.pct, 2) : null;
          candidates.push({ ...s, delta5m });
        }
        for (const a of sectorDue) {
          const th = toNum(a.threshold, 1.8) || 1.8;
          const hitSec = candidates.find(
            (c) =>
              (c.inflow_yi == null || c.inflow_yi > 0) &&
              ((c.delta5m !== null && c.delta5m >= th) ||
               (c.delta5m === null && force && c.change_pct >= Math.max(2.5, roundN(th * 1.4, 2))))
          );
          if (hitSec) {
            a.last_board_code = hitSec.code || '';
            a.last_board_name = hitSec.name || '';
            a.last_leader_symbol = hitSec.leader_symbol || '';
            a.last_leader_name = hitSec.leader || '';
            const inflowPart = hitSec.inflow_yi != null ? `，主力净流入 +${hitSec.inflow_yi}亿` : '';
            const leaderPart = hitSec.leader ? ` · 领涨：${hitSec.leader}` : '';
            const msg =
              hitSec.delta5m !== null
                ? `${hitSec.name}板块 5分钟急拉 +${hitSec.delta5m}% (当日 +${hitSec.change_pct}%)${inflowPart}${leaderPart}`
                : `${hitSec.name}板块快速拉升 +${hitSec.change_pct}%${inflowPart}${leaderPart}`;
            const trigRec = recordTrigger(stateDir, a, hitSec.change_pct, msg, nowMs, hhmmss, stamp);
            newly.push({
              ...trigRec,
              board_code: hitSec.code || '',
              board_name: hitSec.name || '',
              leader_symbol: hitSec.leader_symbol || '',
            });
            dirty = true;
          }
        }
      } catch { /* ignore transient sector fetch failure */ }
    }
  }

  const techDue = alerts.filter((a) => TECH_ALERT_KINDS.has(a.kind) && canTriggerAlert(a, nowMs));
  if (!techDue.length) {
    if (dirty) saveAlerts(stateDir, alerts);
    return { alerts, newly_triggered: newly };
  }

  const lastAt = lastTechEvalByDir.get(stateDir) || 0;
  if (!force && nowMs - lastAt < 25000) {
    if (dirty) saveAlerts(stateDir, alerts);
    return { alerts, newly_triggered: newly };
  }
  lastTechEvalByDir.set(stateDir, nowMs);

  const syms = [...new Set(techDue.map((a) => a.symbol))];
  const barsBySym = new Map();
  await Promise.all(
    syms.map(async (sym) => {
      const cached = getCachedBars(stateDir, sym, '1D', 'qfq', 12 * 3600 * 1000);
      if (cached?.bars?.length >= 25) {
        barsBySym.set(sym, cached.bars);
        return;
      }
      try {
        const kl = await fetchKline(sym, { period: '1D', adj: 'qfq', days: 90, include_f5: false, state_dir: stateDir });
        if (kl?.bars?.length) barsBySym.set(sym, kl.bars);
      } catch { /* skip offline symbol */ }
    })
  );

  for (const a of techDue) {
    const bars = barsBySym.get(a.symbol);
    if (!bars) continue;
    const hit = evaluateTechnicalRuleOnBars(a, bars, qm[a.symbol]);
    if (hit) {
      if (!a.name && qm[a.symbol]?.name) a.name = qm[a.symbol].name;
      newly.push(recordTrigger(stateDir, a, hit.val, hit.message, nowMs, hhmmss, stamp));
      dirty = true;
    }
  }
  if (dirty) saveAlerts(stateDir, alerts);
  return { alerts, newly_triggered: newly };
}
