// Multi-provider streaming AI Research Engine for `egaf-market' (zero external npm packages).
// Supports OpenAI-compatible SSE (DeepSeek, OpenRouter, Local DGX/Ollama/vLLM, OpenAI, Gemini)
// and Anthropic Messages SSE, with `0600' `ai.json' credential isolation, environment variable
// auto-discovery, `<think>' / `reasoning_content' separation, instant AbortController cancellation,
// actionable level/symbol extraction, and SQLite WAL `ai_analyses' persistence.

import { readJsonSafe, writeJsonAtomic, toNum, roundN } from './http.mjs';
import { stateFiles } from './state-files.mjs';
import { emitEvent } from './live-state.mjs';
import { cnSessionInfo, putAiAnalysis } from './storage.mjs';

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

// Extract actionable price levels & referenced symbols from completed AI text.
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

  return { levels, symbols };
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
