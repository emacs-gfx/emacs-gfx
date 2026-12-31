// Multi-market symbol normalization, aliases, suggest search, multipliers & Eastmoney SecID registry.
import {
  EM_HEADERS, SINA_HEADERS, getDefaultStateDir, cacheGet, cacheSet, emSecidCache,
  fetchText, fetchEmJsonWithMirror,
} from './http.mjs';
import { loadAllSymbolMeta, upsertSymbolMeta } from './storage.mjs';

// ------------------------------------------------------------------ Symbol Normalization

const CN_ALIASES = {
  上证指数: 'sh000001', 上证: 'sh000001', 深证成指: 'sz399001', 创业板指: 'sz399006',
  沪深300: 'sh000300', 中证500: 'sh000905', 中证1000: 'sh000852', 科创50: 'sh000688',
  上证50: 'sh000016', 北证50: 'bj899050',
  '50ETF': 'sh510050', '300ETF': 'sh510300', '500ETF': 'sh510500', 科创50ETF: 'sh588000',
  茅台: 'sh600519', 贵州茅台: 'sh600519', 宁德: 'sz300750', 宁德时代: 'sz300750',
  比亚迪: 'sz002594', 招商银行: 'sh600036', 五粮液: 'sz000858', 中国平安: 'sh601318',
  中芯国际: 'sh688981', 东方财富: 'sz300059', 寒武纪: 'sh688256', 赛力斯: 'sh601127',
};

const HK_ALIASES = {
  恒生指数: 'hkHSI', 恒指: 'hkHSI', HSI: 'hkHSI',
  恒生科技: 'hkHSTECH', 恒科: 'hkHSTECH', HSTECH: 'hkHSTECH',
  国企指数: 'hkHSCEI', HSCEI: 'hkHSCEI',
  腾讯: 'hk00700', 腾讯控股: 'hk00700', 阿里: 'hk09988', 阿里巴巴: 'hk09988',
  美团: 'hk03690', 小米: 'hk01810', 小米集团: 'hk01810', 中海油: 'hk00883',
  比亚迪股份: 'hk01211', 港交所: 'hk00388',
};

const US_ALIASES = {
  纳指: 'yh_^IXIC', 纳斯达克: 'yh_^IXIC', IXIC: 'yh_^IXIC',
  标普: 'yh_^GSPC', 标普500: 'yh_^GSPC', SPX: 'yh_^GSPC',
  道指: 'yh_^DJI', 道琼斯: 'yh_^DJI', DJI: 'yh_^DJI',
  费城半导体: 'yh_^SOX', 费半: 'yh_^SOX', SOX: 'yh_^SOX',
  日经225: 'yh_^N225', 日经: 'yh_^N225', 日经指数: 'yh_^N225', N225: 'yh_^N225', NIKKEI: 'yh_^N225',
  韩国KOSPI: 'yh_^KS11', 韩国综指: 'yh_^KS11', 韩国综合指数: 'yh_^KS11', 韩国指数: 'yh_^KS11', KOSPI: 'yh_^KS11', KS11: 'yh_^KS11',
  台湾加权: 'yh_^TWII', 台湾加权指数: 'yh_^TWII', 台股加权: 'yh_^TWII', TWII: 'yh_^TWII',
  德国DAX: 'yh_^GDAXI', 德国DAX30: 'yh_^GDAXI', 德国DAX40: 'yh_^GDAXI', DAX: 'yh_^GDAXI', GDAXI: 'yh_^GDAXI',
  英国富时100: 'yh_^FTSE', 英国富时: 'yh_^FTSE', 富时100: 'yh_^FTSE', FTSE: 'yh_^FTSE',
  法国CAC40: 'yh_^FCHI', 法国CAC: 'yh_^FCHI', CAC40: 'yh_^FCHI', FCHI: 'yh_^FCHI',
  十年美债: 'yh_^TNX', 美债10Y: 'yh_^TNX', TNX: 'yh_^TNX',
  美元指数: 'yh_DX-Y.NYB', DXY: 'yh_DX-Y.NYB',
  离岸人民币: 'yh_USDCNH=X', USDCNH: 'yh_USDCNH=X',
  英伟达: 'yh_NVDA', 苹果: 'yh_AAPL', 微软: 'yh_MSFT', 特斯拉: 'yh_TSLA',
  谷歌: 'yh_GOOGL', 亚马逊: 'yh_AMZN', 博通: 'yh_AVGO', 台积电: 'yh_TSM',
};

const GLOBAL_FUT_ALIASES = {
  富时中国A50: 'hf_CHA50CFD', 富时A50: 'hf_CHA50CFD', A50期指: 'hf_CHA50CFD', A50: 'hf_CHA50CFD',
  富时中国A50期指: 'hf_CHA50CFD', 富时中国A50期指当月连续: 'hf_CHA50CFD', CHA50CFD: 'hf_CHA50CFD', CN00Y: 'hf_CHA50CFD',
  小型纳指: 'hf_NQ', 小型纳指连续: 'hf_NQ', 纳指期货: 'hf_NQ', 纳指期指: 'hf_NQ', NQ00Y: 'hf_NQ', NQ: 'hf_NQ',
  小型标普: 'hf_ES', 小型标普连续: 'hf_ES', 标普期货: 'hf_ES', 标普期指: 'hf_ES', ES00Y: 'hf_ES', ES: 'hf_ES',
  小型道指: 'hf_YM', 小型道指连续: 'hf_YM', 道指期货: 'hf_YM', 道指期指: 'hf_YM', YM00Y: 'hf_YM', YM: 'hf_YM',
  纽约黄金: 'hf_GC', COMEX黄金: 'hf_GC', GC: 'hf_GC',
  纽约白银: 'hf_SI', COMEX白银: 'hf_SI', SI: 'hf_SI',
  WTI原油: 'hf_CL', 美原油: 'hf_CL', 纽约原油: 'hf_CL', CL: 'hf_CL',
  布伦特原油: 'hf_OIL', 布油: 'hf_OIL', B00Y: 'hf_OIL', OIL: 'hf_OIL',
  美铜: 'hf_HG', 伦铜: 'hf_CAD',
};

