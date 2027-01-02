// Single truth source for Emacs GFX Open Graph image URLs with content-hash
// cache-busting query strings (updated automatically by `npm run og`).

import ogMeta from './og-meta.json' with { type: 'json' };

const SITE_ORIGIN = 'https://emacs-gfx.github.io';

export function ogImageUrl(language) {
  const isZh = language === 'zh' || language === 'zh-CN';
  const key = isZh ? 'zh' : 'en';
  const file = isZh ? '/og/zh-cn.png' : '/og/landing.png';
  const version = ogMeta[key];
  return version ? `${SITE_ORIGIN}${file}?v=${version}` : `${SITE_ORIGIN}${file}`;
}
