// @ts-check
import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';

export default defineConfig({
  site: 'https://emacs-gfx.github.io',
  integrations: [
    starlight({
      title: {
        en: 'EGFX Reference Manual',
        'zh-CN': 'EGFX 参考手册',
      },
      favicon: '/favicon.svg',
      logo: {
        src: './src/assets/egfx-icon.svg',
      },
      customCss: ['./src/styles/custom.css'],
      components: {
        Head: './src/components/Head.astro',
        ThemeSelect: './src/components/ThemeSelect.astro',
        LanguageSelect: './src/components/LanguageSelect.astro',
      },
      social: [
        { icon: 'github', label: 'GitHub', href: 'https://github.com/emacs-gfx/emacs-gfx' },
        { icon: 'telegram', label: 'Telegram', href: 'https://t.me/vhkdzszh' },
      ],
      locales: {
        root: { label: 'English', lang: 'en' },
        'zh-cn': { label: '简体中文', lang: 'zh-CN' },
      },
      sidebar: [
        {
          label: 'Getting Started',
          translations: { 'zh-CN': '入门指南' },
          items: [
            { slug: 'introduction' },
            { slug: 'architecture' },
          ],
        },
        {
          label: 'Core Engine (egfx)',
          translations: { 'zh-CN': '核心引擎（egfx）' },
          items: [
            { slug: 'canvas' },
            { slug: 'scene-protocol' },
            { slug: 'native-providers' },
          ],
        },
        {
          label: 'Frameworks & Workspace',
          translations: { 'zh-CN': '应用框架与多机工作区' },
          items: [
            { slug: 'egaf' },
            { slug: 'egfx-mesh' },
          ],
        },
        {
          label: 'Applications',
          translations: { 'zh-CN': '原生应用' },
          items: [
            { slug: 'egfx-browser' },
          ],
        },
        {
          label: 'Game Ecosystem',
          translations: { 'zh-CN': '游戏生态' },
          items: [
            { slug: 'game-ecosystem' },
            { slug: 'egfx-game' },
          ],
        },
      ],
    }),
  ],
});