const GLOBAL_MACRO_CATALOG = [
  { symbol: 'hf_CHA50CFD', name: '富时中国A50期指', market: 'FUT', type_label: '期指',
    keywords: ['富时中国a50', '富时a50', 'a50期指', 'a50', '富时中国a50期指当月连续', 'cn00y', 'cha50cfd'] },
  { symbol: 'hf_NQ', name: '小型纳指连续', market: 'FUT', type_label: '期指',
    keywords: ['小型纳指', '小型纳指连续', '纳指期货', '纳指期指', 'nq', 'nq00y'] },
  { symbol: 'hf_ES', name: '小型标普连续', market: 'FUT', type_label: '期指',
    keywords: ['小型标普', '小型标普连续', '标普期货', '标普期指', 'es', 'es00y'] },
  { symbol: 'hf_YM', name: '小型道指连续', market: 'FUT', type_label: '期指',
    keywords: ['小型道指', '小型道指连续', '道指期货', '道指期指', 'ym', 'ym00y'] },
  { symbol: 'nf_IF0', name: '沪深300主连', market: 'FUT', type_label: '期指',
    keywords: ['沪深300主连', '沪深300股指', '沪深300期指', 'if0', 'ifm'] },
  { symbol: 'nf_IH0', name: '上证50主连', market: 'FUT', type_label: '期指',
    keywords: ['上证50主连', '上证50股指', '上证50期指', 'ih0', 'ihm'] },
  { symbol: 'nf_IC0', name: '中证500主连', market: 'FUT', type_label: '期指',
    keywords: ['中证500主连', '中证500股指', '中证500期指', 'ic0', 'icm'] },
  { symbol: 'nf_IM0', name: '中证1000主连', market: 'FUT', type_label: '期指',
    keywords: ['中证1000主连', '中证1000股指', '中证1000期指', 'im0', 'imm'] },
  { symbol: 'yh_^KS11', name: '韩国KOSPI', market: 'INTL-IDX', type_label: '全球指数',
    keywords: ['韩国kospi', '韩国综指', '韩国综合指数', '韩国指数', 'kospi', 'ks11', '韩国'] },
  { symbol: 'yh_^N225', name: '日经225', market: 'INTL-IDX', type_label: '全球指数',
    keywords: ['日经225', '日经指数', '日经', 'n225', 'nikkei', '日本'] },
  { symbol: 'yh_^TWII', name: '台湾加权', market: 'INTL-IDX', type_label: '全球指数',
    keywords: ['台湾加权', '台湾加权指数', '台股加权', 'twii'] },
  { symbol: 'yh_^GDAXI', name: '德国DAX', market: 'INTL-IDX', type_label: '全球指数',
    keywords: ['德国dax', 'dax', 'dax30', 'dax40', 'gdaxi'] },
  { symbol: 'yh_^FTSE', name: '英国富时100', market: 'INTL-IDX', type_label: '全球指数',
    keywords: ['英国富时100', '富时100', '英国富时', 'ftse', 'ftse100'] },
  { symbol: 'yh_^FCHI', name: '法国CAC40', market: 'INTL-IDX', type_label: '全球指数',
    keywords: ['法国cac40', '法国cac', 'cac40', 'fchi'] },
  { symbol: 'yh_^SOX', name: '费城半导体', market: 'US', type_label: '美指',
    keywords: ['费城半导体', '费半', 'sox'] },
  { symbol: 'yh_^IXIC', name: '纳斯达克', market: 'US', type_label: '美指',
    keywords: ['纳斯达克', '纳指', 'ixic', 'nasdaq'] },
  { symbol: 'yh_^GSPC', name: '标普500', market: 'US', type_label: '美指',
    keywords: ['标普500', '标普', 'spx', 'gspc'] },
  { symbol: 'yh_^DJI', name: '道琼斯', market: 'US', type_label: '美指',
    keywords: ['道琼斯', '道指', 'dji', 'djia'] },
  { symbol: 'hkHSI', name: '恒生指数', market: 'HK', type_label: '港指',
    keywords: ['恒生指数', '恒指', 'hsi'] },
  { symbol: 'hkHSTECH', name: '恒生科技', market: 'HK', type_label: '港指',
    keywords: ['恒生科技', '恒科', 'hstech'] },
  { symbol: 'yh_DX-Y.NYB', name: '美元指数', market: 'FX', type_label: '外汇',
    keywords: ['美元指数', '美元', 'dxy', 'udi'] },
  { symbol: 'yh_USDCNH=X', name: '离岸人民币', market: 'FX', type_label: '外汇',
    keywords: ['离岸人民币', '人民币汇率', 'usdcnh'] },
  { symbol: 'hf_GC', name: '纽约黄金', market: 'FUT', type_label: '期货',
    keywords: ['纽约黄金', 'comex黄金', '伦敦金', '黄金期货', 'gc'] },
  { symbol: 'nf_AU0', name: '沪金主连', market: 'FUT', type_label: '期货',
    keywords: ['沪金主连', '沪金', 'au0', 'aum'] },
  { symbol: 'hf_SI', name: 'COMEX白银', market: 'FUT', type_label: '期货',
    keywords: ['comex白银', '纽约白银', '白银期货', 'si'] },
  { symbol: 'nf_AG0', name: '沪银主连', market: 'FUT', type_label: '期货',
    keywords: ['沪银主连', '沪银', 'ag0', 'agm'] },
  { symbol: 'hf_CL', name: 'WTI原油', market: 'FUT', type_label: '期货',
    keywords: ['wti原油', '美原油', '纽约原油', 'cl'] },
  { symbol: 'hf_OIL', name: '布伦特原油', market: 'FUT', type_label: '期货',
    keywords: ['布伦特原油', '布油', 'brent', 'b00y', 'oil'] },
  { symbol: 'nf_SC0', name: '原油主连', market: 'FUT', type_label: '期货',
    keywords: ['原油主连', '国内原油', '上海原油', 'sc0', 'scm'] },
];

