#!/usr/bin/env python3
"""Build and verify the official GNU Emacs package.el ELPA archive for Emacs GFX.

Publishes all packages registered in `workspace.json` as deterministic multi-file
`.tar` archives plus `archive-contents`, `manifest.json`, and an editorial
archive index (`index.html`) with per-package detail pages (`<pkg>/index.html`)
suitable for static hosting on GitHub Pages (`https://emacs-gfx.github.io/packages/`).
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import html
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import workspace_layout

SITE_URL = "https://emacs-gfx.github.io"
ARCHIVE_URL = f"{SITE_URL}/packages/"
FORGE_URL = "https://github.com"
ORG_SLUG = "emacs-gfx"
ORG_URL = f"{FORGE_URL}/{ORG_SLUG}"
MONOREPO_SLUG = f"{ORG_SLUG}/emacs-gfx"
MONOREPO_URL = f"{FORGE_URL}/{MONOREPO_SLUG}"
OG_META_PATH = ROOT / "site" / "src" / "data" / "og-meta.json"


def resolve_og_image_url(docs_url: str | None = None) -> str:
    base = (docs_url or SITE_URL).rstrip("/")
    url = f"{base}/og/landing.png"
    try:
        meta = json.loads(OG_META_PATH.read_text(encoding="utf-8"))
        version = str(meta.get("en") or "").strip()
        if version:
            return f"{url}?v={version}"
    except (OSError, ValueError):
        pass
    return url


OG_IMAGE_URL = resolve_og_image_url()

INLINE_FAVICON_DATA_URI = (
    "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E"
    "%3Crect width='32' height='32' rx='6' fill='%230369a1'/%3E"
    "%3Cpath d='M8 10h16v3H11v3.5h10v3H11V23h13v3H8V10z' fill='%23faf8f3'/%3E%3C/svg%3E"
)

SUMMARY_RE = re.compile(r"^;;;\s+[^\s]+\.el\s+---\s+(.+?)\s*(?:-\*-.*-\*-)?\s*$")
VERSION_RE = re.compile(r"^;;\s*Version:\s*([0-9]+(?:\.[0-9]+)*)\s*$", re.M)
URL_RE = re.compile(r"^;;\s*URL:\s*(\S+)\s*$", re.M)
KEYWORDS_RE = re.compile(r"^;;\s*Keywords:\s*(.+)$", re.M)
REQUIRES_RE = re.compile(r"^;;\s*Package-Requires:\s*(\(.+\))\s*$", re.M)
DEP_RE = re.compile(r'\(([a-z][a-z0-9-]*)\s+"([0-9]+(?:\.[0-9]+)*)"\)')
GH_REPO_RE = re.compile(r"^https://github\.com/([^/\s]+/[^/\s]+?)(?:\.git)?/?$")

SKIP_DIRS = {"target", "build", "__pycache__", "node_modules", "tests", ".git", ".jj"}
SKIP_SUFFIXES = {".elc", ".eln", ".o", ".a", ".dylib", ".so", ".dll", ".exe", ".obj", ".pdb", ".lib", ".exp"}
SKIP_NATIVE_BINS = {"egfx-browser-host", "egfx-browserd", "egfx-meshd"}
SKIP_SCRIPT_FILES = {"gpu-verify.py", "egfx-gpu-verify.el"}
NOTICE_PREFIXES = ("readme", "license", "copying", "changelog")
RUNTIME_CODE_SUFFIXES = {".el", ".mjs", ".js", ".py", ".sh"}
HOST_LEAK_RE = re.compile(
    rb"(?:~/\.pi\b|/\.pi/agent\b|\"pi-skill\"|'pi-skill'|/Users/geekinney\b|/home/geekinney\b)"
)

GROUPS = (
    ("framework", "Framework"),
    ("applications", "Applications"),
    ("games", "Games"),
    ("other", "Other"),
)
CONTAINER_TO_GROUP = {
    "packages": "framework",
    "apps": "applications",
    "games": "games",
}

MONTHS_SHORT = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")
MONTHS_LONG = (
    "January", "February", "March", "April", "May", "June",
    "July", "August", "September", "October", "November", "December",
)

def make_bootstrap_snippet(archive_url: str = ARCHIVE_URL) -> str:
    norm = archive_url.rstrip("/") + "/"
    return f"""(require 'package)
(add-to-list 'package-archives '("egfx" . "{norm}") t)
(package-initialize)
(package-refresh-contents)
(package-install 'egfx)
(call-interactively #'egfx-install)"""


BOOTSTRAP_SNIPPET = make_bootstrap_snippet(ARCHIVE_URL)

TAR_ICON = (
    '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" '
    'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
    '<path d="M12 3v12"/><path d="m7 10 5 5 5-5"/><path d="M5 21h14"/></svg>'
)

STYLE = """*, *::before, *::after { box-sizing: border-box; }
:root {
  color-scheme: light;
  --paper: #faf8f3;
  --paper-2: #f3f0e8;
  --rule: #e2ddd1;
  --rule-strong: #c9c3b5;
  --ink: #1c1a16;
  --ink-2: #45413a;
  --ink-3: #7a7468;
  --accent: #0369a1;
  --font-text: "Source Serif 4", "Iowan Old Style", "Palatino Linotype", Palatino,
    Georgia, "LXGW WenKai", "霞鹜文楷", "Songti SC", "Noto Serif SC", serif;
  --font-mono: "IBM Plex Mono", ui-monospace, SFMono-Regular, Menlo, Consolas,
    "LXGW WenKai Mono", "霞鹜文楷等宽", monospace;
}
:root[data-theme="dark"] {
  color-scheme: dark;
  --paper: #191a1c;
  --paper-2: #202225;
  --rule: #2f3135;
  --rule-strong: #43464b;
  --ink: #e3e1db;
  --ink-2: #b8b6af;
  --ink-3: #89877f;
  --accent: #5cc8ff;
}
:root[data-theme="dark"],
:root[data-theme="dark"] body {
  background-color: var(--paper);
  background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='160' height='160'%3E%3Cfilter id='n'%3E%3CfeTurbulence type='fractalNoise' baseFrequency='.9' numOctaves='2' stitchTiles='stitch'/%3E%3CfeColorMatrix type='saturate' values='0'/%3E%3C/filter%3E%3Crect width='100%25' height='100%25' filter='url(%23n)' opacity='.055'/%3E%3C/svg%3E");
  background-size: 160px 160px;
}
html { -webkit-text-size-adjust: 100%; background-color: var(--paper); }
body { margin: 0; min-height: 100vh; background-color: var(--paper); color: var(--ink);
  font-family: var(--font-text); font-size: 1rem; line-height: 1.65; }
[hidden] { display: none !important; }
a { color: var(--accent); text-decoration-thickness: 1px; text-underline-offset: 2px; }
a:hover { text-decoration-thickness: 2px; }
code { font-family: var(--font-mono); font-size: .86em; background: var(--paper-2);
  border: 1px solid var(--rule); border-radius: 2px; padding: .05em .3em; }
pre { margin: .8rem 0 0; padding: 1rem 1.1rem; border: 1px solid var(--rule);
  border-left: 3px solid var(--accent); background: var(--paper-2);
  white-space: pre-wrap; overflow-wrap: anywhere;
  font-family: var(--font-mono); font-size: .82rem; line-height: 1.7; }
pre code { background: none; border: 0; padding: 0; font: inherit; }
.wrap { width: 100%; max-width: 76rem; margin: 0 auto; padding: 0 clamp(1.1rem, 4vw, 2.5rem); }
.visually-hidden { position: absolute; width: 1px; height: 1px; margin: -1px;
  padding: 0; overflow: hidden; clip: rect(0 0 0 0); white-space: nowrap; border: 0; }
.site-header { border-bottom: 1px solid var(--rule); }
.bar { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between;
  gap: .6rem 1rem; min-height: 3.6rem; padding-block: .45rem; }
.brand { display: inline-flex; align-items: center; gap: .55rem; color: var(--ink);
  text-decoration: none; font-size: .95rem; font-weight: 600;
  letter-spacing: .14em; text-transform: uppercase; }
.brand img { display: block; border-radius: 5px; }
.bar-end { display: inline-flex; align-items: center; gap: 1.25rem; flex-wrap: wrap; }
.site-nav { display: inline-flex; align-items: center; gap: 1.15rem; flex-wrap: wrap;
  font-family: var(--font-mono); font-size: .78rem; }
.site-nav a { color: var(--ink-3); text-decoration: none; }
.site-nav a:hover, .site-nav a[aria-current="page"] { color: var(--ink); }
.site-nav a[aria-current="page"] { font-weight: 600; }
.theme { display: inline-flex; align-items: center; justify-content: center;
  width: 2rem; height: 2rem; padding: 0; border: 1px solid var(--rule);
  border-radius: 50%; background: transparent; color: var(--ink-2); cursor: pointer; }
.theme:hover { color: var(--accent); border-color: var(--accent); }
.theme svg { width: 1rem; height: 1rem; }
.theme .sun, .theme .moon { display: none; }
:root[data-theme="dark"] .theme .moon { display: block; }
:root[data-theme="light"] .theme .sun { display: block; }
.hero { padding: clamp(3rem, 7vw, 5rem) 0 1.6rem; }
.eyebrow { margin: 0 0 .9rem; font-family: var(--font-mono); font-size: .72rem;
  letter-spacing: .16em; text-transform: uppercase; color: var(--accent); }
h1 { margin: 0; font-size: clamp(2.3rem, 6vw, 3.6rem); line-height: 1.05;
  font-weight: 600; letter-spacing: -.02em; overflow-wrap: anywhere; }
h2 { margin: 0; font-size: 1.4rem; line-height: 1.25; font-weight: 600; letter-spacing: -.01em; }
.lead { margin: 1rem 0 0; max-width: 48rem; font-size: clamp(1.05rem, 2.2vw, 1.22rem);
  line-height: 1.6; color: var(--ink-2); }
.meta { display: flex; flex-wrap: wrap; align-items: baseline; gap: .55rem;
  margin: 1.4rem 0 0; font-family: var(--font-mono); font-size: .8rem; color: var(--ink-3); }
.meta strong { font-weight: 600; color: var(--ink); font-variant-numeric: tabular-nums; }
.meta .dot { color: var(--rule-strong); }
.install { padding: 1.6rem 0 0; border-top: 1px solid var(--rule); }
.install-head { display: flex; align-items: baseline; justify-content: space-between; gap: 1rem; }
.copy { padding: .25rem .6rem; border: 1px solid var(--rule-strong); border-radius: 2px;
  background: transparent; color: var(--ink-3); font-family: var(--font-mono);
  font-size: .68rem; letter-spacing: .08em; text-transform: uppercase; cursor: pointer; }
.copy:hover, .copy.done { color: var(--accent); border-color: var(--accent); }
.note { margin: .75rem 0 0; max-width: 54rem; color: var(--ink-3); font-size: .9rem; }
.filter { display: flex; align-items: center; gap: .7rem; margin: 2.6rem 0 0;
  padding: .45rem .7rem; border: 1px solid var(--rule); background: var(--paper-2); }
.filter:focus-within { border-color: var(--accent); }
.filter input { width: 100%; min-width: 0; padding: .1rem 0; border: 0; background: none;
  color: var(--ink); font-family: var(--font-mono); font-size: .82rem; outline: none; }
.filter input::placeholder { color: var(--ink-3); }
.filter kbd { padding: .05rem .35rem; border: 1px solid var(--rule-strong); border-radius: 2px;
  color: var(--ink-3); font-family: var(--font-mono); font-size: .66rem; }
.group { margin-top: 2.6rem; }
.group-head { display: flex; align-items: baseline; gap: .7rem; }
.group-head h2 { font-size: 1.5rem; }
.tag { font-family: var(--font-mono); font-size: .7rem; color: var(--ink-3); }
table { width: 100%; border-collapse: collapse; margin-top: .4rem; }
thead th { padding: .55rem .7rem .5rem; border-bottom: 1px solid var(--rule-strong);
  color: var(--ink-3); font-family: var(--font-mono); font-size: .66rem; font-weight: 500;
  letter-spacing: .11em; text-transform: uppercase; text-align: left; }
tbody td { padding: .8rem .7rem; border-bottom: 1px solid var(--rule); vertical-align: top; text-align: left; }
tbody tr:hover td { background: var(--paper-2); }
th:first-child, td:first-child { padding-left: 0; }
th:last-child, td:last-child { padding-right: 0; }
.pkg a { color: var(--ink); font-size: 1.03rem; font-weight: 600; text-decoration: none; }
.pkg a:hover { color: var(--accent); }
.summary { display: block; margin-top: .1rem; color: var(--ink-3); font-size: .86rem;
  line-height: 1.5; overflow-wrap: anywhere; }
.version { padding: .1rem .4rem; border: 1px solid var(--rule); border-radius: 2px;
  background: var(--paper-2); color: var(--ink-2); font-family: var(--font-mono);
  font-size: .74rem; white-space: nowrap; }
td.updated { color: var(--ink-3); font-family: var(--font-mono); font-size: .76rem;
  white-space: nowrap; }
td.author { color: var(--ink-3); font-family: var(--font-mono); font-size: .74rem;
  white-space: nowrap; }
td.author a { color: var(--ink-2); text-decoration-color: var(--rule-strong); }
td.author a:hover { color: var(--accent); }
td.updated time { color: var(--ink-2); font-variant-numeric: tabular-nums; }
.requires { max-width: 18rem; color: var(--ink-3); font-family: var(--font-mono);
  font-size: .72rem; line-height: 1.6; overflow-wrap: anywhere; }
.requires a { color: var(--ink-2); text-decoration-color: var(--rule-strong); }
.requires a:hover { color: var(--accent); }
th.num, td.num { text-align: right; }
td.num { color: var(--ink-2); font-family: var(--font-mono); font-size: .78rem;
  font-variant-numeric: tabular-nums; white-space: nowrap; }
th.src, td.src { width: 1%; text-align: right; white-space: nowrap; }
.tar { display: inline-flex; align-items: center; gap: .35rem; padding: .2rem .5rem;
  border: 1px solid var(--rule); border-radius: 2px; color: var(--ink-2);
  font-family: var(--font-mono); font-size: .72rem; text-decoration: none; }
.tar:hover { color: var(--accent); border-color: var(--accent); }
.tar svg { width: .85rem; height: .85rem; }
.crumbs { display: flex; align-items: center; gap: .45rem; padding: 1.8rem 0 0;
  color: var(--ink-3); font-family: var(--font-mono); font-size: .73rem; }
.crumbs a { color: var(--ink-3); text-decoration: none; }
.crumbs a:hover { color: var(--accent); }
.hero.detail { padding: 1.2rem 0; }
.details { margin-top: 2.5rem; padding-top: 1.6rem; border-top: 1px solid var(--rule); }
.title-row { display: flex; align-items: baseline; flex-wrap: wrap; gap: 1rem; }
.title-row .version { font-size: .85rem; padding: .15rem .5rem; }
.when { color: var(--ink-3); font-family: var(--font-mono); font-size: .78rem; }
.actions { display: flex; align-items: center; flex-wrap: wrap; gap: .6rem; margin-top: 1.3rem; }
.button { display: inline-flex; align-items: center; gap: .4rem; padding: .4rem .8rem;
  border: 1px solid var(--rule-strong); border-radius: 2px; color: var(--ink-2);
  font-family: var(--font-mono); font-size: .76rem; text-decoration: none; }
.button:hover { color: var(--accent); border-color: var(--accent); }
.button.primary { background: var(--ink); border-color: var(--ink); color: var(--paper); }
.button.primary:hover { background: var(--accent); border-color: var(--accent); color: var(--paper); }
.button svg { width: .9rem; height: .9rem; }
.stat { color: var(--ink-3); font-family: var(--font-mono); font-size: .76rem; }
.stat strong { color: var(--ink); font-weight: 600; font-variant-numeric: tabular-nums; }
.changes { margin-top: 2.5rem; padding-top: 1.6rem; border-top: 1px solid var(--rule); }
.changes ul { margin: .9rem 0 0; padding-left: 1.1rem; max-width: 54rem; }
.changes li { margin: .6rem 0 0; color: var(--ink-2); font-size: .95rem; line-height: 1.6; }
.changes li::marker { color: var(--accent); }
.changes .more { display: inline-block; margin-top: 1rem; font-family: var(--font-mono);
  font-size: .74rem; }
.facts { margin: .8rem 0 0; }
.facts > div { display: grid; grid-template-columns: 9.5rem minmax(0, 1fr); gap: 1rem;
  padding: .65rem 0; border-top: 1px solid var(--rule); }
.facts > div:first-child { border-top: 0; }
.facts dt { padding-top: .15rem; color: var(--ink-3); font-family: var(--font-mono);
  font-size: .66rem; letter-spacing: .1em; text-transform: uppercase; }
.facts dd { margin: 0; color: var(--ink-2); overflow-wrap: anywhere; }
.fact-note { display: block; margin-top: .25rem; color: var(--ink-3);
  font-family: var(--font-mono); font-size: .74rem; }
.site-footer { margin-top: 3.5rem; padding: 1.4rem 0 3rem; border-top: 1px solid var(--rule);
  color: var(--ink-3); font-size: .86rem; }
.site-footer p { margin: 0; max-width: 56rem; }
.site-footer p + p { margin-top: .5rem; }
@media (max-width: 720px) {
  thead { display: none; }
  tbody tr { display: grid; grid-template-columns: auto minmax(0, 1fr) auto auto;
    grid-template-areas: "pkg pkg pkg pkg" "ver auth when tar" "size size size size";
    gap: .35rem .8rem;
    align-items: center; padding: .85rem 0; border-bottom: 1px solid var(--rule); }
  tbody td { padding: 0; border-bottom: 0; }
  tbody tr:hover td { background: none; }
  td.pkg { grid-area: pkg; }
  td.version-cell { grid-area: ver; }
  td.author { grid-area: auth; font-size: .72rem; }
  td.updated { grid-area: when; font-size: .72rem; }
  td.requires { display: none; }
  td.num { grid-area: size; justify-self: start; text-align: left; font-size: .76rem; }
  td.num::before { content: attr(data-label); margin-right: .35rem; color: var(--ink-3);
    font-size: .62rem; letter-spacing: .1em; text-transform: uppercase; }
  td.src { grid-area: tar; justify-self: end; width: auto; }
  .facts > div { grid-template-columns: 1fr; gap: .1rem; }
}"""

def make_header_html(
    *,
    org_url: str = ORG_URL,
    forge_label: str = "GitHub",
    docs_url: str = "",
    standalone: bool = False,
) -> str:
    base = docs_url.rstrip("/") if standalone and docs_url else ""
    brand_href = "./" if standalone else "/"
    brand_icon = INLINE_FAVICON_DATA_URI if standalone else "/favicon.svg"
    packages_href = "./" if standalone else "/packages/"
    return f"""<header class="site-header">
<div class="wrap bar">
<a class="brand" href="{html.escape(brand_href)}"><img src="{brand_icon}" alt="" width="24" height="24"><span>EGFX</span></a>
<div class="bar-end">
<nav class="site-nav" aria-label="Site sections">
<a href="{html.escape(base)}/introduction/">Manual</a>
<a href="{html.escape(packages_href)}" aria-current="page">Packages</a>
<a href="{html.escape(base)}/native-providers/">Native ABI</a>
<a href="{html.escape(base)}/zh-cn/">中文</a>
<a href="{html.escape(org_url)}">{html.escape(forge_label)}</a>
</nav>
<button class="theme" type="button" data-theme-toggle aria-label="Toggle color theme" title="Toggle color theme">
<svg class="sun" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>
<svg class="moon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20.5 14.5A8.5 8.5 0 0 1 9.5 3.5a8.5 8.5 0 1 0 11 11Z"/></svg>
</button>
</div>
</div>
</header>"""


HEADER_HTML = make_header_html()

THEME_SCRIPT = """(() => {
  const root = document.documentElement;
  const resolveTheme = () => {
    let stored = null;
    try { stored = localStorage.getItem('starlight-theme'); } catch (error) {}
    return stored === 'light' || stored === 'dark' ? stored
      : matchMedia('(prefers-color-scheme: light)').matches ? 'light' : 'dark';
  };
  root.dataset.theme = resolveTheme();
  window.addEventListener('pageshow', () => { root.dataset.theme = resolveTheme(); });
  window.addEventListener('storage', (event) => {
    if (event.key === 'starlight-theme') root.dataset.theme = resolveTheme();
  });
  document.addEventListener('click', (event) => {
    if (!(event.target instanceof Element)) return;
    const button = event.target.closest('[data-theme-toggle]');
    if (!button) return;
    const next = root.dataset.theme === 'dark' ? 'light' : 'dark';
    root.dataset.theme = next;
    try { localStorage.setItem('starlight-theme', next); } catch (error) {}
  });
})();"""

PAGE_SCRIPT = """(() => {
  document.querySelectorAll('[data-copy]').forEach((button) => {
    button.addEventListener('click', async () => {
      const target = document.querySelector(button.dataset.copy);
      if (!target) return;
      try { await navigator.clipboard.writeText(target.textContent); }
      catch (error) {
        const range = document.createRange();
        range.selectNodeContents(target);
        const selection = getSelection();
        selection.removeAllRanges();
        selection.addRange(range);
        document.execCommand('copy');
        selection.removeAllRanges();
      }
      button.textContent = 'Copied';
      button.classList.add('done');
      setTimeout(() => { button.textContent = 'Copy'; button.classList.remove('done'); }, 1600);
    });
  });
  filterPackages();
})();

function filterPackages() {
  const box = document.querySelector('[data-filter-box]');
  const field = document.querySelector('[data-filter]');
  const empty = document.querySelector('[data-filter-empty]');
  if (!box || !field) return;
  box.hidden = false;
  const rows = Array.from(document.querySelectorAll('tr[data-search]'));
  const groups = Array.from(document.querySelectorAll('section.group'));
  const plural = (n) => n === 1 ? 'package' : 'packages';
  const apply = () => {
    const terms = field.value.toLowerCase().split(/\\s+/).filter(Boolean);
    let shown = 0;
    for (const row of rows) {
      row.hidden = !terms.every((term) => row.dataset.search.includes(term));
      if (!row.hidden) shown += 1;
    }
    for (const group of groups) {
      const tag = group.querySelector('[data-count]');
      const total = Number(tag ? tag.dataset.count : 0);
      const visible = Array.from(group.querySelectorAll('tr[data-search]')).filter((row) => !row.hidden).length;
      group.hidden = visible === 0;
      if (tag) tag.textContent = visible === total
        ? total + ' ' + plural(total)
        : visible + ' of ' + total + ' ' + plural(total);
    }
    if (empty) empty.hidden = shown > 0 || terms.length === 0;
  };
  field.addEventListener('input', apply);
  field.addEventListener('keydown', (event) => {
    if (event.key !== 'Escape') return;
    field.value = '';
    apply();
    field.blur();
  });
  document.addEventListener('keydown', (event) => {
    const active = document.activeElement;
    if (event.key !== '/' || event.metaKey || event.ctrlKey || event.altKey) return;
    if (active instanceof HTMLInputElement || active instanceof HTMLTextAreaElement) return;
    event.preventDefault();
    field.focus();
  });
}"""


def parse_iso_datetime(stamp: str) -> datetime | None:
    if not stamp:
        return None
    normalized = stamp[:-1] + "+00:00" if stamp.endswith("Z") else stamp
    try:
        return datetime.fromisoformat(normalized)
    except ValueError:
        return None


def format_short_date(stamp: str) -> str:
    dt = parse_iso_datetime(stamp)
    if not dt:
        return "—"
    return f"{dt.day} {MONTHS_SHORT[dt.month - 1]} {dt.year}"


def format_long_date(stamp: str) -> str:
    dt = parse_iso_datetime(stamp)
    if not dt:
        return ""
    return f"{dt.day} {MONTHS_LONG[dt.month - 1]} {dt.year}"


def format_iso_date(stamp: str) -> str:
    dt = parse_iso_datetime(stamp)
    return dt.strftime("%Y-%m-%d") if dt else ""


def format_size_kb(size_bytes: int) -> str:
    kb = max(1, round(size_bytes / 1024))
    return f"{kb:,} KB"


def pluralize(count: int, singular: str, plural: str | None = None) -> str:
    word = singular if count == 1 else (plural or f"{singular}s")
    return f"{count} {word}"


def package_group(pkg_dir: Path) -> str:
    try:
        top = pkg_dir.resolve().relative_to(ROOT).parts[0]
    except (ValueError, IndexError):
        return "other"
    return CONTAINER_TO_GROUP.get(top, "other")


def repo_slug_from_url(url: str) -> str:
    match = GH_REPO_RE.match(url.strip())
    return match.group(1) if match else MONOREPO_SLUG


def git_last_change(pkg_dir: Path, shipped_relpaths: list[str]) -> tuple[str, str]:
    """Return (commit_sha, committer_iso_date) of newest commit touching shipped files."""
    repo_paths: list[str] = []
    for rel in shipped_relpaths:
        candidate = pkg_dir / rel
        if candidate.is_file():
            try:
                repo_paths.append(candidate.resolve().relative_to(ROOT).as_posix())
            except ValueError:
                pass
    if not repo_paths:
        try:
            repo_paths = [pkg_dir.resolve().relative_to(ROOT).as_posix()]
        except ValueError:
            return "", ""
    try:
        proc = subprocess.run(
            ["git", "--no-pager", "-C", str(ROOT), "log", "-n", "1", "--format=%H%x00%cI", "--", *repo_paths],
            capture_output=True,
            text=True,
            timeout=15,
            env=dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_PAGER="cat"),
        )
    except (OSError, subprocess.SubprocessError):
        return "", ""
    if proc.returncode != 0 or "\x00" not in proc.stdout:
        return "", ""
    commit, stamp = proc.stdout.strip().split("\x00", 1)
    return commit.strip(), stamp.strip()


def load_native_modules(pkg_dir: Path) -> list[dict]:
    manifest_path = pkg_dir / "native" / "manifest.json"
    if not manifest_path.is_file():
        return []
    try:
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    modules: list[dict] = []
    for mod in data.get("modules", []):
        if not isinstance(mod, dict) or not isinstance(mod.get("name"), str):
            continue
        platforms = mod.get("platforms")
        platform_names = sorted(platforms.keys()) if isinstance(platforms, dict) else []
        modules.append({
            "name": mod["name"],
            "version": str(mod.get("version", "")),
            "description": str(mod.get("description", "")),
            "platforms": platform_names,
        })
    return modules


def clean_markdown_inline(text: str) -> str:
    text = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", text)
    text = re.sub(r"`([^`]+)`", r"\1", text)
    text = re.sub(r"\*\*([^*]+)\*\*", r"\1", text)
    text = re.sub(r"\*([^*]+)\*", r"\1", text)
    return re.sub(r"\s+", " ", text).strip()


def truncate_text(text: str, limit: int = 190) -> str:
    if len(text) <= limit:
        return text
    cut = text[:limit].rsplit(" ", 1)[0].rstrip(" ,;:-")
    return (cut or text[:limit]).rstrip() + "…"


def extract_changelog_highlights(pkg_dir: Path, limit: int = 4) -> tuple[list[str], str]:
    changelog = pkg_dir / "CHANGELOG.md"
    if not changelog.is_file():
        return [], ""
    try:
        relpath = changelog.resolve().relative_to(ROOT).as_posix()
        lines = changelog.read_text(encoding="utf-8").splitlines()
    except (OSError, ValueError):
        return [], ""
    in_first_section = False
    entries: list[str] = []
    for line in lines:
        if line.startswith("## "):
            if in_first_section and entries:
                break
            in_first_section = True
            continue
        if not in_first_section:
            continue
        if line.startswith("- "):
            cleaned = clean_markdown_inline(line[2:])
            if cleaned:
                entries.append(truncate_text(cleaned))
            if len(entries) >= limit:
                break
    return entries, relpath


def parse_metadata(pkg_dir: Path, name: str, ws_packages: dict) -> dict:
    entry = pkg_dir / f"{name}.el"
    if not entry.is_file():
        raise FileNotFoundError(f"Missing package entry file: {entry}")
    text = entry.read_text(encoding="utf-8")
    first_line = text.splitlines()[0] if text else ""
    m_sum = SUMMARY_RE.match(first_line)
    if not m_sum:
        raise ValueError(f"{entry}: missing standard first-line summary")
    m_ver = VERSION_RE.search(text)
    if not m_ver:
        raise ValueError(f"{entry}: missing ;; Version: header")
    summary = m_sum.group(1).strip()
    version = m_ver.group(1).strip()
    m_url = URL_RE.search(text)
    url = m_url.group(1).strip() if m_url else MONOREPO_URL
    m_kw = KEYWORDS_RE.search(text)
    keywords = [k.strip() for k in re.split(r"[,\s]+", m_kw.group(1)) if k.strip()] if m_kw else []
    m_req = REQUIRES_RE.search(text)
    reqs: list[tuple[str, str]] = []
    if m_req:
        reqs = [(m.group(1), m.group(2)) for m in DEP_RE.finditer(m_req.group(1))]
    if not reqs:
        reqs = [("emacs", "29.1")]
    ws_meta = ws_packages.get(name) if isinstance(ws_packages, dict) else None
    is_projected = (
        isinstance(ws_meta, dict)
        and (ws_meta.get("project") is True or bool(ws_meta.get("projection")))
    )
    repo = (
        ws_meta.get("repo")
        if is_projected and isinstance(ws_meta.get("repo"), str)
        else MONOREPO_SLUG
    )
    if not repo:
        repo = repo_slug_from_url(url)
    try:
        relpath = pkg_dir.resolve().relative_to(ROOT).as_posix()
    except ValueError:
        relpath = name
    return {
        "name": name,
        "version": version,
        "summary": summary,
        "requirements": reqs,
        "url": url,
        "repo": repo,
        "group": package_group(pkg_dir),
        "relpath": relpath,
        "keywords": keywords,
    }


def collect_package_files(pkg_dir: Path, name: str) -> dict[str, bytes]:
    files: dict[str, bytes] = {}
    for parent, dirs, filenames in os.walk(pkg_dir):
        rel_parent = Path(parent).relative_to(pkg_dir)
        dirs[:] = sorted(d for d in dirs if not d.startswith(".") and d not in SKIP_DIRS)
        if rel_parent == Path("."):
            # Ship runtime Elisp, assets, native sources/manifests, server/CLI/workers, and docs
            dirs[:] = [
                d
                for d in dirs
                if d in ("lisp", "assets", "native", "server", "bin", "scripts", "docs", "examples")
            ]
        for fname in sorted(filenames):
            if fname.startswith(".") or fname.endswith("-pkg.el") or fname.endswith("-autoloads.el"):
                continue
            if rel_parent == Path("native") and fname in SKIP_NATIVE_BINS:
                continue
            if rel_parent == Path("scripts") and fname in SKIP_SCRIPT_FILES:
                continue
            fpath = Path(parent) / fname
            if fpath.is_symlink() or not fpath.is_file():
                continue
            if fpath.suffix.lower() in SKIP_SUFFIXES:
                continue
            rel = PurePosixPath(fpath.relative_to(pkg_dir).as_posix())
            if len(rel.parts) == 1:
                if fname != f"{name}.el" and not fname.lower().startswith(NOTICE_PREFIXES):
                    continue
            raw_bytes = fpath.read_bytes()
            if rel.parts[0] != "docs" and fpath.suffix.lower() in RUNTIME_CODE_SUFFIXES:
                m_leak = HOST_LEAK_RE.search(raw_bytes)
                if m_leak:
                    token = m_leak.group(0).decode("utf-8", errors="replace")
                    raise ValueError(
                        f"{name}: developer host environment leak {token!r} in shipped file {rel.as_posix()}"
                    )
            files[rel.as_posix()] = raw_bytes
    if f"{name}.el" not in files:
        raise ValueError(f"{name}: entry file missing from collected sources")
    # Ensure LICENSE exists inside every tarball (fallback to monorepo GPL-3.0)
    if "LICENSE" not in files and (ROOT / "LICENSE").is_file():
        files["LICENSE"] = (ROOT / "LICENSE").read_bytes()
    return files


def is_forgejo_host(forge_url: str) -> bool:
    lowered = forge_url.lower()
    return "forgejo" in lowered or "gitea" in lowered


def forge_repo_url(forge_url: str, repo_slug: str, relpath: str = "") -> str:
    base = forge_url.rstrip("/")
    if repo_slug == MONOREPO_SLUG and relpath:
        tree_seg = "src/branch/main" if is_forgejo_host(base) else "tree/main"
        return f"{base}/{repo_slug}/{tree_seg}/{relpath}"
    return f"{base}/{repo_slug}"


def forge_blob_url(forge_url: str, repo_slug: str, ref: str, relpath: str) -> str:
    base = forge_url.rstrip("/")
    if is_forgejo_host(base):
        seg = f"src/commit/{ref}" if ref and ref != "main" else "src/branch/main"
        return f"{base}/{repo_slug}/{seg}/{relpath}"
    return f"{base}/{repo_slug}/blob/{ref}/{relpath}"


def dev_snapshot_version(base_version: str, iso_stamp: str) -> str:
    """Append monotonic UTC `.YYYYMMDD.HMS` snapshot components safe for `package-version-join`."""
    dt = parse_iso_datetime(iso_stamp)
    if dt is None:
        return base_version
    dt_utc = dt.astimezone(timezone.utc)
    ymd = int(dt_utc.strftime("%Y%m%d"))
    hms = int(dt_utc.strftime("%H%M%S"))
    return f"{base_version}.{ymd}.{hms}"


def inject_native_mirror(raw_bytes: bytes, mirror_url: str) -> bytes:
    """Prepend `<mirror_url>/<file>` to each platform's `urls` in `native/manifest.json`."""
    base = mirror_url.strip().rstrip("/")
    if not base:
        return raw_bytes
    data = json.loads(raw_bytes.decode("utf-8"))
    for mod in data.get("modules", []):
        if not isinstance(mod, dict):
            continue
        platforms = mod.get("platforms")
        if not isinstance(platforms, dict):
            continue
        for _plat, entry in platforms.items():
            if not isinstance(entry, dict):
                continue
            fname = str(entry.get("file") or "").strip()
            if not fname:
                continue
            m_url = f"{base}/{fname}"
            existing = entry.get("urls")
            urls = [
                str(u)
                for u in (existing if isinstance(existing, list) else [])
                if isinstance(u, str) and u
            ]
            entry["urls"] = [m_url] + [u for u in urls if u != m_url]
    return (json.dumps(data, indent=2) + "\n").encode("utf-8")


def build_tar(
    out_dir: Path,
    pkg_dir: Path,
    name: str,
    ws_packages: dict,
    *,
    forge_url: str = FORGE_URL,
    dev_snapshot: bool = False,
    native_mirror_url: str = "",
) -> dict:
    info = parse_metadata(pkg_dir, name, ws_packages)
    files = collect_package_files(pkg_dir, name)
    shipped_source_rels = sorted(files.keys())
    commit, updated = git_last_change(pkg_dir, shipped_source_rels)

    base_forge = forge_url.rstrip("/")
    if base_forge != FORGE_URL:
        info = dict(
            info,
            url=forge_repo_url(base_forge, info["repo"], info.get("relpath") or ""),
        )
    if dev_snapshot and updated:
        info = dict(
            info,
            base_version=info["version"],
            version=dev_snapshot_version(info["version"], updated),
        )
    if native_mirror_url and "native/manifest.json" in files:
        files["native/manifest.json"] = inject_native_mirror(
            files["native/manifest.json"], native_mirror_url
        )

    version = info["version"]
    reqs_sexp = "(" + " ".join(f'({k} "{v}")' for k, v in info["requirements"]) + ")"
    kw_sexp = "(" + " ".join(json.dumps(k) for k in info["keywords"]) + ")"
    files[f"{name}-pkg.el"] = (
        ";;; -*- lexical-binding: t; -*-\n"
        f";;; {name}-pkg.el --- Generated package metadata\n"
        f'(define-package "{name}" "{version}" {json.dumps(info["summary"], ensure_ascii=False)}\n'
        f"  '{reqs_sexp}\n"
        f'  :url {json.dumps(info["url"])}\n'
        f"  :keywords '{kw_sexp})\n"
        ";; Local Variables:\n;; no-byte-compile: t\n;; End:\n"
    ).encode("utf-8")

    tar_path = out_dir / f"{name}-{version}.tar"
    with tarfile.open(tar_path, "w", format=tarfile.PAX_FORMAT) as tf:
        for rel, data in sorted(files.items()):
            ti = tarfile.TarInfo(f"{name}-{version}/{rel}")
            ti.size = len(data)
            ti.mode = 0o755 if rel.startswith(("bin/", "scripts/")) else 0o644
            ti.mtime = 0
            ti.uid = ti.gid = 0
            tf.addfile(ti, io.BytesIO(data))
    raw = tar_path.read_bytes()
    native_modules = load_native_modules(pkg_dir)
    changelog_items, changelog_relpath = extract_changelog_highlights(pkg_dir)
    return dict(
        info,
        file=tar_path.name,
        files=len(files),
        size=len(raw),
        sha256=hashlib.sha256(raw).hexdigest(),
        commit=commit,
        updated=updated,
        native_modules=native_modules,
        _changelog_items=changelog_items,
        _changelog_relpath=changelog_relpath,
    )


def manifest_record(rec: dict) -> dict:
    return {k: v for k, v in rec.items() if not k.startswith("_")}


def render_page(
    title: str,
    body: str,
    *,
    canonical: str,
    description: str,
    header_html: str = HEADER_HTML,
    standalone: bool = False,
    og_image_url: str = OG_IMAGE_URL,
) -> str:
    safe_title = html.escape(title)
    safe_desc = html.escape(description)
    safe_canonical = html.escape(canonical)
    safe_og_img = html.escape(og_image_url)
    favicon_href = INLINE_FAVICON_DATA_URI if standalone else "/favicon.svg"
    return f"""<!doctype html>
<html lang="en" data-theme="dark">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>{safe_title}</title>
<meta name="description" content="{safe_desc}">
<link rel="canonical" href="{safe_canonical}">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Emacs GFX">
<meta property="og:title" content="{safe_title}">
<meta property="og:description" content="{safe_desc}">
<meta property="og:url" content="{safe_canonical}">
<meta property="og:image" content="{safe_og_img}">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<meta property="og:image:alt" content="{safe_title}">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="{safe_title}">
<meta name="twitter:description" content="{safe_desc}">
<meta name="twitter:image" content="{safe_og_img}">
<link rel="icon" href="{favicon_href}" type="image/svg+xml">
<style>{STYLE}</style>
<script>{THEME_SCRIPT}</script>
</head>
<body>
{header_html}
{body}
<script>{PAGE_SCRIPT}</script>
</body>
</html>
"""


def format_requirements_html(
    requirements: list[tuple[str, str]],
    known_names: set[str],
    prefix: str = "",
) -> str:
    parts: list[str] = []
    for dep, ver in requirements:
        safe_dep = html.escape(dep)
        safe_ver = html.escape(ver)
        if dep in known_names:
            parts.append(f'<a href="{prefix}{safe_dep}/">{safe_dep} {safe_ver}</a>')
        else:
            parts.append(f"{safe_dep} {safe_ver}")
    return ", ".join(parts) or "emacs"


def format_updated_cell(rec: dict) -> str:
    stamp = rec.get("updated", "")
    if not stamp:
        return '<td class="updated">—</td>'
    short_date = html.escape(format_short_date(stamp))
    long_date = html.escape(format_long_date(stamp))
    commit = rec.get("commit", "")
    title = f"Newest change to the files this package ships: {long_date}"
    if commit:
        title += f", in commit {commit[:12]}"
    return (
        f'<td class="updated">'
        f'<time datetime="{html.escape(stamp)}" title="{html.escape(title)}">{short_date}</time>'
        f"</td>"
    )


def build_search_blob(rec: dict, group_label: str) -> str:
    tokens: list[str] = [
        rec["name"],
        rec["summary"],
        group_label,
        *rec.get("keywords", []),
        *(f"{dep} {ver}" for dep, ver in rec["requirements"]),
    ]
    if rec.get("native_modules"):
        tokens.append("native")
        for mod in rec["native_modules"]:
            tokens.append(mod["name"])
    long_date = format_long_date(rec.get("updated", ""))
    if long_date:
        tokens.append(long_date)
    return " ".join(tokens).lower()


def write_package_detail_page(
    out_dir: Path,
    rec: dict,
    known_names: set[str],
    used_by: dict[str, list[str]],
    *,
    archive_url: str = ARCHIVE_URL,
    forge_url: str = FORGE_URL,
    docs_url: str = SITE_URL,
    standalone: bool = False,
    header_html: str = HEADER_HTML,
) -> None:
    name = rec["name"]
    safe_name = html.escape(name)
    version = html.escape(rec["version"])
    summary = html.escape(rec["summary"])
    tarball = html.escape(rec["file"])
    repo = rec["repo"]
    relpath = rec.get("relpath") or ""
    base_forge = forge_url.rstrip("/")
    monorepo_url = f"{base_forge}/{MONOREPO_SLUG}"
    raw_repo_url = forge_repo_url(base_forge, repo, relpath)
    repo_url = html.escape(raw_repo_url)
    safe_repo = html.escape(f"{repo}/{relpath}" if repo == MONOREPO_SLUG and relpath else repo)
    stamp = rec.get("updated", "")
    commit = rec.get("commit", "")
    size_label = format_size_kb(rec["size"])
    files_label = pluralize(rec["files"], "file")
    group_label = dict(GROUPS).get(rec.get("group", "other"), "Other")
    docs_prefix = docs_url.rstrip("/") if standalone and docs_url else ""
    bootstrap_snippet = make_bootstrap_snippet(archive_url)
    og_image_url = resolve_og_image_url(docs_url)

    when_html = ""
    if stamp:
        when_html = (
            f'<span class="when">updated '
            f'<time datetime="{html.escape(stamp)}">{html.escape(format_short_date(stamp))}</time></span>'
        )

    native_mods = rec.get("native_modules") or []
    stat_parts = [f"<strong>{rec['files']}</strong> files", f"<strong>{html.escape(size_label)}</strong>"]
    if native_mods:
        stat_parts.append("prebuilt native module")
    stat_html = ' <span class="dot" aria-hidden="true">·</span> '.join(stat_parts)

    changes_html = ""
    changelog_items = rec.get("_changelog_items") or []
    changelog_relpath = rec.get("_changelog_relpath") or ""
    if changelog_items:
        items_markup = "\n".join(f"<li>{html.escape(item)}</li>" for item in changelog_items)
        ref = commit or "main"
        changelog_url = html.escape(forge_blob_url(base_forge, MONOREPO_SLUG, ref, changelog_relpath))
        changes_html = f"""<section class="changes" aria-labelledby="changes-title">
<div class="group-head"><h2 id="changes-title">Latest changes</h2></div>
<p class="note">Newest entries in the <code>CHANGELOG.md</code> shipped with this version.</p>
<ul>
{items_markup}
</ul>
<a class="more" href="{changelog_url}">Read the full changelog</a>
</section>"""

    facts: list[str] = [f"<div><dt>Version</dt><dd><code>{version}</code></dd></div>"]
    if stamp:
        note = ""
        if commit:
            note = (
                f'<span class="fact-note">newest commit that changed the files '
                f"this package ships — {html.escape(commit[:12])}</span>"
            )
        facts.append(
            f'<div><dt>Updated</dt><dd><time datetime="{html.escape(stamp)}">'
            f"{html.escape(format_long_date(stamp))}</time>{note}</dd></div>"
        )
    facts.append(f"<div><dt>Group</dt><dd>{html.escape(group_label)}</dd></div>")

    if native_mods:
        mod_lines: list[str] = []
        for mod in native_mods:
            mod_name = html.escape(mod["name"])
            mod_ver = html.escape(mod["version"])
            plats = ", ".join(html.escape(p) for p in mod.get("platforms", []))
            line = f"<code>{mod_name}</code>"
            if mod_ver:
                line += f" (ABI v{mod_ver})"
            if plats:
                line += f'<span class="fact-note">prebuilt for {plats}</span>'
            mod_lines.append(line)
        facts.append(f"<div><dt>Native module</dt><dd>{'<br>'.join(mod_lines)}</dd></div>")

    req_html = format_requirements_html(rec["requirements"], known_names, prefix="../")
    facts.append(f"<div><dt>Requires</dt><dd>{req_html}</dd></div>")

    dependents = used_by.get(name, [])
    if dependents:
        dep_links = ", ".join(
            f'<a href="../{html.escape(dep)}/">{html.escape(dep)}</a>' for dep in sorted(dependents)
        )
        facts.append(f"<div><dt>Used by</dt><dd>{dep_links}</dd></div>")

    facts.append(f"<div><dt>Installs</dt><dd>{html.escape(files_label)}, {html.escape(size_label)} downloaded</dd></div>")
    facts.append(f'<div><dt>Repository</dt><dd><a href="{repo_url}">{safe_repo}</a></dd></div>')
    if commit:
        commit_url = html.escape(f"{monorepo_url}/commit/{commit}")
        facts.append(
            f'<div><dt>Source commit</dt><dd><a href="{commit_url}">'
            f"<code>{html.escape(commit[:12])}</code></a></dd></div>"
        )
    facts.append("<div><dt>License</dt><dd>GPL-3.0-or-later</dd></div>")
    facts.append(f"<div><dt>SHA-256</dt><dd><code>{html.escape(rec['sha256'])}</code></dd></div>")
    facts.append(
        f'<div><dt>Archive file</dt><dd><a href="../{tarball}"><code>{tarball}</code></a>'
        " — the exact bytes <code>package.el</code> installs, byte-compiled locally on install</dd></div>"
    )

    intro_href = html.escape(f"{docs_prefix}/introduction/#installation")
    if name == "egfx":
        install_note = (
            "One entry installs everything Emacs GFX provides. Evaluate this once to bootstrap "
            "<code>egfx</code> and its interactive installer, then use <code>M-x egfx-install</code> "
            "to add apps or games, or <code>M-x egfx-install-native</code> to fetch the prebuilt "
            "native GPU module with no local compiler required. Manage upgrades and removals with "
            "<code>M-x egfx-install-manage</code>. Read the "
            f'<a href="{intro_href}">installation reference</a> for the full workflow.'
        )
    else:
        native_clause = (
            " and fetches the SHA-256 verified prebuilt native dynamic module automatically"
            if native_mods else ""
        )
        install_note = (
            "One entry installs everything Emacs GFX provides. Evaluate this once to bootstrap "
            f"<code>egfx</code>, then use <code>M-x egfx-install</code> and pick <code>{safe_name}</code>. "
            f"<code>egfx-install</code> resolves every dependency{native_clause}. "
            "Upgrade or remove with <code>M-x egfx-install-manage</code> or "
            '<code>M-x list-packages</code>. Read the '
            f'<a href="{intro_href}">installation reference</a> for the full workflow.'
        )

    body = f"""<main class="wrap">
<nav class="crumbs" aria-label="Breadcrumb"><a href="../">Packages</a>
<span aria-hidden="true">/</span><span>{safe_name}</span></nav>
<section class="hero detail">
<div class="title-row"><h1>{safe_name}</h1><span class="version">{version}</span>{when_html}</div>
<p class="lead">{summary}</p>
<div class="actions">
<a class="button primary" href="../{tarball}">{TAR_ICON}<span>Download {version}</span></a>
<a class="button" href="{repo_url}">Repository</a>
<span class="stat">{stat_html}</span>
</div>
</section>
<section class="install" aria-labelledby="install-title">
<div class="install-head"><h2 id="install-title">Install</h2>
<button class="copy" type="button" data-copy="#bootstrap">Copy</button></div>
<pre id="bootstrap"><code>{html.escape(bootstrap_snippet)}</code></pre>
<p class="note">{install_note}</p>
</section>
{changes_html}
<section class="details" aria-labelledby="details-title">
<div class="group-head"><h2 id="details-title">Package details</h2></div>
<dl class="facts">
{chr(10).join(facts)}
</dl>
</section>
<footer class="site-footer">
<p>This page is generated from <a href="../manifest.json">manifest.json</a> on every release.
The archive is built from the commit above; rebuild it from that commit to compare the checksum.</p>
</footer>
</main>"""

    norm_archive = archive_url.rstrip("/") + "/"
    target = out_dir / name / "index.html"
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(
        render_page(
            f"{name} — Emacs GFX package archive",
            body,
            canonical=f"{norm_archive}{name}/",
            description=rec["summary"],
            header_html=header_html,
            standalone=standalone,
            og_image_url=og_image_url,
        ),
        encoding="utf-8",
    )


def write_archive_pages(
    out_dir: Path,
    records: list[dict],
    *,
    archive_url: str = ARCHIVE_URL,
    forge_url: str = FORGE_URL,
    docs_url: str = SITE_URL,
    standalone: bool = False,
) -> None:
    packages = sorted(records, key=lambda r: r["name"])
    known_names = {r["name"] for r in packages}
    used_by: dict[str, list[str]] = {}
    for rec in packages:
        for dep, _ in rec["requirements"]:
            if dep in known_names:
                used_by.setdefault(dep, []).append(rec["name"])

    base_forge = forge_url.rstrip("/")
    org_url = f"{base_forge}/{ORG_SLUG}"
    monorepo_url = f"{base_forge}/{MONOREPO_SLUG}"
    forge_label = "Forgejo" if is_forgejo_host(base_forge) else "GitHub"
    header_html = make_header_html(
        org_url=org_url,
        forge_label=forge_label,
        docs_url=docs_url,
        standalone=standalone,
    )
    docs_prefix = docs_url.rstrip("/") if standalone and docs_url else ""
    norm_archive = archive_url.rstrip("/") + "/"
    bootstrap_snippet = make_bootstrap_snippet(norm_archive)
    og_image_url = resolve_og_image_url(docs_url)

    latest_stamp = ""
    latest_dt: datetime | None = None
    for rec in packages:
        dt = parse_iso_datetime(rec.get("updated", ""))
        if dt and (latest_dt is None or dt > latest_dt):
            latest_dt = dt
            latest_stamp = rec["updated"]

    native_count = sum(1 for rec in packages if rec.get("native_modules"))

    sections: list[str] = []
    for group_key, group_label in GROUPS:
        selected = [r for r in packages if r.get("group", "other") == group_key]
        if not selected:
            continue
        rows: list[str] = []
        for rec in selected:
            name = html.escape(rec["name"])
            version = html.escape(rec["version"])
            summary = html.escape(rec["summary"])
            tarball = html.escape(rec["file"])
            size_label = html.escape(format_size_kb(rec["size"]))
            reqs_html = format_requirements_html(rec["requirements"], known_names)
            search_blob = html.escape(build_search_blob(rec, group_label))
            rows.append(
                f'<tr data-search="{search_blob}">'
                f'<td class="pkg"><a href="{name}/"><strong>{name}</strong></a>'
                f'<span class="summary">{summary}</span></td>'
                f'<td class="version-cell"><span class="version">{version}</span></td>'
                f'<td class="author"><a href="{html.escape(org_url)}">{ORG_SLUG}</a></td>'
                f"{format_updated_cell(rec)}"
                f'<td class="requires">{reqs_html}</td>'
                f'<td class="num" data-label="size">{size_label}</td>'
                f'<td class="src"><a class="tar" href="{tarball}" '
                f'title="Download {name} {version}">{TAR_ICON}<span>tar</span></a></td>'
                "</tr>"
            )
        sections.append(
            f'<section class="group" id="{group_key}">\n'
            f'<div class="group-head"><h2>{html.escape(group_label)}</h2>'
            f'<span class="tag" data-count="{len(selected)}">{pluralize(len(selected), "package")}</span></div>\n'
            "<table>\n"
            '<thead><tr><th scope="col">Package</th><th scope="col">Version</th>\n'
            '<th scope="col">Author</th><th scope="col">Updated</th>\n'
            '<th scope="col" class="requires">Requires</th><th scope="col" class="num">Size</th>\n'
            '<th scope="col" class="src"><span class="visually-hidden">Tarball</span></th></tr></thead>\n'
            "<tbody>\n"
            f"{chr(10).join(rows)}\n"
            "</tbody>\n"
            "</table>\n"
            "</section>"
        )

    meta_items: list[str] = [f"<span><strong>{len(packages)}</strong> packages</span>"]
    if native_count:
        meta_items.append(
            f"<span><strong>{native_count}</strong> prebuilt native "
            f"{'module' if native_count == 1 else 'modules'}</span>"
        )
    if latest_stamp:
        meta_items.append(
            f'<span>latest change <time datetime="{html.escape(format_iso_date(latest_stamp))}">'
            f"{html.escape(format_short_date(latest_stamp))}</time></span>"
        )
    meta_items.append("<span>Emacs 29.1 or newer</span>")
    meta_html = '\n<span class="dot" aria-hidden="true">·</span>\n'.join(meta_items)

    intro_install_href = html.escape(f"{docs_prefix}/introduction/#installation")
    intro_href = html.escape(f"{docs_prefix}/introduction/")
    body = f"""<main class="wrap">
<section class="hero">
<p class="eyebrow">package.el archive</p>
<h1>Emacs GFX package archive</h1>
<p class="lead">One archive for all of Emacs GFX: the native GPU engine, browser application and games.
Add it once, then <code>M-x egfx-install</code> pulls each target and its prebuilt native modules.</p>
<p class="meta">{meta_html}</p>
</section>
<section class="install" aria-labelledby="install-title">
<div class="install-head"><h2 id="install-title">Install</h2>
<button class="copy" type="button" data-copy="#bootstrap">Copy</button></div>
<pre id="bootstrap"><code>{html.escape(bootstrap_snippet)}</code></pre>
<p class="note">Evaluate this once; it bootstraps <code>egfx</code> and its interactive installer.
Then run <code>M-x egfx-install</code> and pick a target — dependencies and SHA-256 verified
prebuilt native modules install automatically with no local C or Rust compiler required. Read the
<a href="{intro_install_href}">installation reference</a> or the
<a href="{intro_href}">EGFX Reference Manual</a> for the supported workflows.</p>
</section>
<div class="filter" data-filter-box hidden>
<label class="visually-hidden" for="package-filter">Filter packages</label>
<input id="package-filter" type="search" data-filter autocomplete="off" spellcheck="false"
 placeholder="Filter by name, summary or requirement">
<kbd>/</kbd>
</div>
<p class="note" data-filter-empty hidden>No package matches that filter.</p>
{chr(10).join(sections)}
<footer class="site-footer">
<p>Updated is the date of the newest commit that changed the files a package ships, so
rebuilding a release or changing something else in the repository does not move it. Every
package page states the exact commit.</p>
<p>Index <a href="archive-contents">archive-contents</a> and manifest
<a href="manifest.json">manifest.json</a> record all versions, checksums and source revisions.
All packages are licensed under GPL-3.0-or-later and built from
<a href="{html.escape(monorepo_url)}">{MONOREPO_SLUG}</a>.</p>
</footer>
</main>"""

    (out_dir / "index.html").write_text(
        render_page(
            "Emacs GFX package archive",
            body,
            canonical=norm_archive,
            description=(
                "Emacs GFX package archive: native GPU engine, WebView browser and games "
                "for GNU Emacs 29.1 and newer. One package.el entry installs everything."
            ),
            header_html=header_html,
            standalone=standalone,
            og_image_url=og_image_url,
        ),
        encoding="utf-8",
    )

    for rec in packages:
        write_package_detail_page(
            out_dir,
            rec,
            known_names,
            used_by,
            archive_url=norm_archive,
            forge_url=base_forge,
            docs_url=docs_url,
            standalone=standalone,
            header_html=header_html,
        )


def write_archive_files(
    out_dir: Path,
    records: list[dict],
    *,
    archive_url: str = ARCHIVE_URL,
    forge_url: str = FORGE_URL,
    docs_url: str = SITE_URL,
    standalone: bool = False,
) -> None:
    norm_archive = archive_url.rstrip("/") + "/"
    lines = ["(1"]
    for rec in sorted(records, key=lambda r: r["name"]):
        ver = "(" + rec["version"].replace(".", " ") + ")"
        reqs = "(" + " ".join(
            f'({k} ({v.replace(".", " ")}))' for k, v in rec["requirements"]
        ) + ")"
        extras = [f'(:url . {json.dumps(rec["url"])})']
        if rec["keywords"]:
            kw = " ".join(json.dumps(k) for k in rec["keywords"])
            extras.append(f"(:keywords {kw})")
        lines.append(
            f' ({rec["name"]} . [{ver} {reqs} '
            f'{json.dumps(rec["summary"], ensure_ascii=False)} tar ({" ".join(extras)})])'
        )
    lines.append(")")
    (out_dir / "archive-contents").write_text("\n".join(lines) + "\n", encoding="utf-8")
    (out_dir / "manifest.json").write_text(
        json.dumps(
            {
                "schema": 1,
                "archive_url": norm_archive,
                "packages": [manifest_record(r) for r in records],
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
    write_archive_pages(
        out_dir,
        records,
        archive_url=norm_archive,
        forge_url=forge_url,
        docs_url=docs_url,
        standalone=standalone,
    )


def verify_clean_install(out_dir: Path, emacs: str) -> None:
    """Install all leaf apps & games in an isolated empty-HOME emacs -Q sandbox."""
    with tempfile.TemporaryDirectory(prefix="egfx-elpa-verify-") as tmp:
        tmp_path = Path(tmp)
        clean_home = tmp_path / "home"
        clean_cache = tmp_path / "cache"
        elpa_dir = clean_home / ".emacs.d" / "elpa"
        clean_home.mkdir(parents=True, exist_ok=True)
        clean_cache.mkdir(parents=True, exist_ok=True)
        archive_uri = out_dir.resolve().as_posix().rstrip("/") + "/"
        expr = f"""
(progn
  (require 'package)
  (setq package-user-dir {json.dumps(str(elpa_dir))}
        package-archives (list (cons "egfx" {json.dumps(archive_uri)}))
        package-check-signature nil
        byte-compile-error-on-warn nil)
  (package-initialize)
  (package-refresh-contents)
  (dolist (pkg '(egaf-web egfx-browser egaf-monitor egaf-mesh egaf-ncm egaf-podcast egaf-market egaf-telegram egfx-arcade egfx-bevy))
    (package-install pkg))
  (dolist (feat '(egfx egaf egaf-web egfx-mesh egfx-audio egfx-wgpu egfx-browser egaf-monitor egaf-mesh egaf-ncm egaf-podcast egaf-market egaf-telegram egfx-game egfx-retro egfx-doom egfx-tyrian egfx-bevy egfx-arcade))
    (require feat))
  ;; Verify packaged runtime workers exist inside installed `egaf-web', `egaf-ncm', `egaf-podcast', `egaf-market' & `egaf-telegram' tarballs
  (let* ((web-lib (locate-library "egaf-web"))
         (web-dir (and web-lib (file-name-directory (file-truename web-lib))))
         (gw (and web-dir (expand-file-name "scripts/egaf-web-server.mjs" web-dir)))
         (cl (and web-dir (expand-file-name "scripts/egaf-web-client.js" web-dir)))
         (mpv (and web-dir (expand-file-name "scripts/egaf-web-mpv" web-dir))))
    (unless (and gw (file-readable-p gw) cl (file-readable-p cl) mpv (file-executable-p mpv))
      (error "Installed egaf-web tarball missing gateway/client/mpv scripts: %S" web-dir)))
  (let* ((ncm-lib (locate-library "egaf-ncm"))
         (ncm-dir (and ncm-lib (file-name-directory (file-truename ncm-lib))))
         (worker (and ncm-dir (expand-file-name "scripts/netease-worker.mjs" ncm-dir))))
    (unless (and worker (file-readable-p worker))
      (error "Installed egaf-ncm tarball missing scripts/netease-worker.mjs: %S" worker)))
  (let* ((pod-lib (locate-library "egaf-podcast"))
         (pod-dir (and pod-lib (file-name-directory (file-truename pod-lib))))
         (pod-worker (and pod-dir (expand-file-name "scripts/podcast-worker.mjs" pod-dir))))
    (unless (and pod-worker (file-readable-p pod-worker))
      (error "Installed egaf-podcast tarball missing scripts/podcast-worker.mjs: %S" pod-worker)))
  (let* ((mkt-lib (locate-library "egaf-market"))
         (mkt-dir (and mkt-lib (file-name-directory (file-truename mkt-lib))))
         (mkt-worker (and mkt-dir (expand-file-name "scripts/market-worker.mjs" mkt-dir))))
    (unless (and mkt-worker (file-readable-p mkt-worker))
      (error "Installed egaf-market tarball missing scripts/market-worker.mjs: %S" mkt-worker)))
  (let* ((tg-lib (locate-library "egaf-telegram"))
         (tg-dir (and tg-lib (file-name-directory (file-truename tg-lib))))
         (tg-worker (and tg-dir (expand-file-name "scripts/tdlib-worker.py" tg-dir))))
    (unless (and tg-worker (file-readable-p tg-worker))
      (error "Installed egaf-telegram tarball missing scripts/tdlib-worker.py: %S" tg-worker)))
  ;; Verify first-run mock mount & mode-line preservation of every EGAF app & arcade inside empty HOME
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil))
    (dolist (fn '(egaf-ncm egaf-podcast egaf-market egaf-telegram egaf-monitor egaf-mesh egfx-arcade))
      (let ((buf (funcall fn)))
        (unless (buffer-live-p buf)
          (error "First-run mount failed for %S in clean HOME" fn))
        (unless (buffer-local-value 'mode-line-format buf)
          (error "Mounted app %S cleared mode-line-format" fn))
        (when-let* ((app (and (fboundp 'egaf-buffer-app) (egaf-buffer-app buf))))
          (egaf-unmount app))
        (kill-buffer buf))))
  (princ (format "VERIFIED_ELPA_OK: %d packages installed, loaded & mounted in clean HOME\\n"
                 (length package-activated-list))))
"""
        clean_env = dict(os.environ)
        clean_env["HOME"] = str(clean_home)
        clean_env["XDG_CACHE_HOME"] = str(clean_cache)
        # Strip personal ~/.local/bin or ~/.pi paths so verification never relies on host skills
        raw_path = clean_env.get("PATH", "")
        clean_env["PATH"] = os.pathsep.join(
            p for p in raw_path.split(os.pathsep) if ".pi" not in p and ".local/bin" not in p
        )
        proc = subprocess.run(
            [emacs, "-Q", "--batch", "--eval", expr],
            capture_output=True,
            text=True,
            env=clean_env,
            timeout=180,
        )
        if proc.returncode != 0 or "VERIFIED_ELPA_OK:" not in proc.stdout:
            sys.stderr.write(proc.stdout + "\n" + proc.stderr + "\n")
            raise RuntimeError(f"Clean-room package.el install verification failed (rc={proc.returncode})")

        # Also verify the installed `scripts/netease-worker.mjs` boots and answers RPC in clean HOME
        node_bin = shutil.which("node", path=clean_env["PATH"]) or shutil.which("node")
        if node_bin:
            workers = list(elpa_dir.glob("egaf-ncm-*/scripts/netease-worker.mjs"))
            if not workers:
                raise RuntimeError("Installed elpa/egaf-ncm-*/scripts/netease-worker.mjs not found")
            wproc = subprocess.run(
                [node_bin, str(workers[0]), "--state-dir", str(clean_home / ".emacs.d" / "egaf-ncm")],
                input=json.dumps({"id": 1, "args": ["downloads-list"]}) + "\n",
                capture_output=True,
                text=True,
                env=clean_env,
                timeout=15,
            )
            if wproc.returncode != 0 or '"ok":true' not in wproc.stdout:
                raise RuntimeError(
                    f"Installed netease-worker.mjs handshake failed: rc={wproc.returncode} out={wproc.stdout!r} err={wproc.stderr!r}"
                )
            pod_workers = list(elpa_dir.glob("egaf-podcast-*/scripts/podcast-worker.mjs"))
            if not pod_workers:
                raise RuntimeError("Installed elpa/egaf-podcast-*/scripts/podcast-worker.mjs not found")
            pproc = subprocess.run(
                [node_bin, str(pod_workers[0]), "--state-dir", str(clean_home / ".emacs.d" / "egaf-podcast")],
                input=json.dumps({"id": 1, "args": ["downloads-list"]}) + "\n",
                capture_output=True,
                text=True,
                env=clean_env,
                timeout=15,
            )
            if pproc.returncode != 0 or '"ok":true' not in pproc.stdout:
                raise RuntimeError(
                    f"Installed podcast-worker.mjs handshake failed: rc={pproc.returncode} out={pproc.stdout!r} err={pproc.stderr!r}"
                )
            mkt_workers = list(elpa_dir.glob("egaf-market-*/scripts/market-worker.mjs"))
            if not mkt_workers:
                raise RuntimeError("Installed elpa/egaf-market-*/scripts/market-worker.mjs not found")
            mproc = subprocess.run(
                [node_bin, str(mkt_workers[0]), "--state-dir", str(clean_home / ".emacs.d" / "egaf-market")],
                input=json.dumps({"id": 1, "op": "ping"}) + "\n",
                capture_output=True,
                text=True,
                env=clean_env,
                timeout=15,
            )
            if mproc.returncode != 0 or '"ok":true' not in mproc.stdout:
                raise RuntimeError(
                    f"Installed market-worker.mjs handshake failed: rc={mproc.returncode} out={mproc.stdout!r} err={mproc.stderr!r}"
                )
        py_bin = shutil.which("python3", path=clean_env["PATH"]) or sys.executable
        if py_bin:
            tg_workers = list(elpa_dir.glob("egaf-telegram-*/scripts/tdlib-worker.py"))
            if not tg_workers:
                raise RuntimeError("Installed elpa/egaf-telegram-*/scripts/tdlib-worker.py not found")
            qr_out = clean_home / "tg-qr-selftest.png"
            tproc = subprocess.run(
                [
                    py_bin,
                    str(tg_workers[0]),
                    "--state-dir",
                    str(clean_home / ".emacs.d" / "egaf-telegram"),
                    "--test-qr",
                    str(qr_out),
                ],
                capture_output=True,
                text=True,
                env=clean_env,
                timeout=15,
            )
            if tproc.returncode != 0 or '"ok": true' not in tproc.stdout or not qr_out.is_file():
                raise RuntimeError(
                    f"Installed tdlib-worker.py self-test failed: rc={tproc.returncode} out={tproc.stdout!r} err={tproc.stderr!r}"
                )
        print(proc.stdout.strip())


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / "site" / "dist" / "packages")
    parser.add_argument("--emacs", default="emacs")
    parser.add_argument(
        "--archive-url",
        default=ARCHIVE_URL,
        help=f"Canonical package.el archive URL (default: {ARCHIVE_URL})",
    )
    parser.add_argument(
        "--forge-url",
        default=FORGE_URL,
        help=f"Git forge base URL for repository links (default: {FORGE_URL})",
    )
    parser.add_argument(
        "--docs-url",
        default=SITE_URL,
        help=f"Reference manual base URL when --standalone is set (default: {SITE_URL})",
    )
    parser.add_argument(
        "--standalone",
        action="store_true",
        help="Render archive HTML as a standalone endpoint without local Astro website routes",
    )
    parser.add_argument(
        "--dev-snapshot",
        action="store_true",
        help="Append monotonic UTC commit timestamp (.YYYYMMDD.HMS) to package versions for dev archives",
    )
    parser.add_argument(
        "--native-mirror-url",
        default="",
        help="Optional mirror base URL prepended to shipped native/manifest.json download lists",
    )
    parser.add_argument(
        "--verify",
        action="store_true",
        help="Run clean-room emacs -Q package-install verification",
    )
    args = parser.parse_args(argv)

    out_dir = args.out.resolve()
    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    ws = workspace_layout.load_workspace(ROOT)
    ws_packages = ws.get("packages") if isinstance(ws.get("packages"), dict) else {}
    pkg_dirs = workspace_layout.package_dirs(ROOT)
    records = [
        build_tar(
            out_dir,
            pkg_dir,
            name,
            ws_packages,
            forge_url=args.forge_url,
            dev_snapshot=args.dev_snapshot,
            native_mirror_url=args.native_mirror_url,
        )
        for name, pkg_dir in sorted(pkg_dirs.items())
    ]
    write_archive_files(
        out_dir,
        records,
        archive_url=args.archive_url,
        forge_url=args.forge_url,
        docs_url=args.docs_url,
        standalone=args.standalone,
    )
    total_kb = sum(r["size"] for r in records) // 1024
    print(f"Built ELPA archive at {out_dir} ({len(records)} packages, {total_kb} KB total)")
    for r in records:
        print(f"  {r['file']:28s} {r['size'] // 1024:4d} KB  sha256={r['sha256'][:12]}")

    if args.verify:
        verify_clean_install(out_dir, args.emacs)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
