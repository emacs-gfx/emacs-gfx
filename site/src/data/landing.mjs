// Bilingual copy and catalog data for the Emacs GFX landing page.

export function landing(language) {
  if (language === 'zh') {
    return {
      lang: 'zh-CN',
      base: '/zh-cn/',
      other: { label: 'English', href: '/' },
      title: 'EGFX',
      fullName: 'Emacs Native Graphics & Container Engine',
      gloss: 'GNU Emacs 原生图形引擎与系统视图宿主',
      headline: '给原版 Emacs 装上现代原生 GPU 管线',
      tagline:
        '零 OpenGL、零外部 UI 框架依赖、不改 Emacs 二进制。用纯 Emacs Lisp 写 60 FPS GPU 矢量画布，或以零拷贝原生容器嵌入浏览器、视频与游戏引擎。',
      description:
        'Emacs GFX：面向 GNU Emacs 29.1+ 的跨平台硬件加速原生图形引擎（Metal / Direct3D 11 / Vulkan）、纯原生子视图容器与原生 GUI 应用生态。',
      github: 'https://github.com/emacs-gfx/emacs-gfx',
      org: 'https://github.com/emacs-gfx',
      theme: '切换明暗主题',
      close: '关闭预览',
      nav: {
        engine: '核心引擎',
        apps: '原生应用',
        packages: '软件源',
        abi: '扩展 ABI',
        manual: '参考手册',
        etaf: 'ETAF',
      },
      install: {
        label: '快速开始',
        href: '/zh-cn/introduction/',
      },
      contact: {
        telegram: { label: 'Telegram 频道', href: 'https://t.me/vhkdzszh' },
        group: { label: 'Telegram 群组', href: 'https://t.me/+4X48uOJC0KBkOWY1' },
        etaf: { label: 'ETAF 生态', href: 'https://etaf.top/zh-cn/' },
      },
      hero: {
        image: '/showcase/egfx-hero.webp',
        alt: 'GNU Emacs 左侧展示 packages/egfx/examples/egfx-hero-showcase.el 完整源码，右侧运行 M-x egfx-hero-showcase 以 Metal GPU 实时渲染可拖拽节点图与 60 FPS 频谱',
        width: 1920,
        height: 1200,
      },
      features: [
        {
          title: '三端现代原生 GPU',
          body: 'macOS Metal（CAMetalLayer）、Windows Direct3D 11 + DirectComposition、Linux Vulkan 1.0+ WSI（X11 / Wayland），全程零 OpenGL。',
        },
        {
          title: '静息 0% 到 60 FPS',
          body: '静态画布零定时器、零后台 CPU；需要交互或动效时自动拉起 60 FPS 补间与保留式场景增量更新，停止即回收。',
        },
        {
          title: 'Emacs 优先交互',
          body: '默认键盘留在 Emacs、子 frame 实时挖洞遮挡、操作系统管道 < 1 ms 唤醒事件，绝不破坏 mode-line、分屏与补全浮窗。',
        },
        {
          title: '开放 C / Rust ABI',
          body: '单头文件版本化 C Provider ABI v3（egfx_abi.h）串联像素直传、共享 GPU 与纯原生容器三条路径，零交叉链接接入 WebView、mpv、Libretro 与 wgpu。',
        },
      ],
      showcaseEyebrow: '旗舰包与扩展能力',
      showcaseHeading: '一套微内核，支撑画布、浏览器与原生游戏',
      showcases: [
        {
          name: 'egfx-browser',
          href: 'https://github.com/emacs-gfx/egfx-browser',
          image: '/showcase/egfx-browser.webp',
          alt: 'GNU Emacs 内实机运行原生 WKWebView 浏览器与默认单行紧凑标签栏',
          width: 1600,
          height: 1000,
          caption: '零 CEF、零像素拷贝的系统原生 WebView 浏览器（WKWebView / WebKitGTK / Edge WebView2），默认 Safari 风格单行紧凑标签、SQLite 历史、Link Hints、广告拦截与 Edit with Emacs。',
        },
        {
          name: 'EGFX ARCADE (egfx-games)',
          href: 'https://github.com/emacs-gfx/egfx-games',
          image: '/showcase/egfx-arcade.webp',
          alt: 'GNU Emacs 内实机运行 EGFX ARCADE 26 款双语精选作品 GPU 封面墙游戏库',
          width: 1600,
          height: 1000,
          caption: '26 款双语精选作品全窗口 GPU 游戏库与 60 FPS 套件（egfx-game、12 核心 Libretro、DOOM/Freedoom、OpenTyrian、Bevy 0.15 3D 与固定端口离线 WebGL2/WASM 运行器），一体式顶栏、真实时长统计与方向键优先改键。',
        },
      ],
      moreNote: 'Emacs GFX 完全独立于任何上层 UI 框架，仅需 GNU Emacs 29.1+；也作为可选原生加速层为 ',
      moreNoteLink: 'ETAF 文本应用框架',
      moreNoteTail: ' 提供硬件渲染与视频叠加能力。',
      manualTitle: '参考手册',
      manualLead: '从纯 Elisp 保留式画布、三层脏标记场景协议，到跨三端 C / Rust 原生 Provider 编写规范，覆盖日常使用与底层扩展。',
      guide: [
        { label: '简介与快速安装', href: '/zh-cn/introduction/' },
        { label: '跨平台原生渲染架构', href: '/zh-cn/architecture/' },
        { label: '纯 Elisp 交互画布（egfx-canvas）', href: '/zh-cn/canvas/' },
        { label: '高性能保留式场景协议（egfx-scene）', href: '/zh-cn/scene-protocol/' },
        { label: '原生 C / Rust Provider 开发指南', href: '/zh-cn/native-providers/' },
        { label: 'egfx-browser 原生浏览器手册', href: '/zh-cn/egfx-browser/' },
        { label: '游戏生态与 EGFX ARCADE', href: '/zh-cn/game-ecosystem/' },
        { label: '用 egfx-game 开发 60 FPS GPU 游戏', href: '/zh-cn/egfx-game/' },
      ],
    };
  }

  return {
    lang: 'en',
    base: '/',
    other: { label: '简体中文', href: '/zh-cn/' },
    title: 'EGFX',
    fullName: 'Emacs Native Graphics & Container Engine',
    gloss: '',
    headline: 'Modern native GPU graphics inside stock Emacs',
    tagline:
      'Zero OpenGL, zero UI framework lock-in, zero Emacs patches. Draw 60 FPS interactive canvases in pure Emacs Lisp or host native WebViews, video decoders, and game engines with zero pixel copies.',
    description:
      'Emacs GFX: cross-platform hardware-accelerated native graphics engine (Metal / Direct3D 11 / Vulkan), OS child-view containers, and native GUI applications for GNU Emacs 29.1+.',
    github: 'https://github.com/emacs-gfx/emacs-gfx',
    org: 'https://github.com/emacs-gfx',
    theme: 'Toggle color theme',
    close: 'Close preview',
    nav: {
      engine: 'Engine',
      apps: 'Apps',
      packages: 'Packages',
      abi: 'Native ABI',
      manual: 'Manual',
      etaf: 'ETAF',
    },
    install: {
      label: 'Get Started',
      href: '/introduction/',
    },
    contact: {
      telegram: { label: 'Telegram Channel', href: 'https://t.me/vhkdzszh' },
      group: { label: 'Telegram Group', href: 'https://t.me/+4X48uOJC0KBkOWY1' },
      etaf: { label: 'ETAF Ecosystem', href: 'https://etaf.top/' },
    },
    hero: {
      image: '/showcase/egfx-hero.webp',
      alt: 'GNU Emacs editing packages/egfx/examples/egfx-hero-showcase.el beside its live M-x egfx-hero-showcase Metal GPU architecture graph and 60 FPS spectrum canvas',
      width: 1920,
      height: 1200,
    },
    features: [
      {
        title: 'Modern Native GPUs',
        body: 'macOS Metal (CAMetalLayer), Windows Direct3D 11 + DirectComposition, and Linux Vulkan 1.0+ WSI across X11 and Wayland — with zero OpenGL.',
      },
      {
        title: '0% Idle to 60 FPS',
        body: 'Static canvases hold zero Emacs timers and burn 0% CPU. Animations and retained scene deltas scale effortlessly to 60 FPS and release immediately on idle.',
      },
      {
        title: 'Emacs-First Interaction',
        body: 'Keyboard focus stays in Emacs by default, floating child frames punch real-time occlusion holes, and OS pipes wake Lisp in under 1 ms without breaking splits or mode-lines.',
      },
      {
        title: 'Open C / Rust ABI',
        body: 'A single-header versioned C Provider ABI v3 (egfx_abi.h) connects pixel blitters, direct GPU providers, and GPU-less native containers with zero cross-library linking.',
      },
    ],
    showcaseEyebrow: 'Applications & Extensibility',
    showcaseHeading: 'One microkernel for canvases, browsers, and native games',
    showcases: [
      {
        name: 'egfx-browser',
        href: 'https://github.com/emacs-gfx/egfx-browser',
        image: '/showcase/egfx-browser.webp',
        alt: 'egfx-browser hosting live native WKWebView inside GNU Emacs with compact single-row inline tabs',
        width: 1600,
        height: 1000,
        caption: 'Cross-platform native OS WebView browser (WKWebView, WebKitGTK, Edge WebView2) with Safari-style compact inline tabs by default, SQLite history, Link Hints, ad blocking, and Edit with Emacs.',
      },
      {
        name: 'EGFX ARCADE (egfx-games)',
        href: 'https://github.com/emacs-gfx/egfx-games',
        image: '/showcase/egfx-arcade.webp',
        alt: 'EGFX ARCADE live GPU cover-wall launcher inside GNU Emacs with unified top bar and 26-title bilingual grid',
        width: 1600,
        height: 1000,
        caption: '26-title bilingual GPU cover-wall launcher and 60 FPS game suite (egfx-game, 12-core Libretro, DOOM/Freedoom, OpenTyrian, Bevy 0.15 3D, and offline-capable WebGL2/WASM runner) with playtime tracking and customizable keys.',
      },
    ],
    moreNote: 'Emacs GFX requires only stock GNU Emacs 29.1+ with zero external framework dependencies, and also serves as the optional GPU acceleration layer for ',
    moreNoteLink: 'ETAF',
    moreNoteTail: '.',
    manualTitle: 'Reference Manual',
    manualLead: 'Pure-Elisp canvas workflows, retained scene delta encoding, native browser guides, and C/Rust provider engineering contracts.',
    guide: [
      { label: 'Introduction & Installation', href: '/introduction/' },
      { label: 'Cross-Platform GPU Architecture', href: '/architecture/' },
      { label: 'Pure-Elisp Interactive Canvas (egfx-canvas)', href: '/canvas/' },
      { label: 'Retained Native Scene Protocol (egfx-scene)', href: '/scene-protocol/' },
      { label: 'Native C & Rust Provider Guide (egfx_abi.h)', href: '/native-providers/' },
      { label: 'egfx-browser User Guide', href: '/egfx-browser/' },
      { label: 'Game Ecosystem & EGFX ARCADE', href: '/game-ecosystem/' },
      { label: 'Building Games with egfx-game', href: '/egfx-game/' },
    ],
  };
}
