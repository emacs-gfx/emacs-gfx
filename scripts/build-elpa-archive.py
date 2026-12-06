#!/usr/bin/env python3
"""Build and verify the official GNU Emacs package.el ELPA archive for Emacs GFX.

Publishes all packages registered in `workspace.json` as deterministic multi-file
`.tar` archives plus `archive-contents`, `manifest.json`, and a human-readable
`index.html` suitable for static hosting on GitHub Pages
(`https://emacs-gfx.github.io/packages/`).
"""
from __future__ import annotations

import argparse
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

ARCHIVE_URL = "https://emacs-gfx.github.io/packages/"
SUMMARY_RE = re.compile(r"^;;;\s+[^\s]+\.el\s+---\s+(.+?)\s*(?:-\*-.*-\*-)?\s*$")
VERSION_RE = re.compile(r"^;;\s*Version:\s*([0-9]+(?:\.[0-9]+)*)\s*$", re.M)
URL_RE = re.compile(r"^;;\s*URL:\s*(\S+)\s*$", re.M)
KEYWORDS_RE = re.compile(r"^;;\s*Keywords:\s*(.+)$", re.M)
REQUIRES_RE = re.compile(r"^;;\s*Package-Requires:\s*(\(.+\))\s*$", re.M)
DEP_RE = re.compile(r'\(([a-z][a-z0-9-]*)\s+"([0-9]+(?:\.[0-9]+)*)"\)')

SKIP_DIRS = {"target", "build", "__pycache__", "node_modules", "tests", ".git", ".jj"}
SKIP_SUFFIXES = {".elc", ".eln", ".o", ".a", ".dylib", ".so", ".dll", ".obj", ".pdb", ".lib", ".exp"}
NOTICE_PREFIXES = ("readme", "license", "copying", "changelog")


def parse_metadata(pkg_dir: Path, name: str) -> dict:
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
    url = m_url.group(1).strip() if m_url else "https://github.com/emacs-gfx/emacs-gfx"
    m_kw = KEYWORDS_RE.search(text)
    keywords = [k.strip() for k in re.split(r"[,\s]+", m_kw.group(1)) if k.strip()] if m_kw else []
    m_req = REQUIRES_RE.search(text)
    reqs: list[tuple[str, str]] = []
    if m_req:
        reqs = [(m.group(1), m.group(2)) for m in DEP_RE.finditer(m_req.group(1))]
    if not reqs:
        reqs = [("emacs", "29.1")]
    return {
        "name": name,
        "version": version,
        "summary": summary,
        "requirements": reqs,
        "url": url,
        "keywords": keywords,
    }


def collect_package_files(pkg_dir: Path, name: str) -> dict[str, bytes]:
    files: dict[str, bytes] = {}
    for parent, dirs, filenames in os.walk(pkg_dir):
        rel_parent = Path(parent).relative_to(pkg_dir)
        dirs[:] = sorted(d for d in dirs if not d.startswith(".") and d not in SKIP_DIRS)
        if rel_parent == Path("."):
            # Ship runtime Elisp, assets, native sources/manifests, and docs
            dirs[:] = [d for d in dirs if d in ("lisp", "assets", "native", "docs", "examples")]
        for fname in sorted(filenames):
            if fname.startswith(".") or fname.endswith("-pkg.el") or fname.endswith("-autoloads.el"):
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
            files[rel.as_posix()] = fpath.read_bytes()
    if f"{name}.el" not in files:
        raise ValueError(f"{name}: entry file missing from collected sources")
    # Ensure LICENSE exists inside every tarball (fallback to monorepo GPL-3.0)
    if "LICENSE" not in files and (ROOT / "LICENSE").is_file():
        files["LICENSE"] = (ROOT / "LICENSE").read_bytes()
    return files


def build_tar(out_dir: Path, pkg_dir: Path, name: str) -> dict:
    info = parse_metadata(pkg_dir, name)
    version = info["version"]
    reqs_sexp = "(" + " ".join(f'({k} "{v}")' for k, v in info["requirements"]) + ")"
    kw_sexp = "(" + " ".join(json.dumps(k) for k in info["keywords"]) + ")"
    files = collect_package_files(pkg_dir, name)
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
            ti.mode = 0o644
            ti.mtime = 0
            ti.uid = ti.gid = 0
            tf.addfile(ti, io.BytesIO(data))
    raw = tar_path.read_bytes()
    return dict(
        info,
        file=tar_path.name,
        size=len(raw),
        sha256=hashlib.sha256(raw).hexdigest(),
    )


def write_archive_files(out_dir: Path, records: list[dict]) -> None:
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
        json.dumps({"schema": 1, "archive_url": ARCHIVE_URL, "packages": records}, indent=2) + "\n",
        encoding="utf-8",
    )
    write_index_html(out_dir, records)


