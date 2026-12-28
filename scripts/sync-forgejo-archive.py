#!/usr/bin/env python3
"""Atomically deploy a built Emacs GFX ELPA archive and sync prebuilt native binaries.

Designed for the Forgejo host runner on `aliyun-hk` (and local dry-run testing):
  1. Builds a fresh release directory under `<deploy-root>/releases/<stamp>-<sha>/packages`
     via `scripts/build-elpa-archive.py` and atomically swaps `<deploy-root>/packages`
     to point at it while pruning old releases beyond `--keep-releases`.
  2. Incrementally mirrors SHA-256 verified prebuilt native binaries declared in
     `*/*/native/manifest.json` into `<deploy-root>/native/` so domestic installs
     (`https://vhkd.top/egfx/packages/` and `https://forgejo.vhkd.top/emacs-gfx/*`)
     fetch both Elisp tarballs and native modules without hitting GitHub Releases.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from typing import Dict, List, Optional, Tuple
from urllib.error import URLError
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import workspace_layout

DEFAULT_ARCHIVE_URL = "https://vhkd.top/egfx/packages/"
DEFAULT_NATIVE_MIRROR_URL = "https://vhkd.top/egfx/native/"
DEFAULT_FORGE_URL = "https://forgejo.vhkd.top"
DEFAULT_DOCS_URL = "https://emacs-gfx.github.io"


def sha256_file(path: Path) -> str:
    """Return lowercase hex SHA-256 digest of PATH."""
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def short_head_sha(root: Path) -> str:
    """Return short Git HEAD SHA for ROOT."""
    env = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_PAGER="cat")
    proc = subprocess.run(
        ["git", "--no-pager", "-C", str(root), "rev-parse", "--short", "HEAD"],
        capture_output=True,
        text=True,
        env=env,
        timeout=15,
    )
    sha = proc.stdout.strip()
    return sha if proc.returncode == 0 and sha else "unknown"


def atomic_symlink(target: str, link_path: Path) -> None:
    """Atomically point symlink LINK_PATH to relative or absolute TARGET."""
    link_path.parent.mkdir(parents=True, exist_ok=True)
    if link_path.exists() and not link_path.is_symlink():
        raise RuntimeError(f"Refusing to overwrite non-symlink directory/file: {link_path}")
    tmp_link = link_path.parent / f".{link_path.name}.tmp-{os.getpid()}"
    if tmp_link.exists() or tmp_link.is_symlink():
        tmp_link.unlink()
    os.symlink(target, str(tmp_link))
    os.replace(str(tmp_link), str(link_path))


def prune_old_releases(releases_dir: Path, keep_name: str, keep_count: int) -> List[str]:
    """Delete older release subdirectories beyond KEEP_COUNT, always preserving KEEP_NAME."""
    if not releases_dir.is_dir():
        return []
    entries = sorted(
        [p for p in releases_dir.iterdir() if p.is_dir() and not p.name.startswith(".")],
        key=lambda p: p.name,
    )
    keep = max(1, keep_count)
    to_keep = {p.name for p in entries[-keep:]}
    to_keep.add(keep_name)
    removed: List[str] = []
    for entry in entries:
        if entry.name not in to_keep:
            shutil.rmtree(entry, ignore_errors=True)
            removed.append(entry.name)
    return removed


def deploy_archive(
    root: Path,
    deploy_root: Path,
    *,
    archive_url: str,
    forge_url: str,
    docs_url: str,
    native_mirror_url: str,
    dev_snapshot: bool,
    keep_releases: int,
) -> Path:
    """Build ELPA archive into a versioned release dir and atomically flip `<deploy_root>/packages`."""
    deploy_root = deploy_root.resolve()
    releases_dir = deploy_root / "releases"
    releases_dir.mkdir(parents=True, exist_ok=True)

    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    sha = short_head_sha(root)
    rel_name = f"{stamp}-{sha}"
    rel_dir = releases_dir / rel_name
    pkg_out = rel_dir / "packages"

    cmd = [
        sys.executable,
        str(root / "scripts" / "build-elpa-archive.py"),
        "--out",
        str(pkg_out),
        "--archive-url",
        archive_url,
        "--forge-url",
        forge_url,
        "--docs-url",
        docs_url,
        "--standalone",
    ]
    if dev_snapshot:
        cmd.append("--dev-snapshot")
    if native_mirror_url:
        cmd.extend(["--native-mirror-url", native_mirror_url])

    env = dict(os.environ, GIT_PAGER="cat")
    subprocess.run(cmd, cwd=root, check=True, env=env, timeout=300)

    for required in ("archive-contents", "manifest.json", "index.html"):
        req_file = pkg_out / required
        if not req_file.is_file() or req_file.stat().st_size == 0:
            raise RuntimeError(f"Built archive missing or empty required file: {req_file}")

    rel_target = f"releases/{rel_name}/packages"
    link_path = deploy_root / "packages"
    atomic_symlink(rel_target, link_path)
    removed = prune_old_releases(releases_dir, rel_name, keep_releases)
    print(f"DEPLOYED_ARCHIVE_OK: {link_path} -> {rel_target} (pruned={len(removed)})", flush=True)
    return pkg_out


def collect_native_artifacts(root: Path) -> List[Dict[str, object]]:
    """Collect unique `(file, sha256, urls)` records across all workspace `native/manifest.json` files."""
    by_file: Dict[str, Dict[str, object]] = {}
    for _pkg_name, pkg_dir in sorted(workspace_layout.package_dirs(root).items()):
        mpath = pkg_dir / "native" / "manifest.json"
        if not mpath.is_file():
            continue
        data = json.loads(mpath.read_text(encoding="utf-8"))
        for mod in data.get("modules", []):
            if not isinstance(mod, dict):
                continue
            platforms = mod.get("platforms")
            if not isinstance(platforms, dict):
                continue
            for _plat, entry in sorted(platforms.items()):
                if not isinstance(entry, dict):
                    continue
                fname = str(entry.get("file") or "").strip()
                sha = str(entry.get("sha256") or "").strip().lower()
                raw_urls = entry.get("urls")
                urls = [
                    str(u).strip()
                    for u in (raw_urls if isinstance(raw_urls, list) else [])
                    if isinstance(u, str) and str(u).strip()
                ]
                if not fname or "/" in fname or "\\" in fname or not sha or not urls:
                    continue
                existing = by_file.get(fname)
                if existing is None:
                    by_file[fname] = {"file": fname, "sha256": sha, "urls": urls}
                elif existing["sha256"] != sha:
                    raise ValueError(
                        f"Conflicting SHA-256 for native binary {fname}: "
                        f"{existing['sha256']} vs {sha}"
                    )
    return [by_file[k] for k in sorted(by_file)]


def download_and_verify(urls: List[str], expected_sha: str, dest: Path, timeout: int = 180) -> str:
    """Download from the first working URL in URLS, verify EXPECTED_SHA, and atomically write DEST."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.parent / f".{dest.name}.part-{os.getpid()}"
    last_err = "no candidate URLs"
    for url in urls:
        try:
            if tmp.exists():
                tmp.unlink()
            if url.startswith("file://"):
                src = Path(url[7:])
                shutil.copyfile(src, tmp)
            else:
                req = Request(url, headers={"User-Agent": "emacs-gfx-native-mirror/1"})
                with urlopen(req, timeout=timeout) as resp, tmp.open("wb") as out_fh:
                    while True:
                        chunk = resp.read(1024 * 256)
                        if not chunk:
                            break
                        out_fh.write(chunk)
            actual_sha = sha256_file(tmp)
            if actual_sha != expected_sha:
                raise RuntimeError(
                    f"SHA-256 mismatch from {url}: got {actual_sha}, expected {expected_sha}"
                )
            os.chmod(str(tmp), 0o644)
            os.replace(str(tmp), str(dest))
            sidecar = dest.parent / f".{dest.name}.sha256"
            sidecar.write_text(f"{expected_sha} {dest.stat().st_size}\n", encoding="utf-8")
            return url
        except (OSError, URLError, RuntimeError) as exc:
            last_err = f"{url}: {exc}"
            if tmp.exists():
                try:
                    tmp.unlink()
                except OSError:
                    pass
    raise RuntimeError(last_err)


