// Single Canonical Volume & Amount Unit Contract for `egaf-market'.
//
// Canonical Invariants across ALL providers (Eastmoney, Tencent, Sina, Yahoo),
// live SSE/hybrid streams, SQLite `ohlcv_bars`, technical alerts, and UI:
//
// 1. Canonical `volume` (`bar.volume`, `quote.volume`, `f5.outer_vol`, `f5.inner_vol`, `tick.vol`):
//    - All CN symbols (`sh*`, `sz*`, `bj*` — equities, STAR `sh688*`, BSE `bj*`,
//      ETFs/LOFs, convertible bonds `sh11*`/`sz12*`, and indices `sh000*`/`sz399*`/`bj899*`):
//      ALWAYS in `手` (lots):
//        * Convertible bonds (`sh11*`, `sz12*`): 1 手 = 10 张
//        * Equities / ETFs / Indices:            1 手 = 100 股(份)
//    - HK equities/indices (`hk*`), US equities/indices (`yh_*`), Futures (`nf_*`, `hf_*`):
//      ALWAYS in native exchange units (`股` for HK/US, `手/合约` for futures).
//
// 2. Canonical `amount` (`bar.amount`, `quote.amount`, `tick.amount`):
//    - ALWAYS in base currency units (`元` / `港元` / `美元`, never `万元`).

import { toNum, roundN } from './http.mjs';

export function isCnSym(sym) {
  return /^(sh|sz|bj)\d{6}$/.test(String(sym || ''));
}

export function isCnIndexSym(sym) {
  return /^(sh000|sz399|bj899)\d{3}$/.test(String(sym || ''));
}

export function isCnConvertibleBondSym(sym) {
  return /^(sh11|sz12)\d{4}$/.test(String(sym || ''));
}

export function isCnStarMarketSym(sym) {
  return /^sh688\d{3}$/.test(String(sym || ''));
}

export function isHkIndexSym(sym) {
  return /^hk[A-Z]/.test(String(sym || ''));
}

export function isCnEquityLotHands(sym) {
  const s = String(sym || '');
  return isCnSym(s) && !isCnIndexSym(s);
}

// Number of underlying shares / bond units per canonical `volume` lot (`手`).
export function cnLotMultiplier(sym) {
  const s = String(sym || '');
  if (!isCnSym(s)) return 1;
  if (isCnConvertibleBondSym(s)) return 10;
  return 100;
}

// Normalize raw volume from PROVIDER into canonical `volume` units.
// Supported providers:
//   - 'eastmoney'     : stock/get, stock/sse, kline/get, trends2, details (already canonical)
//   - 'tencent-quote' : qt.gtimg.cn f[6] / f[7] / f[8]
//   - 'tencent-kline' : fqkline/get, hkfqkline/get, mkline
//   - 'tencent-intra' : minute/query, day/query
//   - 'sina-quote'    : hq.sinajs.cn f[8]
//   - 'sina-kline'    : CN_MarketDataService.getKLineData
//   - 'yahoo'         : query1.finance.yahoo.com
export function normalizeProviderVolume(sym, rawVol, provider) {
  const v = toNum(rawVol, null);
  if (v === null || !Number.isFinite(v)) return 0;
  if (v <= 0) return 0;
  const s = String(sym || '');

  switch (provider) {
    case 'eastmoney':
    case 'yahoo':
      return v;

    case 'tencent-quote':
      // On HK indices (`r_hkHSI`, `r_hkHSTECH`), Tencent puts turnover in 万港元 into f[6].
      if (isHkIndexSym(s)) return 0;
      // On STAR Market (`sh688*`), Tencent returns 股 instead of 手 across quote/kline/intraday.
      if (isCnStarMarketSym(s)) return roundN(v / 100, 2);
      return v;

    case 'tencent-kline':
    case 'tencent-intra':
      if (isHkIndexSym(s)) return 0;
      if (isCnStarMarketSym(s)) return roundN(v / 100, 2);
      return v;

    case 'sina-quote':
      if (!isCnSym(s)) return v;
      // Peculiarity of Sina `hq.sinajs.cn`: `sh000*` indices already report `f[8]` in `手`,
      // whereas `sz399*`/`bj899*` indices and all CN equities/ETFs report `股` (and bonds `张`).
      if (s.startsWith('sh000')) return v;
      return roundN(v / cnLotMultiplier(s), 2);

    case 'sina-kline':
      // Sina `CN_MarketDataService.getKLineData` ALWAYS reports `股` (or `张` for bonds),
      // INCLUDING `sh000*` Shanghai indices!
      if (!isCnSym(s)) return v;
      return roundN(v / cnLotMultiplier(s), 2);

    default:
      return v;
  }
}

// Normalize raw turnover amount from PROVIDER into canonical base currency (`元`/`港元`/`美元`).
export function normalizeProviderAmount(sym, rawAmt, provider) {
  const a = toNum(rawAmt, null);
  if (a === null || !Number.isFinite(a) || a <= 0) return null;
  const s = String(sym || '');

  switch (provider) {
    case 'tencent-quote':
      // Tencent `qt.gtimg.cn` `f[37]` is `万元` for all CN symbols and `万港元` for HK indices,
      // while HK equities (`hk00700`) and US symbols (`usAAPL`) are already in `港元`/`美元`.
      if (isCnSym(s) || isHkIndexSym(s)) return roundN(a * 1e4, 0);
      return roundN(a, 2);

    case 'tencent-hk-kline':
      // Tencent `hkfqkline` `r[8]` reports turnover in `万港元` for HK equities.
      if (s.startsWith('hk')) return roundN(a * 1e4, 0);
      return roundN(a, 2);

    default:
      return a;
  }
}

// Compute session VWAP (`均价`) from canonical `volume` and canonical `amount`.
// Returns `null` for indices where point level != amount / volume.
export function canonicalVwapFromVolAmt(sym, canonicalVol, canonicalAmt) {
  const s = String(sym || '');
  if (isCnIndexSym(s) || isHkIndexSym(s) || s.includes('^')) return null;
  const vol = toNum(canonicalVol, 0);
  const amt = toNum(canonicalAmt, 0);
  if (!(vol > 0) || !(amt > 0)) return null;
  return roundN(amt / (vol * cnLotMultiplier(s)), 4);
}