const CN_FUT_ALIASES = {
  沪深300股指: 'IF0', 沪深300主连: 'IF0', 沪深主连: 'IF0', IFM: 'IF0',
  上证50股指: 'IH0', 上证50主连: 'IH0', 上证主连: 'IH0', IHM: 'IH0',
  中证500股指: 'IC0', 中证500主连: 'IC0', ICM: 'IC0',
  中证1000股指: 'IM0', 中证1000主连: 'IM0', IMM: 'IM0',
  十年期国债: 'T0', 三十年期国债: 'TL0',
  沪金: 'AU0', 沪金主连: 'AU0', AUM: 'AU0',
  沪银: 'AG0', 沪银主连: 'AG0', AGM: 'AG0',
  沪铜: 'CU0', 沪铝: 'AL0', 螺纹钢: 'RB0',
  原油: 'SC0', 原油主连: 'SC0', 国内原油: 'SC0', SCM: 'SC0',
  燃油: 'FU0', 铁矿石: 'I0', 甲醇: 'MA0', 纯碱: 'SA0', 豆粕: 'M0', 碳酸锂: 'LC0',
};

const CFFEX_NAMES = {
  IF: '沪深300股指', IH: '上证50股指', IC: '中证500股指', IM: '中证1000股指',
  T: '十年期国债', TF: '五年期国债', TS: '两年期国债', TL: '三十年期国债',
};

const YAHOO_NAMES = {
  '^IXIC': '纳斯达克', '^GSPC': '标普500', '^DJI': '道琼斯', '^SOX': '费城半导体',
  '^N225': '日经225', '^KS11': '韩国KOSPI', '^TWII': '台湾加权',
  '^GDAXI': '德国DAX', '^FTSE': '英国富时100', '^FCHI': '法国CAC40',
  '^TNX': '十年美债', 'DX-Y.NYB': '美元指数', 'USDCNH=X': '离岸人民币',
  'EURUSD=X': '欧元/美元', 'USDJPY=X': '美元/日元',
  NVDA: '英伟达', AAPL: '苹果', MSFT: '微软', TSLA: '特斯拉',
  SPY: '标普500ETF', QQQ: '纳指100ETF', GOOGL: '谷歌', AMZN: '亚马逊', META: 'Meta',
};

const FUT_MULTIPLIERS = {
  IH: 300, IF: 300, IC: 200, IM: 200, T: 10000, TF: 10000, TL: 10000, TS: 20000,
  AU: 1000, AG: 15, CU: 5, AL: 5, ZN: 5, PB: 5, NI: 1, SN: 1, AO: 20,
  RB: 10, HC: 10, I: 100, J: 100, JM: 60, FU: 10, BU: 10, RU: 10, SC: 1000,
  MA: 10, TA: 5, FG: 20, SA: 20, SR: 10, CF: 5, M: 10, Y: 10, P: 10, LC: 1, SI: 5,
};

const suggestNameCache = new Map();
const canonicalNameCache = new Map();
let hydratedStateDir = '';

function ensureCanonicalNamesHydrated(stateDir = '') {
  const dir = stateDir || getDefaultStateDir();
  if (!dir || dir === hydratedStateDir) return;
  hydratedStateDir = dir;
  for (const row of loadAllSymbolMeta(dir)) {
    if (row?.symbol && row?.name) {
      canonicalNameCache.set(row.symbol, row.name);
    }
  }
}

function isCnFundSym(sym) {
  return /^(sh5[012368]|sz15|sz16)\d{4}$/.test(String(sym || ''));
}

function rememberCanonicalName(sym, name, stateDir = '') {
  ensureCanonicalNamesHydrated(stateDir);
  const s = String(sym || '').trim();
  const n = String(name || '').trim();
  if (!s || !n || n === s || n === '-' || /^\d{5,6}$/.test(n)) return;
  const cur = canonicalNameCache.get(s);
  if (!cur || (isCnFundSym(s) && n.length > cur.length) || (!isCnFundSym(s) && cur !== n)) {
    canonicalNameCache.set(s, n);
    const dir = stateDir || getDefaultStateDir();
    if (dir) {
      upsertSymbolMeta(dir, {
        symbol: s,
        name: n,
        market: marketTagOf(s),
        type_label: inferDirectTypeLabel(s),
        decimals: isCnFundSym(s) ? 3 : null,
      });
    }
  }
}

function getCanonicalName(sym, stateDir = '') {
  ensureCanonicalNamesHydrated(stateDir);
  return canonicalNameCache.get(String(sym || '').trim()) || null;
}

function inferDirectTypeLabel(sym) {
  const s = String(sym || '');
  if (/^bk\d{4}$/i.test(s)) return '板块';
  if (/^(sh000|sz399|bj899)/.test(s)) return '指数';
  if (isCnFundSym(s)) return 'ETF';
  if (/^(sh11|sz12)\d{4}$/.test(s)) return '转债';
  if (/^sh688\d{3}$/.test(s)) return '科创';
  if (/^sz30\d{4}$/.test(s)) return '创业';
  if (/^bj\d{6}$/.test(s)) return '北A';
  if (/^sh\d{6}$/.test(s)) return '沪A';
  if (/^sz\d{6}$/.test(s)) return '深A';
  if (/^hk\d{5}$/.test(s)) return '港股';
  if (/^hk[A-Z]/.test(s)) return '港指';
  if (/^yh_\^(?:N225|KS11|TWII|GDAXI|FTSE|FCHI)$/i.test(s)) return '全球指数';
  if (/^hf_(?:CHA50CFD|NQ|ES|YM)$/i.test(s) || /^nf_(?:IF|IH|IC|IM)\d*$/i.test(s)) return '期指';
  if (s.startsWith('yh_')) return '美股';
  if (s.startsWith('nf_') || s.startsWith('hf_')) return '期货';
  return marketTagOf(s);
}

