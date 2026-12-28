// Standard BrokerAdapter abstraction with built-in LongPort OpenAPI HMAC-SHA256 adapter.
import crypto from 'node:crypto';
import { readJsonSafe } from './http.mjs';
import { stateFiles } from './state-files.mjs';

function readBrokerCredentials(stateDir) {
  const fileCfg = readJsonSafe(stateFiles(stateDir).broker, {}) || {};
  const appKey = process.env.LONGPORT_APP_KEY || fileCfg.appKey || '';
  const appSecret = process.env.LONGPORT_APP_SECRET || fileCfg.appSecret || '';
  const accessToken = process.env.LONGPORT_ACCESS_TOKEN || fileCfg.accessToken || '';
  const apiBase = process.env.LONGPORT_HTTP_URL || fileCfg.apiBase || 'https://openapi.longportapp.com';
  const mode = fileCfg.mode || (appKey && appSecret && accessToken ? 'longport' : 'paper');
  const configured = Boolean(appKey && appSecret && accessToken);
  return { mode: configured && mode === 'longport' ? 'longport' : 'paper', configured, appKey, appSecret, accessToken, apiBase };
}

function toLongPortSymbol(sym) {
  if (sym.startsWith('hk')) return `${Number(sym.slice(2)) || sym.slice(2)}.HK`;
  if (sym.startsWith('yh_')) return `${sym.slice(3)}.US`;
  if (sym.startsWith('sh')) return `${sym.slice(2)}.SH`;
  if (sym.startsWith('sz')) return `${sym.slice(2)}.SZ`;
  return sym;
}

async function longPortRequest(creds, method, apiPath, queryObj = null, bodyObj = null) {
  if (!creds.configured) {
    throw new Error('尚未配置长桥 LongPort OpenAPI 凭据（AppKey / AppSecret / AccessToken）');
  }
  const qs = queryObj
    ? Object.entries(queryObj)
        .filter(([, v]) => v !== undefined && v !== null && v !== '')
        .map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`)
        .join('&')
    : '';
  const ts = String(Math.floor(Date.now() / 1000));
  const bodyStr = bodyObj ? JSON.stringify(bodyObj) : '';
  const mtd = method.toUpperCase();
  const signedHeaders = `authorization:${creds.accessToken}\nx-api-key:${creds.appKey}\nx-timestamp:${ts}\n`;
  let canonical = `${mtd}|${apiPath}|${qs}|${signedHeaders}|authorization;x-api-key;x-timestamp|`;
  if (bodyStr) {
    const payloadHash = crypto.createHash('sha1').update(bodyStr, 'utf8').digest('hex');
    canonical += payloadHash;
  }
  const canonicalHash = crypto.createHash('sha1').update(canonical, 'utf8').digest('hex');
  const signStr = `HMAC-SHA256|${canonicalHash}`;
  const sig = crypto.createHmac('sha256', creds.appSecret).update(signStr, 'utf8').digest('hex');

  const url = `${creds.apiBase.replace(/\/$/, '')}${apiPath}${qs ? '?' + qs : ''}`;
  const headers = {
    'X-Api-Key': creds.appKey,
    Authorization: creds.accessToken,
    'X-Timestamp': ts,
    'X-Api-Signature': `HMAC-SHA256 SignedHeaders=authorization;x-api-key;x-timestamp, Signature=${sig}`,
    'Content-Type': 'application/json; charset=utf-8',
  };
  const res = await fetch(url, { method: mtd, headers, body: bodyStr || undefined });
  const json = await res.json();
  if (!res.ok || (json.code !== undefined && json.code !== 0)) {
    throw new Error(`LongPort API 错误 (${json.code ?? res.status}): ${json.message || JSON.stringify(json)}`);
  }
  return json.data;
}


export function createBrokerAdapter(stateDir) {
  const creds = readBrokerCredentials(stateDir);
  return {
    name: creds.mode === 'longport' ? 'longport' : 'paper',
    configured: Boolean(creds.configured),
    creds,
    async syncBalance() {
      if (!creds.configured) return null;
      return await longPortRequest(creds, 'GET', '/v1/asset/account');
    },
    async syncPositions() {
      if (!creds.configured) return null;
      return await longPortRequest(creds, 'GET', '/v1/asset/stock');
    },
    async placeOrder(payload) {
      if (!creds.configured) throw new Error('Broker not configured');
      return await longPortRequest(creds, 'POST', '/v1/trade/order', null, payload);
    },
    async health() {
      return { adapter: creds.mode, configured: Boolean(creds.configured) };
    },
  };
}

export { readBrokerCredentials, toLongPortSymbol, longPortRequest };
