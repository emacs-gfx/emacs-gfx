// Shared singleton real-time stream state & event emitter (breaks kline <-> stream cycles).
import { getDefaultStateDir } from './http.mjs';

export function emitEvent(event, data) {
  process.stdout.write(JSON.stringify({ event, data }) + '\n');
}

export const liveStream = {
  gen: 0,
  active: false,
  simulating: false,
  modeLabel: 'idle',
  symbol: '',
  secid: null,
  period: '1D',
  adj: 'qfq',
  mode: 'candle',
  stateDir: getDefaultStateDir(),
  sseBase: process.env.EGAF_MARKET_SSE_BASE || '',
  watchdogMs: 45000,
  abortCtrl: null,
  fastPollTimer: null,
  hybridPollTimer: null,
  watchPulseTimer: null,
  simTimer: null,
  flushTimer: null,
  stockSseLastFrameAt: 0,
  detailsSseLastFrameAt: 0,
  hasSessionActivity: false,
  watchSymbols: [],
  benchmarkSymbols: [],
  lastPulseDigest: '',
  rawStock: {},
  quote: null,
  f5: null,
  ticks: [],
  tickSeq: 0,
  flashSeq: 0,
  flashDir: null,
  latestTickDir: null,
  bars: [],
  barsDate: '',
  hfqFactor: null,
  prevClose: null,
  lastTotalHands: null,
  lastTotalAmount: null,
  lastTradeTime: '',
  lastTradeDate: '',
  lastEventAt: 0,
  reconnectCount: 0,
  pendingTailBar: null,
  pendingAppendBar: false,
  pendingReplaceBars: null,
  pendingAlerts: [],
};


let _syncBaselineFn = null;
export function registerSyncLiveStreamBaseline(fn) { _syncBaselineFn = fn; }
export function syncLiveStreamBaseline(klineObj) { if (_syncBaselineFn) _syncBaselineFn(klineObj); }

let _breadthFetcherFn = null;
export function registerBreadthFetcher(fn) { _breadthFetcherFn = fn; }
export function getBreadthFetcher() { return _breadthFetcherFn; }