function normalizeSync(rawInput) {
  let raw = String(rawInput || '').trim();
  if (!raw) return '';
  const eqIdx = raw.indexOf('=');
  if (eqIdx > 0 && !raw.includes('=X') && !raw.includes('=F')) {
    raw = raw.slice(0, eqIdx).trim();
  }
  if (CN_ALIASES[raw]) return CN_ALIASES[raw];
  const up = raw.toUpperCase();
  if (CN_ALIASES[up]) return CN_ALIASES[up];
  if (HK_ALIASES[raw]) return HK_ALIASES[raw];
  if (HK_ALIASES[up]) return HK_ALIASES[up];
  if (US_ALIASES[raw]) return US_ALIASES[raw];
  if (US_ALIASES[up]) return US_ALIASES[up];
  if (GLOBAL_FUT_ALIASES[raw]) return GLOBAL_FUT_ALIASES[raw];
  if (GLOBAL_FUT_ALIASES[up]) return GLOBAL_FUT_ALIASES[up];
  if (CN_FUT_ALIASES[raw]) return `nf_${CN_FUT_ALIASES[raw]}`;
  if (CN_FUT_ALIASES[up]) return `nf_${CN_FUT_ALIASES[up]}`;

  const lo = raw.toLowerCase();
  if (/^bk\d{4}$/.test(lo)) return lo;
  if (/^90\.bk\d{4}$/.test(lo)) return lo.slice(3);
  if (/^(sh|sz|bj)\d{6}$/.test(lo)) return lo;
  if (/^s_(sh|sz|bj)\d{6}$/.test(lo)) return lo.slice(2);
  if (/^\d{6}$/.test(raw)) {
    if (/^(920|4|8)/.test(raw)) return `bj${raw}`;
    if (/^(6|900|5)/.test(raw)) return `sh${raw}`;
    return `sz${raw}`;
  }
  if (/^\d{5}$/.test(raw)) return `hk${raw}`;
  if (/^(\d{1,5})\.HK$/i.test(raw)) {
    return `hk${raw.split('.')[0].padStart(5, '0')}`;
  }
  if (/^(\d{6})\.(SH|SS)$/i.test(raw)) return `sh${raw.slice(0, 6)}`;
  if (/^(\d{6})\.SZ$/i.test(raw)) return `sz${raw.slice(0, 6)}`;
  if (/^(\d{6})\.BJ$/i.test(raw)) return `bj${raw.slice(0, 6)}`;
  if (lo.startsWith('hk')) {
    const rest = raw.slice(2).trim();
    if (/^\d{1,5}$/.test(rest)) return `hk${rest.padStart(5, '0')}`;
    return `hk${rest.toUpperCase()}`;
  }
  if (lo.startsWith('nf_')) return `nf_${raw.slice(3).trim().toUpperCase()}`;
  if (lo.startsWith('hf_')) return `hf_${raw.slice(3).trim().toUpperCase()}`;
  if (lo.startsWith('yh_')) return `yh_${raw.slice(3).trim()}`;
  if (/^[A-Za-z]{1,2}\d{3,4}$/.test(raw)) return `nf_${up}`;
  if (/^([A-Z]{1,5})\.US$/i.test(raw)) return `yh_${raw.split('.')[0].toUpperCase()}`;
  if (raw.startsWith('^') && /^\^[A-Z0-9._-]{2,9}$/.test(up)) return `yh_${up}`;
  return '';
}

function mapEastmoneySuggestRow(it) {
  if (!it || !it.Code) return null;
  const code = String(it.Code).trim();
  const upCode = code.toUpperCase();
  const name = String(it.Name || code).trim();
  const cls = String(it.Classify || '');
  const mkt = String(it.MarketType || '');
  const mktNum = String(it.MktNum || '');
  const st = String(it.SecurityTypeName || '');
  const jys = String(it.JYS || '');

  // Eastmoney Global Indices (`MktNum === '100'`) & FTSE China A50 Futures (`104.CN00Y`)
  const EM_GLOBAL_INDEX_MAP = {
    N225: 'yh_^N225',
    KS11: 'yh_^KS11',
    TWII: 'yh_^TWII',
    GDAXI: 'yh_^GDAXI',
    FTSE: 'yh_^FTSE',
    FCHI: 'yh_^FCHI',
    SOX: 'yh_^SOX',
    NDX: 'yh_^IXIC',
    IXIC: 'yh_^IXIC',
    SPX: 'yh_^GSPC',
    DJIA: 'yh_^DJI',
    UDI: 'yh_DX-Y.NYB',
    HSI: 'hkHSI',
    HSCEI: 'hkHSCEI',
    HSTECH: 'hkHSTECH',
  };
  if (
    (mktNum === '100' || mktNum === '251' || cls === 'UniversalIndex') &&
    EM_GLOBAL_INDEX_MAP[upCode]
  ) {
    const gSym = EM_GLOBAL_INDEX_MAP[upCode];
    return {
      symbol: gSym,
      name,
      market: marketTagOf(gSym),
      type_label: inferDirectTypeLabel(gSym),
    };
  }
  if ((mktNum === '104' && upCode === 'CN00Y') || upCode === 'CHA50CFD') {
    return {
      symbol: 'hf_CHA50CFD',
      name: name || '富时中国A50期指',
      market: 'FUT',
      type_label: '期指',
    };
  }
  if (mktNum === '103' && ['NQ00Y', 'ES00Y', 'YM00Y'].includes(upCode)) {
    const fSym = upCode === 'NQ00Y' ? 'hf_NQ' : upCode === 'ES00Y' ? 'hf_ES' : 'hf_YM';
    return { symbol: fSym, name, market: 'FUT', type_label: '期指' };
  }
  if ((mktNum === '90' || cls === 'BK') && /^BK\d{4}$/.test(upCode)) {
    const bkSym = upCode.toLowerCase();
    rememberCanonicalName(bkSym, name);
    return { symbol: bkSym, name, market: 'CN-BK', type_label: '板块' };
  }

  if (['OTCFUND', 'Option', 'NEEQ', 'XETR', 'LSE', 'KRX'].includes(cls)) return null;
  if (st.includes('期权') || st.includes('三板')) return null;
  const isCbond =
    st.includes('可转债') ||
    ((cls === 'Bond' || st.includes('债')) && /^(110|111|113|118|123|127|128)\d{3}$/.test(code));
  if (!isCbond && (cls === 'Bond' || st.includes('债券'))) return null;

  if (code === '899050') {
    return { symbol: 'bj899050', name, market: 'CN-IDX', type_label: '指数' };
  }
  if (st === '京A' || (cls === 'AStock' && /^(920|8|4)\d{5}$/.test(code))) {
    return { symbol: `bj${code}`, name, market: 'CN', type_label: '北A' };
  }
  if (mkt === '1' && /^\d{6}$/.test(code)) {
    if (cls === 'Index' || st === '指数') {
      return { symbol: `sh${code}`, name, market: 'CN-IDX', type_label: '沪指' };
    }
    if (isCbond) {
      return { symbol: `sh${code}`, name, market: 'CN', type_label: '转债' };
    }
    if (cls === 'AStock' || cls === 'Fund' || jys === '9') {
      const sym = `sh${code}`;
      const lbl = cls === 'Fund' || isCnFundSym(sym) ? 'ETF' : code.startsWith('688') ? '科创' : '沪A';
      if (isCnFundSym(sym)) rememberCanonicalName(sym, name);
      return { symbol: sym, name, market: 'CN', type_label: lbl };
    }
  }
  if (mkt === '2' && /^\d{6}$/.test(code)) {
    if (cls === 'Index' || st === '指数') {
      return { symbol: `sz${code}`, name, market: 'CN-IDX', type_label: '深指' };
    }
    if (isCbond) {
      return { symbol: `sz${code}`, name, market: 'CN', type_label: '转债' };
    }
    if (cls === 'AStock' || cls === 'Fund' || jys === '10') {
      const sym = `sz${code}`;
      const lbl = cls === 'Fund' || isCnFundSym(sym) ? 'ETF' : code.startsWith('30') ? '创业' : '深A';
      if (isCnFundSym(sym)) rememberCanonicalName(sym, name);
      return { symbol: sym, name, market: 'CN', type_label: lbl };
    }
  }
  if (cls === 'HK' || (mkt === '5' && /^\d{1,5}$/.test(code))) {
    return { symbol: `hk${code.padStart(5, '0')}`, name, market: 'HK', type_label: '港股' };
  }
  if (cls === 'UniversalIndex' && mkt === '5') {
    return { symbol: `hk${code.toUpperCase()}`, name, market: 'HK', type_label: '港指' };
  }
  if (cls === 'UsStock' || mkt === '7') {
    return { symbol: `yh_${code.toUpperCase()}`, name, market: 'US', type_label: '美股' };
  }
  return null;
}