def write_index_html(out_dir: Path, records: list[dict]) -> None:
    rows = []
    for rec in sorted(records, key=lambda r: r["name"]):
        deps = ", ".join(f"{k} &gt;= {v}" for k, v in rec["requirements"])
        kb = max(1, round(rec["size"] / 1024))
        rows.append(
            f"<tr>"
            f'<td><strong><a href="{html.escape(rec["url"])}">{html.escape(rec["name"])}</a></strong></td>'
            f'<td><code>{html.escape(rec["version"])}</code></td>'
            f"<td>{html.escape(rec['summary'])}</td>"
            f"<td><code>{deps}</code></td>"
            f'<td><a href="{html.escape(rec["file"])}">{html.escape(rec["file"])}</a> ({kb} KB)</td>'
            f"</tr>"
        )
    doc = f"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Emacs GFX Package Archive</title>
  <style>
    :root {{ color-scheme: dark; }}
    body {{
      margin: 0; padding: 40px 24px 72px;
      background: #0b0f17; color: #e2e8f0;
      font-family: "PragmataPro", "LXGW WenKai", "霞鹜文楷", "PingFang SC", -apple-system, sans-serif;
      font-size: 16px; line-height: 1.65;
    }}
    main {{ max-width: 1080px; margin: 0 auto; }}
    h1 {{ font-size: 28px; margin: 0 0 8px; color: #f8fafc; }}
    p.lead {{ color: #94a3b8; margin: 0 0 24px; }}
    a {{ color: #38bdf8; text-decoration: none; }}
    a:hover {{ text-decoration: underline; }}
    pre {{
      background: #111827; border: 1px solid #1f2937; border-radius: 10px;
      padding: 16px 20px; overflow-x: auto; font-size: 14px;
      font-family: "PragmataPro", "LXGW WenKai Mono", "霞鹜文楷等宽", ui-monospace, monospace;
    }}
    code {{ font-family: "PragmataPro", "LXGW WenKai Mono", "霞鹜文楷等宽", ui-monospace, monospace; font-size: 0.9em; }}
    table {{ width: 100%; border-collapse: collapse; margin-top: 24px; background: #101622; border: 1px solid #1e293b; border-radius: 10px; overflow: hidden; }}
    th, td {{ text-align: left; padding: 12px 14px; border-bottom: 1px solid #1b2434; vertical-align: top; }}
    th {{ background: #131c2c; color: #94a3b8; font-weight: 600; font-size: 13px; text-transform: uppercase; letter-spacing: 0.04em; }}
    tr:last-child td {{ border-bottom: none; }}
    .meta {{ margin-top: 20px; color: #64748b; font-size: 14px; }}
  </style>
</head>
<body>
  <main>
    <h1>Emacs GFX ELPA Package Archive</h1>
    <p class="lead">Official <code>package.el</code> archive for GNU Emacs 29.1+ · <a href="/">Website &amp; Manual</a> · <a href="/zh-cn/">中文手册</a> · <a href="archive-contents">archive-contents</a> · <a href="manifest.json">manifest.json</a></p>
    <pre><code>(require 'package)
(add-to-list 'package-archives '("egfx" . "{ARCHIVE_URL}") t)
(package-initialize)
(package-refresh-contents)

;; Install any package (dependencies resolve automatically):
(package-install 'egfx-browser)
(package-install 'egfx-arcade)

;; Download prebuilt native modules (no local C/Rust compiler required):
;; M-x egfx-install-native</code></pre>
    <table>
      <thead>
        <tr><th>Package</th><th>Version</th><th>Summary</th><th>Requires</th><th>Archive</th></tr>
      </thead>
      <tbody>
        {"".join(rows)}
      </tbody>
    </table>
    <p class="meta">All packages are licensed under GPL-3.0-or-later and built from <a href="https://github.com/emacs-gfx/emacs-gfx">emacs-gfx/emacs-gfx</a>.</p>
  </main>
</body>
</html>
"""
    (out_dir / "index.html").write_text(doc, encoding="utf-8")


def verify_clean_install(out_dir: Path, emacs: str) -> None:
    """Install egfx-browser, egfx-arcade, and egfx-bevy in a clean emacs -Q sandbox."""
    with tempfile.TemporaryDirectory(prefix="egfx-elpa-verify-") as tmp:
        elpa_dir = Path(tmp) / "elpa"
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
  (dolist (pkg '(egfx-browser egfx-arcade egfx-bevy))
    (package-install pkg))
  (dolist (feat '(egfx egfx-audio egfx-wgpu egfx-browser egfx-game egfx-retro egfx-doom egfx-bevy egfx-arcade))
    (require feat))
  (princ (format "VERIFIED_ELPA_OK: %d packages installed & loaded\\n"
                 (length package-activated-list))))
"""
        proc = subprocess.run(
            [emacs, "-Q", "--batch", "--eval", expr],
            capture_output=True,
            text=True,
            timeout=180,
        )
        if proc.returncode != 0 or "VERIFIED_ELPA_OK:" not in proc.stdout:
            sys.stderr.write(proc.stdout + "\n" + proc.stderr + "\n")
            raise RuntimeError(f"Clean-room package.el install verification failed (rc={proc.returncode})")
        print(proc.stdout.strip())


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / "site" / "dist" / "packages")
    parser.add_argument("--emacs", default="emacs")
    parser.add_argument("--verify", action="store_true",
                        help="Run clean-room emacs -Q package-install verification")
    args = parser.parse_args(argv)

    out_dir = args.out.resolve()
    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    pkg_dirs = workspace_layout.package_dirs(ROOT)
    records = [build_tar(out_dir, pkg_dir, name) for name, pkg_dir in sorted(pkg_dirs.items())]
    write_archive_files(out_dir, records)
    total_kb = sum(r["size"] for r in records) // 1024
    print(f"Built ELPA archive at {out_dir} ({len(records)} packages, {total_kb} KB total)")
    for r in records:
        print(f"  {r['file']:28s} {r['size'] // 1024:4d} KB  sha256={r['sha256'][:12]}")

    if args.verify:
        verify_clean_install(out_dir, args.emacs)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