def cached_matches_sha(dest: Path, expected_sha: str) -> bool:
    """Return True when DEST exists on disk and matches EXPECTED_SHA."""
    if not dest.is_file():
        return False
    size = dest.stat().st_size
    if size <= 0:
        return False
    sidecar = dest.parent / f".{dest.name}.sha256"
    if sidecar.is_file():
        parts = sidecar.read_text(encoding="utf-8").strip().split()
        if len(parts) == 2 and parts[0] == expected_sha and parts[1] == str(size):
            return True
    actual = sha256_file(dest)
    if actual == expected_sha:
        sidecar.write_text(f"{expected_sha} {size}\n", encoding="utf-8")
        return True
    return False


def sync_native_mirror(
    root: Path,
    native_dir: Path,
    *,
    mirror_url: str,
    strict: bool = False,
) -> Tuple[int, int, List[str]]:
    """Incrementally mirror all prebuilt native binaries into NATIVE_DIR."""
    native_dir = native_dir.resolve()
    native_dir.mkdir(parents=True, exist_ok=True)
    mirror_prefix = mirror_url.rstrip("/") + "/" if mirror_url else ""

    items = collect_native_artifacts(root)
    cached = 0
    downloaded = 0
    warnings: List[str] = []

    for item in items:
        fname = str(item["file"])
        sha = str(item["sha256"])
        raw_urls = [
            u
            for u in item["urls"]  # type: ignore[union-attr]
            if not (mirror_prefix and str(u).startswith(mirror_prefix))
        ]
        dest = native_dir / fname
        if cached_matches_sha(dest, sha):
            cached += 1
            continue
        try:
            used_url = download_and_verify(raw_urls, sha, dest)
            downloaded += 1
            print(f"  mirrored {fname} [{sha[:12]}] <- {used_url}", flush=True)
        except Exception as exc:
            msg = f"{fname}: {exc}"
            warnings.append(msg)
            print(f"  WARN native mirror {msg}", file=sys.stderr, flush=True)

    print(
        f"NATIVE_MIRROR_SUMMARY: total={len(items)} cached={cached} "
        f"downloaded={downloaded} warnings={len(warnings)}",
        flush=True,
    )
    if strict and warnings:
        raise RuntimeError(f"{len(warnings)} native binary mirror download(s) failed")
    return cached, downloaded, warnings


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument(
        "--deploy-root",
        type=Path,
        required=True,
        help="Static deployment root (creates releases/, packages symlink, and native/)",
    )
    parser.add_argument("--archive-url", default=DEFAULT_ARCHIVE_URL)
    parser.add_argument("--native-mirror-url", default=DEFAULT_NATIVE_MIRROR_URL)
    parser.add_argument("--forge-url", default=DEFAULT_FORGE_URL)
    parser.add_argument("--docs-url", default=DEFAULT_DOCS_URL)
    parser.add_argument("--no-dev-snapshot", action="store_true")
    parser.add_argument("--skip-native", action="store_true")
    parser.add_argument("--strict-native", action="store_true")
    parser.add_argument("--keep-releases", type=int, default=3)
    args = parser.parse_args(argv)

    root = args.root.resolve()
    deploy_archive(
        root,
        args.deploy_root,
        archive_url=args.archive_url,
        forge_url=args.forge_url,
        docs_url=args.docs_url,
        native_mirror_url="" if args.skip_native else args.native_mirror_url,
        dev_snapshot=not args.no_dev_snapshot,
        keep_releases=args.keep_releases,
    )
    if not args.skip_native:
        sync_native_mirror(
            root,
            args.deploy_root / "native",
            mirror_url=args.native_mirror_url,
            strict=args.strict_native,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