async function searchSymbols(query) {
  const q = String(query || '').trim();
  if (!q) return [];
  const ckey = `search:${q.toLowerCase()}`;
  const cached = cacheGet(ckey, 30000);
  if (cached) return cached;

  const out = [];
  const bySym = new Map();
  const pushHit = (item, priority = 1) => {
    if (!item || !item.symbol) return;
    const prev = bySym.get(item.symbol);
    if (!prev) {
      const entry = { ...item, _prio: priority };
      bySym.set(item.symbol, entry);
      out.push(entry);
      return;
    }
    // Upgrade dummy/lower-priority direct-code stub with real exchange name & type_label
    const prevIsStub =
      prev._prio < priority ||
      prev.name === prev.symbol ||
      /^\d{5,6}$/.test(String(prev.name || ''));
    if (prevIsStub && item.name && item.name !== item.symbol) {
      prev.name = item.name;
    } else if (isCnFundSym(item.symbol) && item.name && item.name.length > String(prev.name || '').length) {
      prev.name = item.name;
    }
    if (prev._prio < priority && item.type_label) {
      prev.type_label = item.type_label;
      prev._prio = priority;
    }
  };

  const direct = normalizeSync(q);
  if (direct) {
    const catHit = GLOBAL_MACRO_CATALOG.find((c) => c.symbol === direct);
    pushHit(
      {
        symbol: direct,
        name: getCanonicalName(direct) || catHit?.name || YAHOO_NAMES[direct.replace(/^yh_/, '')] || q,
        market: catHit?.market || marketTagOf(direct),
        type_label: catHit?.type_label || inferDirectTypeLabel(direct),
      },
      catHit ? 3 : 0
    );
  }

  const qLower = q.toLowerCase();
  for (const cat of GLOBAL_MACRO_CATALOG) {
    if (
      cat.name.toLowerCase().includes(qLower) ||
      cat.keywords.some((kw) => kw.includes(qLower) || (qLower.length >= 2 && qLower.includes(kw)))
    ) {
      pushHit(
        {
          symbol: cat.symbol,
          name: cat.name,
          market: cat.market,
          type_label: cat.type_label,
        },
        3
      );
    }
  }

  await Promise.all([
    (async () => {
      try {
        const emUrl = `https://searchadapter.eastmoney.com/api/suggest/get?input=${encodeURIComponent(q)}&type=14&token=D43BF722C8E33BDC906FB84D85E326E8&count=16`;
        const json = JSON.parse(await fetchText(emUrl, { headers: EM_HEADERS, timeoutMs: 5000 }));
        for (const it of json?.QuotationCodeTable?.Data || []) {
          pushHit(mapEastmoneySuggestRow(it), 2);
        }
      } catch { /* fallback to Sina */ }
    })(),
    (async () => {
      try {
        const url = `https://suggest3.sinajs.cn/suggest/type=11,22,23,31,41&key=${encodeURIComponent(q)}`;
        const txt = await fetchText(url, { headers: SINA_HEADERS, encoding: 'gb18030', timeoutMs: 5000 });
        const m = txt.match(/="([^"]*)"/);
        if (m && m[1]) {
          for (const item of m[1].split(';')) {
            const f = item.split(',');
            if (f.length < 5) continue;
            const tp = f[1];
            const code = f[2];
            const full = f[3];
            const name = f[4];
            let sym = '';
            let lbl = '';
            if (tp === '11' || tp === '22' || tp === '23') {
              sym = /^(sh|sz|bj)\d{6}$/i.test(full) ? full.toLowerCase() : normalizeSync(code);
              lbl = tp === '11' ? (isCnFundSym(sym) ? 'ETF' : 'A股') : 'ETF';
            } else if (tp === '31') {
              sym = `hk${String(code).padStart(5, '0')}`;
              lbl = '港股';
            } else if (tp === '41') {
              sym = `yh_${String(code).toUpperCase()}`;
              lbl = '美股';
            }
            if (sym) {
              pushHit({ symbol: sym, name: name || sym, market: marketTagOf(sym), type_label: lbl }, 1);
            }
          }
        }
      } catch { /* ignore */ }
    })(),
  ]);

  if (/^[A-Za-z]{1,5}$/.test(q) && out.length === 0) {
    const usCand = `yh_${q.toUpperCase()}`;
    pushHit({ symbol: usCand, name: q.toUpperCase(), market: 'US', type_label: '美股' }, 0);
  }

  return cacheSet(
    ckey,
    out.slice(0, 16).map(({ _prio, ...rest }) => rest)
  );
}


