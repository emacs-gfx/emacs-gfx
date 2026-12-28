// Multi-provider streaming AI Research Engine for `egaf-market' (zero external npm packages).
// Supports OpenAI-compatible SSE (DeepSeek, OpenRouter, Local DGX/Ollama/vLLM, OpenAI, Gemini)
// and Anthropic Messages SSE, with `0600' `ai.json' credential isolation, environment variable
// auto-discovery, `<think>' / `reasoning_content' separation, instant AbortController cancellation,
// actionable level/symbol extraction, and SQLite WAL `ai_analyses' persistence.

import { readJsonSafe, writeJsonAtomic, toNum, roundN } from './http.mjs';
import { stateFiles } from './state-files.mjs';
import { emitEvent } from './live-state.mjs';
import { cnSessionInfo, putAiAnalysis } from './storage.mjs';
import { marketTradeRules, estimateOrderFees } from './portfolio.mjs';

export const AI_PROVIDERS = {
  deepseek: {
    id: 'deepseek',
    label: 'DeepSeek',
    baseUrl: 'https://api.deepseek.com/v1',
    envVars: ['DEEPSEEK_API_KEY'],
    fastModel: 'deepseek-chat',
    deepModel: 'deepseek-reasoner',
    protocol: 'openai',
    keyOptional: false,
  },
  openrouter: {
    id: 'openrouter',
    label: 'OpenRouter',
    baseUrl: 'https://openrouter.ai/api/v1',
    envVars: ['OPENROUTER_API_KEY'],
    fastModel: 'deepseek/deepseek-chat',
    deepModel: 'deepseek/deepseek-r1',
    protocol: 'openai',
    keyOptional: false,
  },
  local: {
    id: 'local',
    label: '本地 DGX/Ollama',
    baseUrl: 'http://127.0.0.1:11434/v1',
    envVars: ['LOCAL_LLM_API_KEY', 'OPENAI_API_KEY'],
    fastModel: 'qwen2.5:14b',
    deepModel: 'deepseek-r1:32b',
    protocol: 'openai',
    keyOptional: true,
  },
  openai: {
    id: 'openai',
    label: 'OpenAI',
    baseUrl: 'https://api.openai.com/v1',
    envVars: ['OPENAI_API_KEY'],
    fastModel: 'gpt-4o-mini',
    deepModel: 'gpt-4o',
    protocol: 'openai',
    keyOptional: false,
  },
  anthropic: {
    id: 'anthropic',
    label: 'Claude',
    baseUrl: 'https://api.anthropic.com/v1',
    envVars: ['ANTHROPIC_API_KEY'],
    fastModel: 'claude-3-5-haiku-latest',
    deepModel: 'claude-sonnet-4-20250514',
    protocol: 'anthropic',
    keyOptional: false,
  },
  gemini: {
    id: 'gemini',
    label: 'Gemini',
    baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
    envVars: ['GEMINI_API_KEY', 'GOOGLE_API_KEY'],
    fastModel: 'gemini-2.5-flash',
    deepModel: 'gemini-2.5-pro',
    protocol: 'openai',
    keyOptional: false,
  },
  custom: {
    id: 'custom',
    label: '自定义兼容',
    baseUrl: 'https://api.deepseek.com/v1',
    envVars: ['OPENAI_API_KEY', 'DEEPSEEK_API_KEY'],
    fastModel: 'deepseek-chat',
    deepModel: 'deepseek-reasoner',
    protocol: 'openai',
    keyOptional: true,
  },
};

export const AI_STYLE_PROMPTS = {
  balanced: '客观均衡视角：兼顾量价趋势结构、主力资金博弈、估值安全边际与基本面兑现度，结论直截了当，不写免责套话。',
  momentum: '趋势与资金博弈视角：重点拆解多周期均线结构、筹码峰阻力与支撑、盘口五档委比、量比放大与主力资金流向，明确进攻与防守触发位。',
  value: '基本面与估值安全垫视角：重点审视 PE/PB 历史三年分位、ROE 与毛利率质量、营收与归母净利增速持续性及估值性价比。',
  risk: '风控优先视角：优先排查高位筹码松动、量价背离、财务盈利质量隐患、高波动回撤风险与明确止损纪律位。',
};

