#!/usr/bin/env python3
"""Publish assembled prebuilt native modules to projected GitHub Releases.

Reads record metadata produced by `scripts/native-release.py build` under
`--input <merged-dir>`, groups binaries by `(repo, native-v<version>)`, and
creates or updates the corresponding GitHub Releases via `gh`.
"""
from __future__ import annotations

import argparse
from collections import defaultdict
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
_NR_SPEC = importlib.util.spec_from_file_location(
    "native_release", Path(__file__).resolve().parent / "native-release.py"
)
assert _NR_SPEC and _NR_SPEC.loader
nr = importlib.util.module_from_spec(_NR_SPEC)
_NR_SPEC.loader.exec_module(nr)


def collect_release_groups(input_dir: Path) -> dict[tuple[str, str], list[tuple[dict, Path]]]:
    rec_dir = input_dir / "records"
    if not rec_dir.is_dir():
        raise FileNotFoundError(f"Missing records directory: {rec_dir}")
    groups: dict[tuple[str, str], list[tuple[dict, Path]]] = defaultdict(list)
    for rec_file in sorted(rec_dir.glob("*.json")):
        rec = json.loads(rec_file.read_text(encoding="utf-8"))
        pkg = rec["package"]
        spec = nr.NATIVE_PACKAGES[pkg]
        repo = spec["repo"]
        tag = f"native-v{spec['version']}"
        bin_path = input_dir / rec["path"]
        if not bin_path.is_file():
            raise FileNotFoundError(f"Missing binary for {rec_file.name}: {bin_path}")
        groups[(repo, tag)].append((rec, bin_path))
    return dict(sorted(groups.items()))


def build_release_notes(repo: str, tag: str, items: list[tuple[dict, Path]]) -> str:
    pkgs = sorted({rec["package"] for rec, _ in items})
    lines = [
        f"Prebuilt native dynamic modules for `{repo}` (`{tag}`).",
        "",
        f"Packages included: {', '.join(f'`{p}`' for p in pkgs)}.",
        "Install automatically inside GNU Emacs via `M-x egfx-install-native` or `M-x egfx-install-all-native`.",
        "",
        "| File | Platform | SHA-256 |",
        "| --- | --- | --- |",
    ]
    for rec, _ in sorted(items, key=lambda x: (x[0]["package"], x[0]["platform"])):
        lines.append(f"| `{rec['file']}` | `{rec['platform']}` | `{rec['sha256']}` |")
    return "\n".join(lines) + "\n"


def gh_env_for_repo(repo: str) -> dict[str, str]:
    env = dict(os.environ)
    if repo == env.get("GITHUB_REPOSITORY") and env.get("SELF_GH_TOKEN"):
        env["GH_TOKEN"] = env["SELF_GH_TOKEN"]
    return env


def release_exists(repo: str, tag: str) -> bool:
    res = subprocess.run(
        ["gh", "release", "view", tag, "--repo", repo],
        capture_output=True,
        text=True,
        env=gh_env_for_repo(repo),
    )
    return res.returncode == 0


def publish_group(repo: str, tag: str, items: list[tuple[dict, Path]], yes: bool) -> None:
    files = [str(path) for _, path in sorted(items, key=lambda x: x[0]["file"])]
    notes = build_release_notes(repo, tag, items)
    title = f"Prebuilt Native Modules ({tag})"
    if not yes:
        print(f"[DRY-RUN] {repo} @ {tag}: {len(files)} asset(s)")
        for f in files:
            print(f"  - {Path(f).name}")
        return

    env = gh_env_for_repo(repo)
    if release_exists(repo, tag):
        print(f"Updating existing release {repo} @ {tag} ({len(files)} assets)...")
        subprocess.run(
            ["gh", "release", "upload", tag, "--repo", repo, "--clobber", *files],
            check=True,
            env=env,
        )
        subprocess.run(
            ["gh", "release", "edit", tag, "--repo", repo, "--title", title, "--notes", notes],
            check=True,
            env=env,
        )
    else:
        print(f"Creating release {repo} @ {tag} ({len(files)} assets)...")
        subprocess.run(
            ["gh", "release", "create", tag, "--repo", repo, "--title", title, "--notes", notes, *files],
            check=True,
            env=env,
        )


def fetch_release_assets(repo: str, tag: str) -> dict[str, dict]:
    res = subprocess.run(
        ["gh", "release", "view", tag, "--repo", repo, "--json", "assets"],
        capture_output=True,
        text=True,
        check=True,
        env=gh_env_for_repo(repo),
    )
    data = json.loads(res.stdout)
    out: dict[str, dict] = {}
    for asset in data.get("assets", []):
        name = asset.get("name")
        if name:
            out[name] = asset
    return out


def verify_urls(groups: dict[tuple[str, str], list[tuple[dict, Path]]]) -> None:
    for (repo, tag), items in groups.items():
        live_assets = fetch_release_assets(repo, tag)
        for rec, _ in items:
            fname = rec["file"]
            asset = live_assets.get(fname)
            if not asset:
                raise RuntimeError(f"Release asset missing on GitHub: {repo}@{tag}/{fname}")
            raw_digest = str(asset.get("digest") or "")
            if raw_digest.startswith("sha256:"):
                live_sha = raw_digest.split(":", 1)[1].lower()
                want_sha = rec["sha256"].lower()
                if live_sha != want_sha:
                    raise RuntimeError(
                        f"Release SHA-256 mismatch for {repo}@{tag}/{fname}: "
                        f"GitHub has {live_sha}, expected {want_sha}"
                    )
            url = f"https://github.com/{repo}/releases/download/{tag}/{fname}"
            res = subprocess.run(
                ["curl", "-fsSIL", "--retry", "2", "--retry-delay", "2",
                 "--connect-timeout", "15", "--max-time", "30", "-o", "/dev/null", url],
                capture_output=True,
                text=True,
            )
            if res.returncode != 0:
                raise RuntimeError(f"Release URL check failed ({res.returncode}): {url}\n{res.stderr}")
            print(f"  OK {url} [{rec['sha256'][:12]}]")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", type=Path, required=True, help="Merged CI artifact directory containing records/ and binaries")
    parser.add_argument("--yes", action="store_true", help="Actually create/upload GitHub Releases (default: dry-run)")
    parser.add_argument("--verify", action="store_true", help="Verify every published release URL returns HTTP 200")
    args = parser.parse_args()

    groups = collect_release_groups(args.input)
    if not groups:
        raise RuntimeError(f"No native release records found under {args.input}")

    for (repo, tag), items in groups.items():
        publish_group(repo, tag, items, yes=args.yes)

    if args.verify:
        print("Verifying published GitHub Release download URLs...")
        verify_urls(groups)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