async function resolveSymbol(rawInput) {
  const sync = normalizeSync(rawInput);
  if (sync) return sync;
  const key = String(rawInput || '').trim();
  if (!key) throw new Error('标的代码不能为空');
  if (suggestNameCache.has(key)) return suggestNameCache.get(key);
  const hits = await searchSymbols(key);
  if (!hits.length) throw new Error(`无法识别标的: ${key}`);
  suggestNameCache.set(key, hits[0].symbol);
  return hits[0].symbol;
}

function marketTagOf(sym) {
  if (/^bk\d{4}$/i.test(sym)) return 'CN-BK';
  if (sym.startsWith('sh000') || sym.startsWith('sz399') || sym.startsWith('bj899')) return 'CN-IDX';
  if (sym.startsWith('sh') || sym.startsWith('sz') || sym.startsWith('bj')) return 'CN';
  if (sym.startsWith('hk')) return 'HK';
  if (/^yh_\^(?:N225|KS11|TWII|GDAXI|FTSE|FCHI)$/i.test(sym)) return 'INTL-IDX';
  if (sym === 'yh_DX-Y.NYB' || sym.includes('=X')) return 'FX';
  if (sym.startsWith('yh_')) return 'US';
  if (sym.startsWith('nf_') || sym.startsWith('hf_')) return 'FUT';
  if (sym.startsWith('op_')) return 'OPT';
  return 'MKT';
}

function isIndexOrBoardSym(sym = '') {
  const s = String(sym || '');
  return /^(sh000|sz399|bj899|bk\d{4}|hk[A-Z]|yh_\^)/i.test(s);
}

function inferMultiplier(sym, custom = null) {
  if (Number.isFinite(custom) && custom > 0) return Number(custom);
  if (sym.startsWith('nf_')) {
    const m = sym.slice(3).match(/^[A-Z]+/i);
    if (m && FUT_MULTIPLIERS[m[0].toUpperCase()]) {
      return FUT_MULTIPLIERS[m[0].toUpperCase()];
    }
  }
  if (sym.startsWith('op_')) {
    if (/^op_(io|mo|ho)/i.test(sym)) return 100;
    if (/^op_\d{8}/i.test(sym)) return 10000;
    return 100;
  }
  return 1;
}


const GLOBAL_FUT_EM_SECIDS = {
  hf_GC: '101.GC00Y',
  hf_SI: '101.SI00Y',
  hf_HG: '101.HG00Y',
  hf_CL: '102.CL00Y',
  hf_NG: '102.NG00Y',
  hf_OIL: '112.B00Y',
  hf_CHA50CFD: '104.CN00Y',
  hf_NQ: '103.NQ00Y',
  hf_ES: '103.ES00Y',
  hf_YM: '103.YM00Y',
};

const CN_FUT_EM_SECIDS = {
  nf_IF0: '220.IFM',
  nf_IH0: '220.IHM',
  nf_IC0: '220.ICM',
  nf_IM0: '220.IMM',
  nf_SC0: '142.scm',
  nf_AU0: '113.aum',
  nf_AG0: '113.agm',
};

function isNonUsGlobalIndexSym(sym = '') {
  return /^yh_\^(?:N225|KS11|TWII|GDAXI|FTSE|FCHI)$/i.test(String(sym || ''));
}

function isUsSessionSym(sym = '') {
  const s = String(sym || '');
  if (!s.startsWith('yh_')) return false;
  if (s.includes('=X') || s.includes('=F')) return false;
  if (isNonUsGlobalIndexSym(s)) return false;
  const raw = s.slice(3).toUpperCase();
  if (raw === 'DX-Y.NYB' || raw === '^TNX' || raw.endsWith('-USD')) return false;
  return true;
}

const NY_MINUTE_FMT = new Intl.DateTimeFormat('en-CA', {
  timeZone: 'America/New_York',
  year: 'numeric',
  month: '2-digit',
  day: '2-digit',
  hour: '2-digit',
  minute: '2-digit',
  second: '2-digit',
  hour12: false,
});

const SH_DATE_FMT = new Intl.DateTimeFormat('en-CA', {
  timeZone: 'Asia/Shanghai',
  year: 'numeric',
  month: '2-digit',
  day: '2-digit',
  hour: '2-digit',
  hour12: false,
});

function formatEpochMsInNewYork(ms) {
  if (!Number.isFinite(ms)) return null;
  const parts = NY_MINUTE_FMT.formatToParts(new Date(ms));
  const get = (t) => parts.find((p) => p.type === t)?.value || '00';
  const hh = get('hour') === '24' ? '00' : get('hour');
  const ymd = `${get('year')}-${get('month')}-${get('day')}`;
  const hm = `${hh}:${get('minute')}`;
  const hms = `${hm}:${get('second')}`;
  return { dateYmd: ymd, hm, hms, fullTime: `${ymd} ${hm}` };
}