let activeStream = null; // { reqId, controller }

function maskApiKey(key) {
  const s = String(key || '').trim();
  if (!s) return '';
  if (s.length <= 8) return `${s.slice(0, 2)}••••${s.slice(-2)}`;
  return `${s.slice(0, 4)}••••${s.slice(-4)}`;
}

function readAiSecretFile(stateDir) {
  const raw = readJsonSafe(stateFiles(stateDir).ai, {}) || {};
  return {
    keys: raw.keys && typeof raw.keys === 'object' ? { ...raw.keys } : {},
    legacyKey: typeof raw.apiKey === 'string' ? raw.apiKey.trim() : '',
  };
}

export function saveAiCredentials(stateDir, params = {}) {
  const provider = AI_PROVIDERS[params.provider] ? params.provider : 'deepseek';
  const cur = readAiSecretFile(stateDir);
  const keys = { ...cur.keys };
  if (params.clear) {
    delete keys[provider];
  } else if (typeof params.apiKey === 'string') {
    const trimmed = params.apiKey.trim();
    if (trimmed) keys[provider] = trimmed;
    else delete keys[provider];
  }
  writeJsonAtomic(stateFiles(stateDir).ai, { version: 1, keys }, 0o600);
  return getAiStatus(stateDir, params);
}

export function resolveAiConfig(stateDir, overrides = {}) {
  const provId = AI_PROVIDERS[overrides.provider] ? overrides.provider : 'deepseek';
  const prov = AI_PROVIDERS[provId];
  const secrets = readAiSecretFile(stateDir);

  let apiKey = '';
  let keySource = 'missing';
  let matchedEnv = '';

  const fileKey = String(secrets.keys[provId] || '').trim();
  if (fileKey) {
    apiKey = fileKey;
    keySource = 'file';
  } else {
    for (const ev of prov.envVars) {
      const val = String(process.env[ev] || '').trim();
      if (val) {
        apiKey = val;
        keySource = 'env';
        matchedEnv = ev;
        break;
      }
    }
    if (!apiKey && secrets.legacyKey) {
      apiKey = secrets.legacyKey;
      keySource = 'file';
    }
  }

  const baseUrl = String(overrides.base_url || overrides.baseUrl || prov.baseUrl).trim().replace(/\/+$/, '');
  const isLocalUrl = /^https?:\/\/(localhost|127\.0\.0\.1|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/i.test(baseUrl);
  const keyOptional = Boolean(prov.keyOptional || isLocalUrl);
  if (!apiKey && keyOptional) {
    keySource = 'local_free';
  }

  const fastModel = String(overrides.fast_model || overrides.fastModel || prov.fastModel).trim() || prov.fastModel;
  const deepModel = String(overrides.deep_model || overrides.deepModel || prov.deepModel).trim() || prov.deepModel;
  const style = AI_STYLE_PROMPTS[overrides.style] ? overrides.style : 'balanced';
  const customPrompt = String(overrides.custom_prompt || overrides.customPrompt || '').trim();
  const includeHoldings = overrides.include_holdings === true || overrides.includeHoldings === true;
  const includeNotes = overrides.include_notes !== false && overrides.includeNotes !== false;
  const rawRiskPct = toNum(overrides.risk_pct ?? overrides.riskPct);
  const riskPct = rawRiskPct && rawRiskPct > 0.05 && rawRiskPct <= 10 ? roundN(rawRiskPct, 2) : 1.0;
  const protocol = overrides.protocol || prov.protocol || 'openai';

  return {
    provider: provId,
    provider_label: prov.label,
    protocol,
    base_url: baseUrl,
    fast_model: fastModel,
    deep_model: deepModel,
    style,
    custom_prompt: customPrompt,
    include_holdings: includeHoldings,
    include_notes: includeNotes,
    risk_pct: riskPct,
    api_key: apiKey,
    configured: Boolean(apiKey || keyOptional),
    key_source: keySource,
    env_var: matchedEnv || prov.envVars[0] || '',
    masked_key: apiKey ? maskApiKey(apiKey) : '',
  };
}

export function getAiStatus(stateDir, overrides = {}) {
  const cfg = resolveAiConfig(stateDir, overrides);
  const providersStatus = {};
  for (const id of Object.keys(AI_PROVIDERS)) {
    const c = resolveAiConfig(stateDir, { provider: id });
    providersStatus[id] = {
      configured: c.configured,
      key_source: c.key_source,
      env_var: c.env_var,
      masked_key: c.masked_key,
      default_base_url: AI_PROVIDERS[id].baseUrl,
      default_fast_model: AI_PROVIDERS[id].fastModel,
      default_deep_model: AI_PROVIDERS[id].deepModel,
    };
  }
  return {
    provider: cfg.provider,
    provider_label: cfg.provider_label,
    base_url: cfg.base_url,
    fast_model: cfg.fast_model,
    deep_model: cfg.deep_model,
    configured: cfg.configured,
    key_source: cfg.key_source,
    env_var: cfg.env_var,
    masked_key: cfg.masked_key,
    providers: providersStatus,
  };
}

export function cancelActiveAiStream(reqId = null) {
  if (!activeStream) return { cancelled: false };
  if (reqId && activeStream.reqId !== reqId) return { cancelled: false };
  const prevId = activeStream.reqId;
  try { activeStream.controller.abort(); } catch { /* ignore */ }
  activeStream = null;
  return { cancelled: true, req_id: prevId };
}

function buildHeaders(cfg) {
  const headers = { 'Content-Type': 'application/json' };
  if (cfg.protocol === 'anthropic') {
    if (cfg.api_key) headers['x-api-key'] = cfg.api_key;
    headers['anthropic-version'] = '2023-06-01';
  } else {
    const tok = cfg.api_key || 'EMPTY';
    headers.Authorization = `Bearer ${tok}`;
    if (cfg.provider === 'openrouter') {
      headers['HTTP-Referer'] = 'https://github.com/emacs-gfx/egaf-market';
      headers['X-Title'] = 'EGAF Market Workstation';
    }
  }
  return headers;
}

function buildEndpointUrl(cfg) {
  const base = cfg.base_url.replace(/\/+$/, '');
  if (cfg.protocol === 'anthropic') {
    return base.endsWith('/messages') ? base : `${base}/messages`;
  }
  if (base.endsWith('/chat/completions')) return base;
  return `${base}/chat/completions`;
}

function buildRequestBody(cfg, model, messages, { stream = true, maxTokens = 2048, temperature = 0.25 } = {}) {
  const isReasoner = /reasoner|r1|o1|o3|qwq|thinking/i.test(model);
  if (cfg.protocol === 'anthropic') {
    const sysMsgs = messages.filter((m) => m.role === 'system').map((m) => m.content).join('\n\n');
    const chatMsgs = messages
      .filter((m) => m.role !== 'system')
      .map((m) => ({ role: m.role === 'assistant' ? 'assistant' : 'user', content: String(m.content || '') }));
    return {
      model,
      system: sysMsgs || undefined,
      messages: chatMsgs.length ? chatMsgs : [{ role: 'user', content: '请分析。' }],
      max_tokens: maxTokens,
      stream,
      ...(isReasoner ? {} : { temperature }),
    };
  }
  const body = {
    model,
    messages: messages.map((m) => ({ role: m.role, content: String(m.content || '') })),
    stream,
    max_tokens: maxTokens,
  };
  if (!isReasoner) {
    body.temperature = temperature;
  }
  return body;
}

export async function probeAiConnection(stateDir, overrides = {}) {
  const cfg = resolveAiConfig(stateDir, overrides);
  if (!cfg.configured) {
    return {
      ok: false,
      provider: cfg.provider,
      model: cfg.fast_model,
      error: `尚未配置 ${cfg.provider_label} API Key（可点击配置密钥或设置环境变量 ${cfg.env_var}）`,
    };
  }
  const t0 = Date.now();
  const url = buildEndpointUrl(cfg);
  const body = buildRequestBody(
    cfg,
    cfg.fast_model,
    [{ role: 'user', content: '仅回复 OK 两个字母' }],
    { stream: false, maxTokens: 16, temperature: 0 }
  );
  try {
    const res = await fetch(url, {
      method: 'POST',
      headers: buildHeaders(cfg),
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(12000),
    });
    const latencyMs = Date.now() - t0;
    const rawTxt = await res.text();
    if (!res.ok) {
      let msg = rawTxt.slice(0, 180);
      try {
        const j = JSON.parse(rawTxt);
        msg = j?.error?.message || j?.message || msg;
      } catch { /* keep text */ }
      return { ok: false, provider: cfg.provider, model: cfg.fast_model, latency_ms: latencyMs, error: `HTTP ${res.status}: ${msg}` };
    }
    let reply = 'OK';
    try {
      const j = JSON.parse(rawTxt);
      reply =
        j?.choices?.[0]?.message?.content ||
        j?.content?.find?.((b) => b.type === 'text')?.text ||
        'OK';
    } catch { /* keep OK */ }
    return {
      ok: true,
      provider: cfg.provider,
      provider_label: cfg.provider_label,
      model: cfg.fast_model,
      latency_ms: latencyMs,
      reply: String(reply).trim().slice(0, 32),
    };
  } catch (err) {
    return {
      ok: false,
      provider: cfg.provider,
      model: cfg.fast_model,
      latency_ms: Date.now() - t0,
      error: err?.message || String(err),
    };
  }
}

export async function completeAiJson(stateDir, { system, user, config = {}, timeoutMs = 14000 } = {}) {
  const cfg = resolveAiConfig(stateDir, config);
  if (!cfg.configured) {
    throw new Error(`未配置 ${cfg.provider_label} API Key`);
  }
  const url = buildEndpointUrl(cfg);
  const body = buildRequestBody(
    cfg,
    cfg.fast_model,
    [
      { role: 'system', content: system },
      { role: 'user', content: user },
    ],
    { stream: false, maxTokens: 512, temperature: 0.1 }
  );
  const res = await fetch(url, {
    method: 'POST',
    headers: buildHeaders(cfg),
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(timeoutMs),
  });
  const rawTxt = await res.text();
  if (!res.ok) {
    throw new Error(`HTTP ${res.status}: ${rawTxt.slice(0, 160)}`);
  }
  const j = JSON.parse(rawTxt);
  const txt =
    j?.choices?.[0]?.message?.content ||
    j?.content?.find?.((b) => b.type === 'text')?.text ||
    '';
  const cleaned = String(txt)
    .replace(/<think>[\s\S]*?<\/think>/gi, '')
    .replace(/```json\s*/gi, '')
    .replace(/```/g, '')
    .trim();
  const m = cleaned.match(/\{[\s\S]*\}/);
  if (!m) throw new Error('模型未返回有效 JSON');
  return JSON.parse(m[0]);
}

// Deterministic fee-adjusted Risk/Reward & Position-Sizing calculator (NEVER LLM mental math).
export function computeDeterministicTradePlan({
  symbol = '',
  refPrice = null,
  decimals = 2,
  levels = [],
  equityCny = 200000,
  fxRate = 1.0,
  riskPct = 1.0,
} = {}) {
  const px = toNum(refPrice);
  if (!symbol || !px || px <= 0 || /^(sh000|sz399|bj899|yh_\^)/.test(symbol)) {
    return null;
  }
  const dec = Number.isInteger(decimals) ? decimals : px < 5 ? 3 : 2;
  const effEquity = Math.max(20000, toNum(equityCny, 200000) || 200000);
  const effFx = Math.max(0.05, toNum(fxRate, 1.0) || 1.0);
  const effRiskPct = Math.max(0.1, Math.min(5.0, toNum(riskPct, 1.0) || 1.0));
  const riskBudgetCny = effEquity * (effRiskPct / 100.0);

  const lowers = (levels || [])
    .filter((l) => toNum(l.price) && toNum(l.price) < px * 0.997)
    .sort((a, b) => b.price - a.price);
  const uppers = (levels || [])
    .filter((l) => toNum(l.price) && toNum(l.price) > px * 1.003)
    .sort((a, b) => a.price - b.price);

  const supportLv = lowers.find((l) => l.tag === '支撑') || lowers[0] || null;
  const defenseLv =
    lowers.find((l) => l.tag === '防守' && (!supportLv || l.price < supportLv.price * 0.998)) ||
    lowers[1] ||
    supportLv ||
    null;
  const targetLv = uppers.find((l) => l.tag === '目标') || uppers[0] || null;

  // Prefer pullback entry at support when current R:R is stretched and a deeper defense stop exists
  const curStop = roundN(
    defenseLv && defenseLv.price < px * 0.995
      ? defenseLv.price
      : supportLv && supportLv.price < px * 0.992
        ? supportLv.price
        : px * 0.955,
    dec
  );
  const curTarget = roundN(
    targetLv && targetLv.price > px * 1.008 ? targetLv.price : px * 1.08,
    dec
  );

  const rules = marketTradeRules(symbol);
  const evalEntry = (entryPx, stopPx, tgtPx, entryMode) => {
    if (!(entryPx > 0 && stopPx > 0 && stopPx < entryPx && tgtPx > entryPx)) return null;
    const perShareRiskLocal = entryPx - stopPx;
    const perShareRiskCny = perShareRiskLocal * effFx;
    if (perShareRiskCny <= 1e-6) return null;

    // Cap single position at 30% of portfolio equity AND within riskBudgetCny
    const rawByRisk = Math.floor(riskBudgetCny / perShareRiskCny);
    const rawByCap = Math.floor((effEquity * 0.30) / (entryPx * effFx));
    const rawMax = Math.max(0, Math.min(rawByRisk, rawByCap));
    let qty = 0;
    if (rawMax >= rules.min_qty) {
      qty = rules.lot > 1 ? Math.floor(rawMax / rules.lot) * rules.lot : rawMax;
    } else if (rules.min_qty > 0 && perShareRiskCny * rules.min_qty <= riskBudgetCny * 1.6) {
      qty = rules.min_qty;
    }
    const calcQty = Math.max(qty, rules.min_qty || 100);
    const buyFee = estimateOrderFees(symbol, false, entryPx * calcQty).total_fee;
    const sellStopFee = estimateOrderFees(symbol, true, stopPx * calcQty).total_fee;
    const sellTgtFee = estimateOrderFees(symbol, true, tgtPx * calcQty).total_fee;

    const netLossLocal = (entryPx - stopPx) * calcQty + buyFee + sellStopFee;
    const netGainLocal = Math.max(0, (tgtPx - entryPx) * calcQty - buyFee - sellTgtFee);
    const netRr = netLossLocal > 0 ? roundN(netGainLocal / netLossLocal, 2) : 0;

    return {
      symbol,
      entry_mode: entryMode, // 'current' | 'pullback'
      entry_price: roundN(entryPx, dec),
      stop_price: roundN(stopPx, dec),
      target_price: roundN(tgtPx, dec),
      stop_pct: roundN(((stopPx - entryPx) / entryPx) * 100, 2),
      target_pct: roundN(((tgtPx - entryPx) / entryPx) * 100, 2),
      net_rr: netRr,
      suggested_qty: qty,
      lot_step: rules.lot,
      risk_pct: effRiskPct,
      equity_cny: roundN(effEquity, 0),
      max_loss_cny: qty > 0 ? roundN(((entryPx - stopPx) * qty + buyFee + sellStopFee) * effFx, 0) : 0,
      est_gain_cny: qty > 0 ? roundN(Math.max(0, (tgtPx - entryPx) * qty - buyFee - sellTgtFee) * effFx, 0) : 0,
      roundtrip_fee_local: roundN(buyFee + sellTgtFee, 2),
    };
  };

  const curPlan = evalEntry(px, curStop, curTarget, 'current');
  let pbPlan = null;
  if (
    supportLv &&
    supportLv.price < px * 0.993 &&
    defenseLv &&
    defenseLv.price < supportLv.price * 0.992
  ) {
    pbPlan = evalEntry(supportLv.price, defenseLv.price, curTarget, 'pullback');
  } else if (supportLv && supportLv.price < px * 0.99) {
    pbPlan = evalEntry(supportLv.price, roundN(supportLv.price * 0.968, dec), curTarget, 'pullback');
  }

  if (!curPlan && !pbPlan) return null;
  const best =
    curPlan && curPlan.net_rr >= 1.5
      ? curPlan
      : pbPlan && (!curPlan || pbPlan.net_rr > curPlan.net_rr + 0.35)
        ? pbPlan
        : curPlan || pbPlan;

  const curRr = curPlan ? curPlan.net_rr : best.net_rr;
  const verdict =
    curRr >= 1.8
      ? 'favorable'
      : curRr >= 1.25
        ? 'neutral'
        : 'poor';
  const verdictText =
    verdict === 'favorable'
      ? `现价扣费净赔率 ${curRr}:1 达标`
      : verdict === 'neutral'
        ? `现价净赔率 ${curRr}:1 中性，回踩入场更优`
        : pbPlan
          ? `现价净赔率仅 ${curRr}:1 偏低，宜等回踩 ${pbPlan.entry_price} (赔率 ${pbPlan.net_rr}:1)`
          : `现价净赔率仅 ${curRr}:1 (<1.25)，不宜追高`;

  return {
    ...best,
    current_rr: curRr,
    pullback_entry: pbPlan ? pbPlan.entry_price : null,
    pullback_rr: pbPlan ? pbPlan.net_rr : null,
    verdict,
    verdict_text: verdictText,
  };
}

// Extract actionable price levels, deterministic R:R trade plan & referenced symbols.
export function extractActionAnchors(content, contextMeta = {}) {
  const text = String(content || '');
  const refPrice = toNum(contextMeta.ref_price);
  const primarySym = contextMeta.symbol || '';
  const dec = Number.isInteger(contextMeta.decimals) ? contextMeta.decimals : refPrice && refPrice < 5 ? 3 : 2;
  const levels = [];
  const seenPrices = new Set();

  if (primarySym && refPrice && refPrice > 0) {
    const loBound = refPrice * 0.45;
    const hiBound = refPrice * 2.2;
    const levelRe = /(支撑(?:位|线|区)?|压力(?:位|线|区)?|阻力(?:位|线|区)?|止损(?:位|线)?|目标(?:位|价)?|突破(?:位|价)?|防守(?:位|线)?)[^\d\n]{0,10}(\d+(?:\.\d{1,4})?)/g;
    for (const m of text.matchAll(levelRe)) {
      const kindWord = m[1];
      const px = toNum(m[2]);
      if (!px || px < loBound || px > hiBound) continue;
      const key = px.toFixed(dec);
      if (seenPrices.has(key)) continue;
      seenPrices.add(key);
      const isUpper = /压力|阻力|目标|突破/.test(kindWord);
      const shortTag =
        /止损|防守/.test(kindWord) ? '防守' :
        /支撑/.test(kindWord) ? '支撑' :
        /目标/.test(kindWord) ? '目标' :
        /突破/.test(kindWord) ? '突破' : '压力';
      levels.push({
        symbol: primarySym,
        tag: shortTag,
        price: roundN(px, dec),
        price_text: px.toFixed(dec),
        alert_kind: isUpper ? 'price_above' : 'price_below',
      });
      if (levels.length >= 4) break;
    }
  }

  const knownSymbols = Array.isArray(contextMeta.known_symbols) ? contextMeta.known_symbols : [];
  const symbols = [];
  const seenSyms = new Set();
  for (const item of knownSymbols) {
    if (!item?.symbol || seenSyms.has(item.symbol)) continue;
    const code6 = item.symbol.replace(/^[a-z]+_?/i, '');
    if (
      (item.name && text.includes(item.name)) ||
      (code6.length >= 4 && text.includes(code6)) ||
      item.symbol === primarySym
    ) {
      seenSyms.add(item.symbol);
      symbols.push({ symbol: item.symbol, name: item.name || item.symbol });
      if (symbols.length >= 6) break;
    }
  }

  const trade_plan =
    primarySym && refPrice && refPrice > 0 && contextMeta.enable_trade_plan !== false
      ? computeDeterministicTradePlan({
          symbol: primarySym,
          refPrice,
          decimals: dec,
          levels,
          equityCny: contextMeta.equity_cny,
          fxRate: contextMeta.fx_rate,
          riskPct: contextMeta.risk_pct,
        })
      : null;

  return {
    ref_price: refPrice,
    levels,
    symbols,
    trade_plan,
  };
}

// Incremental `<think>...</think>` tag splitter for models that inline reasoning inside `content`.
function createInlineThinkSplitter() {
  let inThink = false;
  let carry = '';
  let checkedStart = false;

  return function push(chunk) {
    if (!chunk) return { reasoning: '', content: '' };
    let buf = carry + chunk;
    carry = '';
    let reasoning = '';
    let content = '';

    if (!checkedStart && !inThink) {
      const trimmed = buf.trimStart();
      if ('<think>'.startsWith(trimmed) && trimmed.length < 7) {
        carry = buf;
        return { reasoning: '', content: '' };
      }
      checkedStart = true;
      if (trimmed.startsWith('<think>')) {
        inThink = true;
        buf = trimmed.slice(7);
      }
    }

    while (buf.length > 0) {
      if (inThink) {
        const closeIdx = buf.indexOf('</think>');
        if (closeIdx >= 0) {
          reasoning += buf.slice(0, closeIdx);
          buf = buf.slice(closeIdx + 8).replace(/^\s+/, '');
          inThink = false;
        } else {
          // Hold possible partial `</think>` suffix
          const partialMatch = buf.match(/<\/?[a-z]{0,6}$/i);
          if (partialMatch && '</think>'.startsWith(partialMatch[0].toLowerCase())) {
            reasoning += buf.slice(0, -partialMatch[0].length);
            carry = partialMatch[0];
          } else {
            reasoning += buf;
          }
          buf = '';
        }
      } else {
        const openIdx = buf.indexOf('<think>');
        if (openIdx >= 0) {
          content += buf.slice(0, openIdx);
          buf = buf.slice(openIdx + 7);
          inThink = true;
        } else {
          content += buf;
          buf = '';
        }
      }
    }
    return { reasoning, content };
  };
}

export async function streamAiCompletion(
  stateDir,
  {
    reqId,
    cacheKey,
    scope = 'stock',
    symbolsKey = '',
    title = '',
    tier = 'deep',
    messages = [],
    contextMeta = {},
    config = {},
    saveToDb = true,
  } = {}
) {
  cancelActiveAiStream();
  const cfg = resolveAiConfig(stateDir, config);
  if (!cfg.configured) {
    const errMsg = `尚未配置 ${cfg.provider_label} API Key（可在「设置 -> AI 投研引擎」配置密钥，或设置环境变量 ${cfg.env_var}）`;
    emitEvent('ai_error', { req_id: reqId, scope, symbols_key: symbolsKey, error: errMsg });
    return;
  }

  const model = tier === 'fast' ? cfg.fast_model : cfg.deep_model;
  const controller = new AbortController();
  activeStream = { reqId, controller };
  const t0 = Date.now();
  const url = buildEndpointUrl(cfg);
  const body = buildRequestBody(cfg, model, messages, { stream: true, maxTokens: 2400 });

  let fullReasoning = '';
  let fullContent = '';
  let pendReasoning = '';
  let pendContent = '';
  let lastEmitAt = 0;
  const splitThink = createInlineThinkSplitter();

  const flushChunk = (force = false) => {
    if (!pendReasoning && !pendContent) return;
    const now = Date.now();
    if (!force && now - lastEmitAt < 36) return;
    lastEmitAt = now;
    emitEvent('ai_chunk', {
      req_id: reqId,
      cache_key: cacheKey,
      scope,
      symbols_key: symbolsKey,
      title,
      provider: cfg.provider,
      model,
      reasoning_delta: pendReasoning,
      content_delta: pendContent,
      elapsed_ms: now - t0,
    });
    pendReasoning = '';
    pendContent = '';
  };

  try {
    const res = await fetch(url, {
      method: 'POST',
      headers: buildHeaders(cfg),
      body: JSON.stringify(body),
      signal: controller.signal,
    });

    if (!res.ok) {
      const errTxt = await res.text();
      let detail = errTxt.slice(0, 220);
      try {
        const j = JSON.parse(errTxt);
        detail = j?.error?.message || j?.message || detail;
      } catch { /* raw */ }
      throw new Error(`${cfg.provider_label} (${model}) 返回 HTTP ${res.status}: ${detail}`);
    }

    if (!res.body) {
      throw new Error('响应流为空');
    }

    const decoder = new TextDecoder('utf-8', { stream: true });
    let lineBuf = '';

    const handleSseData = (dataStr) => {
      if (!dataStr || dataStr === '[DONE]') return;
      let pkt;
      try {
        pkt = JSON.parse(dataStr);
      } catch {
        return;
      }
      if (cfg.protocol === 'anthropic') {
        if (pkt.type === 'content_block_delta' && pkt.delta) {
          if (pkt.delta.type === 'thinking_delta' && pkt.delta.thinking) {
            fullReasoning += pkt.delta.thinking;
            pendReasoning += pkt.delta.thinking;
          } else if (pkt.delta.type === 'text_delta' && pkt.delta.text) {
            fullContent += pkt.delta.text;
            pendContent += pkt.delta.text;
          }
        }
      } else {
        const choice = pkt?.choices?.[0];
        const delta = choice?.delta || choice?.message;
        if (!delta) return;
        const rDelta = delta.reasoning_content || delta.reasoning || '';
        const cDelta = typeof delta.content === 'string' ? delta.content : '';
        if (rDelta) {
          fullReasoning += rDelta;
          pendReasoning += rDelta;
        }
        if (cDelta) {
          const split = splitThink(cDelta);
          if (split.reasoning) {
            fullReasoning += split.reasoning;
            pendReasoning += split.reasoning;
          }
          if (split.content) {
            fullContent += split.content;
            pendContent += split.content;
          }
        }
      }
      flushChunk(false);
    };

    for await (const chunk of res.body) {
      if (controller.signal.aborted) return;
      lineBuf += decoder.decode(chunk, { stream: true });
      let nlIdx;
      while ((nlIdx = lineBuf.indexOf('\n')) >= 0) {
        const rawLine = lineBuf.slice(0, nlIdx).trim();
        lineBuf = lineBuf.slice(nlIdx + 1);
        if (rawLine.startsWith('data:')) {
          handleSseData(rawLine.slice(5).trim());
        }
      }
    }
    const tail = (lineBuf + decoder.decode()).trim();
    if (tail.startsWith('data:')) {
      handleSseData(tail.slice(5).trim());
    }
    flushChunk(true);

    if (controller.signal.aborted) return;

    const cleanContent = fullContent.trim() || (fullReasoning ? '（模型仅返回了推理过程，未输出正文）' : '');
    const actions = extractActionAnchors(cleanContent, contextMeta);
    const tradeDate = cnSessionInfo().ymd;
    const nowMs = Date.now();
    const meta = {
      ref_price: toNum(contextMeta.ref_price),
      actions,
      elapsed_ms: nowMs - t0,
      context_summary: contextMeta.summary_line || '',
    };

    if (saveToDb && cacheKey && cleanContent) {
      try {
        putAiAnalysis(stateDir, {
          cache_key: cacheKey,
          scope,
          symbols_key: symbolsKey,
          title,
          trade_date: tradeDate,
          ref_price: toNum(contextMeta.ref_price),
          provider: cfg.provider,
          model,
          reasoning: fullReasoning.trim(),
          content: cleanContent,
          meta,
          updated_at: nowMs,
        });
      } catch { /* non-fatal DB cache write */ }
    }

    emitEvent('ai_done', {
      req_id: reqId,
      cache_key: cacheKey,
      scope,
      symbols_key: symbolsKey,
      title,
      trade_date: tradeDate,
      ref_price: toNum(contextMeta.ref_price),
      provider: cfg.provider,
      provider_label: cfg.provider_label,
      model,
      reasoning: fullReasoning.trim(),
      content: cleanContent,
      actions,
      context_summary: contextMeta.summary_line || '',
      elapsed_ms: nowMs - t0,
      updated_at: nowMs,
    });
  } catch (err) {
    if (controller.signal.aborted || err?.name === 'AbortError') {
      return;
    }
    emitEvent('ai_error', {
      req_id: reqId,
      cache_key: cacheKey,
      scope,
      symbols_key: symbolsKey,
      error: err?.message || String(err),
    });
  } finally {
    if (activeStream?.reqId === reqId) {
      activeStream = null;
    }
  }
}