// Convert Eastmoney `Asia/Shanghai' (`+08:00', no DST) `YYYY-MM-DD HH:MM[:SS]'
// timestamps on US equities/ETFs/indices into `America/New_York' Eastern Time
// (automatically handling both EDT `-12h' and EST `-13h').
function convertShanghaiTsToNewYork(rawDt) {
  const s = String(rawDt || '').trim();
  const m = s.match(/^(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2})(?::(\d{2}))?/);
  if (!m) return s;
  const ms = Date.parse(`${m[1]}T${m[2]}:${m[3] || '00'}+08:00`);
  const ny = formatEpochMsInNewYork(ms);
  return ny ? ny.fullTime : s;
}

function convertShanghaiHmsToNewYork(rawHms, nowMs = Date.now()) {
  const s = String(rawHms || '').trim();
  const m = s.match(/^(\d{2}):(\d{2})(?::(\d{2}))?/);
  if (!m) return null;
  const tickHour = Number(m[1]);
  const shParts = SH_DATE_FMT.formatToParts(new Date(nowMs));
  const getSh = (t) => shParts.find((p) => p.type === t)?.value || '00';
  const nowHour = Number(getSh('hour')) % 24;
  let refMs = nowMs;
  if (tickHour >= 21 && nowHour <= 5) refMs -= 86400000;
  else if (tickHour <= 5 && nowHour >= 21) refMs += 86400000;
  const adjParts = SH_DATE_FMT.formatToParts(new Date(refMs));
  const getAdj = (t) => adjParts.find((p) => p.type === t)?.value || '00';
  const shYmd = `${getAdj('year')}-${getAdj('month')}-${getAdj('day')}`;
  const ms = Date.parse(`${shYmd}T${m[1]}:${m[2]}:${m[3] || '00'}+08:00`);
  return formatEpochMsInNewYork(ms);
}

async function resolveEmSecid(sym) {
  if (!sym) return null;
  if (emSecidCache.has(sym)) return emSecidCache.get(sym);
  let secid = null;
  if (/^bk\d{4}$/i.test(sym)) secid = `90.${sym.toUpperCase()}`;
  else if (/^sh\d{6}$/.test(sym)) secid = `1.${sym.slice(2)}`;
  else if (/^(sz|bj)\d{6}$/.test(sym)) secid = `0.${sym.slice(2)}`;
  else if (/^hk\d{5}$/.test(sym)) secid = `116.${sym.slice(2)}`;
  else if (sym === 'hkHSTECH') secid = '124.HSTECH';
  else if (sym === 'hkHSI') secid = '100.HSI';
  else if (sym === 'hkHSCEI') secid = '100.HSCEI';
  else if (GLOBAL_FUT_EM_SECIDS[sym]) secid = GLOBAL_FUT_EM_SECIDS[sym];
  else if (CN_FUT_EM_SECIDS[sym]) secid = CN_FUT_EM_SECIDS[sym];
  else if (sym.startsWith('yh_')) {
    const raw = sym.slice(3).toUpperCase();
    if (raw === '^IXIC') secid = '100.NDX';
    else if (raw === '^GSPC') secid = '100.SPX';
    else if (raw === '^DJI') secid = '100.DJIA';
    else if (raw === '^SOX') secid = '251.SOX';
    else if (raw === '^N225') secid = '100.N225';
    else if (raw === '^KS11') secid = '100.KS11';
    else if (raw === '^TWII') secid = '100.TWII';
    else if (raw === '^GDAXI') secid = '100.GDAXI';
    else if (raw === '^FTSE') secid = '100.FTSE';
    else if (raw === '^FCHI') secid = '100.FCHI';
    else if (raw === 'DX-Y.NYB') secid = '100.UDI';
    else if (raw === '^TNX') secid = '171.US10Y';
    else if (raw === 'USDCNH=X') secid = '133.USDCNH';
    else if (raw === 'EURUSD=X') secid = '133.EURUSD';
    else if (raw === 'USDJPY=X') secid = '133.USDJPY';
    else if (/^[A-Z0-9.-]{1,10}$/.test(raw)) {
      const normCode = raw.replace(/-/g, '.');
      try {
        const sugUrl = `https://searchadapter.eastmoney.com/api/suggest/get?input=${encodeURIComponent(normCode)}&type=14&token=D43BF722C8E33BDC906FB84D85E326E8&count=8`;
        const sug = JSON.parse(await fetchText(sugUrl, { headers: EM_HEADERS, timeoutMs: 2600, retries: 1 }));
        const rows = sug?.QuotationCodeTable?.Data || [];
        const hit = rows.find((r) => {
          const rCode = String(r?.Code || '').toUpperCase();
          const mkt = String(r?.MktNum || '');
          return (
            (r?.Classify === 'UsStock' || ['105', '106', '107'].includes(mkt)) &&
            (rCode === normCode || rCode === raw)
          );
        });
        if (hit) {
          secid = hit.QuoteID || (hit.MktNum && hit.Code ? `${hit.MktNum}.${hit.Code}` : null);
          if (hit.Name && !getCanonicalName(sym)) {
            rememberCanonicalName(sym, String(hit.Name));
          }
        }
      } catch { /* fall back to trends2 probe below */ }
      if (!secid) {
        const probes = ['105', '106', '107'].map(async (mkt) => {
          try {
            const id = `${mkt}.${normCode}`;
            const u = `https://push2.eastmoney.com/api/qt/stock/trends2/get?secid=${encodeURIComponent(id)}&fields1=f1,f2,f3&fields2=f51,f53&ndays=1&iscr=0`;
            const d = await fetchEmJsonWithMirror(u, { timeoutMs: 2000 });
            if (d?.data && Array.isArray(d.data.trends)) return id;
          } catch { /* try next */ }
          return null;
        });
        const res = await Promise.all(probes);
        secid = res.find(Boolean) || null;
      }
    }
  }
  if (secid) emSecidCache.set(sym, secid);
  return secid;
}

function normalizePeriodCode(periodOrScale) {
  const s = String(periodOrScale ?? '1D').trim();
  const map = {
    '1': '1d', '1d': '1d', 'intraday': '1d',
    '2': '5d', '5d': '5d',
    '1m': '1m', '1min': '1m',
    '5': '5m', '5m': '5m',
    '15': '15m', '15m': '15m',
    '30': '30m', '30m': '30m',
    '60': '60m', '60m': '60m',
    '240': '1D', '1D': '1D', 'day': '1D',
    '1200': '1W', '1W': '1W', 'week': '1W',
    '7200': '1M', '1M': '1M', 'month': '1M',
    '21600': '1Q', '1Q': '1Q', 'quarter': '1Q',
    '86400': '1Y', '1Y': '1Y', 'year': '1Y', 'yearly': '1Y',
  };
  return map[s] || '1D';
}


function toTencentKlineCode(sym) {
  if (/^(sh|sz|bj)\d{6}$/.test(sym)) return sym;
  if (/^hk\d{5}$/.test(sym)) return sym;
  if (sym === 'hkHSI') return 'hkHSI';
  if (sym === 'hkHSTECH') return 'hkHSTECH';
  if (sym === 'hkHSCEI') return 'hkHSCEI';
  if (sym.startsWith('yh_')) {
    const raw = sym.slice(3).toUpperCase();
    if (raw === '^IXIC') return 'usIXIC';
    if (raw === '^GSPC') return 'usINX';
    if (raw === '^DJI') return 'usDJI';
    if (/^[A-Z]{1,6}$/.test(raw)) return `us${raw}`;
  }
  return null;
}


const TELEGRAPH_ENTITY_MAP = [
  ...Object.entries(CN_ALIASES),
  ...Object.entries(HK_ALIASES),
  ...Object.entries(US_ALIASES),
  ...Object.entries(GLOBAL_FUT_ALIASES),
  ['黄金', 'hf_GC'], ['白银', 'hf_SI'], ['比特币', 'yh_BTC-USD'],
  ['中兴通讯', 'sz000063'], ['立讯精密', 'sz002475'], ['紫金矿业', 'sh601899'],
  ['药明康德', 'sh603259'], ['迈瑞医疗', 'sz300760'], ['恒瑞医药', 'sh600276'],
  ['中国石油', 'sh601857'], ['中国石化', 'sh600028'], ['工商银行', 'sh601398'],
  ['建设银行', 'sh601939'], ['农业银行', 'sh601288'], ['中国移动', 'sh600941'],
  ['中国神华', 'sh601088'], ['长江电力', 'sh600900'], ['海光信息', 'sh688041'],
  ['中际旭创', 'sz300308'], ['新易盛', 'sz300502'], ['工业富联', 'sh601138'],
  ['北方华创', 'sz002371'], ['浪潮信息', 'sz000977'], ['阳光电源', 'sz300274'],
  ['隆基绿能', 'sh601012'], ['海康威视', 'sz002415'], ['美的集团', 'sz000333'],
  ['格力电器', 'sz000651'], ['万华化学', 'sh600309'], ['中信证券', 'sh600030'],
  ['京东', 'hk09618'], ['拼多多', 'yh_PDD'], ['百度', 'hk09888'], ['蔚来', 'hk09866'],
  ['理想汽车', 'hk02015'], ['小鹏汽车', 'hk09868'], ['快手', 'hk01024'],
  ['网易', 'hk09999'], ['携程', 'hk09961'], ['泡泡玛特', 'hk09992'],
  ['Meta', 'yh_META'], ['AMD', 'yh_AMD'], ['Intel', 'yh_INTC'], ['OpenAI', 'yh_MSFT'],
].filter(([k]) => k.length >= 2 && !['GC', 'SI', 'CL', 'OIL', 'HG', 'CAD'].includes(k))
  .sort((a, b) => b[0].length - a[0].length);

function extractMentionedEntities(text, seedEntities = []) {
  const s = String(text || '');
  const out = [];
  const seen = new Set();
  const pushEnt = (symbol, name) => {
    const sym = String(symbol || '').trim();
    if (!sym || seen.has(sym) || out.length >= 4) return;
    seen.add(sym);
    out.push({ symbol: sym, name: String(name || sym).trim() });
  };
  for (const se of seedEntities || []) {
    if (se?.symbol) pushEnt(se.symbol, se.name || se.symbol);
  }
  const codeRe = /\b((?:60|00|30)\d{4}|688\d{3}|920\d{3})\b/g;
  let m;
  while ((m = codeRe.exec(s)) !== null && out.length < 4) {
    const sym = normalizeSync(m[1]);
    if (sym) pushEnt(sym, m[1]);
  }
  const hkRe = /\b0?(\d{4,5})\.HK\b/gi;
  while ((m = hkRe.exec(s)) !== null && out.length < 4) {
    const sym = `hk${m[1].padStart(5, '0')}`;
    pushEnt(sym, `${m[1].padStart(5, '0')}.HK`);
  }
  for (const [kw, sym] of TELEGRAPH_ENTITY_MAP) {
    if (out.length >= 4) break;
    if (/^[A-Za-z0-9^._=-]+$/.test(kw)) {
      const re = new RegExp(`(?<![A-Za-z0-9])${kw.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}(?![A-Za-z0-9])`);
      if (re.test(s)) pushEnt(sym, kw);
    } else if (s.includes(kw)) {
      pushEnt(sym, kw);
    }
  }
  return out;
}

export {
  CN_ALIASES, HK_ALIASES, US_ALIASES, GLOBAL_FUT_ALIASES, CN_FUT_ALIASES,
  CFFEX_NAMES, YAHOO_NAMES, FUT_MULTIPLIERS, GLOBAL_FUT_EM_SECIDS, CN_FUT_EM_SECIDS,
  isCnFundSym, isUsSessionSym, isIndexOrBoardSym, formatEpochMsInNewYork,
  convertShanghaiTsToNewYork, convertShanghaiHmsToNewYork,
  canonicalNameCache, rememberCanonicalName, getCanonicalName, inferDirectTypeLabel,
  normalizeSync, mapEastmoneySuggestRow, searchSymbols, resolveSymbol,
  marketTagOf, inferMultiplier, resolveEmSecid, normalizePeriodCode, toTencentKlineCode,
  extractMentionedEntities,
};
