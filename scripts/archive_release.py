#!/usr/bin/env python3
"""Immutable ELPA archive drift guard, SemVer bumper, and dependency sync.

Prevents silent in-place overwrites of already-published `.tar` archives on
`https://emacs-gfx.github.io/packages/`.  Because GNU Emacs `package.el` and
`egfx-install-update` detect updates strictly by `version-list-<`, any package
whose shipped tarball bytes change relative to the live archive must bump its
`;; Version:` header before publishing.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import workspace_layout

DEFAULT_LIVE_MANIFEST = "https://emacs-gfx.github.io/packages/manifest.json"
VERSION_LINE_RE = re.compile(r"^(;;\s*Version:\s*)([0-9]+(?:\.[0-9]+)*)(\s*)$", re.M)
REQUIRES_LINE_RE = re.compile(r"^(;;\s*Package-Requires:\s*)(\(.+\))(\s*)$", re.M)
DEP_PAIR_RE = re.compile(r'\(([a-z][a-z0-9-]*)\s+"([0-9]+(?:\.[0-9]+)*)"\)')


def parse_version(ver: str) -> tuple[int, ...]:
    """Parse dot-separated numeric version string into a tuple of ints."""
    parts = str(ver).strip().split(".")
    if not parts or not all(p.isdigit() for p in parts):
        raise ValueError(f"Invalid numeric package version: {ver!r}")
    return tuple(int(p) for p in parts)


def compare_versions(left: str, right: str) -> int:
    """Compare two dot-separated numeric versions; return -1, 0, or 1."""
    a = parse_version(left)
    b = parse_version(right)
    width = max(len(a), len(b))
    a_pad = a + (0,) * (width - len(a))
    b_pad = b + (0,) * (width - len(b))
    return -1 if a_pad < b_pad else (1 if a_pad > b_pad else 0)


def bump_version(ver: str, level: str = "patch") -> str:
    """Increment dot-separated SemVer VER by LEVEL (`patch`, `minor`, `major`)."""
    parts = list(parse_version(ver))
    while len(parts) < 3:
        parts.append(0)
    if level == "major":
        parts = [parts[0] + 1, 0, 0]
    elif level == "minor":
        parts = [parts[0], parts[1] + 1, 0]
    elif level == "patch":
        parts[-1] += 1
    else:
        raise ValueError(f"Unsupported bump level: {level!r}")
    return ".".join(str(p) for p in parts)


def read_package_header(pkg_dir: Path, name: str) -> dict:
    """Read `;; Version:` and `;; Package-Requires:` from `<pkg_dir>/<name>.el`."""
    entry = pkg_dir / f"{name}.el"
    if not entry.is_file():
        raise FileNotFoundError(f"Missing package entry file: {entry}")
    text = entry.read_text(encoding="utf-8")
    m_ver = VERSION_LINE_RE.search(text)
    if not m_ver:
        raise ValueError(f"{entry}: missing `;; Version:` header")
    m_req = REQUIRES_LINE_RE.search(text)
    reqs: list[tuple[str, str]] = []
    if m_req:
        reqs = [(m.group(1), m.group(2)) for m in DEP_PAIR_RE.finditer(m_req.group(2))]
    return {
        "name": name,
        "entry": entry,
        "version": m_ver.group(2),
        "requirements": reqs,
    }


def rewrite_package_version(pkg_dir: Path, name: str, new_version: str) -> tuple[bool, str]:
    """Rewrite `;; Version:` in `<pkg_dir>/<name>.el` to NEW_VERSION."""
    parse_version(new_version)
    entry = pkg_dir / f"{name}.el"
    text = entry.read_text(encoding="utf-8")
    match = VERSION_LINE_RE.search(text)
    if not match:
        raise ValueError(f"{entry}: missing `;; Version:` header")
    old_version = match.group(2)
    if old_version == new_version:
        return False, old_version
    updated = (
        text[: match.start()]
        + f"{match.group(1)}{new_version}{match.group(3)}"
        + text[match.end() :]
    )
    entry.write_text(updated, encoding="utf-8")
    verified = read_package_header(pkg_dir, name)["version"]
    if verified != new_version:
        raise ValueError(f"{entry}: failed to verify rewritten version {new_version!r}")
    return True, old_version


def rewrite_package_requires(
    pkg_dir: Path, name: str, updates: dict[str, str]
) -> tuple[bool, list[tuple[str, str]]]:
    """Update declared minimum versions in `<pkg_dir>/<name>.el`'s Package-Requires."""
    info = read_package_header(pkg_dir, name)
    entry: Path = info["entry"]
    text = entry.read_text(encoding="utf-8")
    match = REQUIRES_LINE_RE.search(text)
    if not match:
        raise ValueError(f"{entry}: missing `;; Package-Requires:` header")
    new_pairs = [(dep, updates.get(dep, ver)) for dep, ver in info["requirements"]]
    new_sexp = "(" + " ".join(f'({dep} "{ver}")' for dep, ver in new_pairs) + ")"
    new_line = f"{match.group(1)}{new_sexp}{match.group(3)}"
    if match.group(0) == new_line:
        return False, new_pairs
    updated = text[: match.start()] + new_line + text[match.end() :]
    entry.write_text(updated, encoding="utf-8")
    verified = read_package_header(pkg_dir, name)["requirements"]
    if verified != new_pairs:
        raise ValueError(f"{entry}: rewritten Package-Requires failed validation")
    return True, new_pairs


def load_manifest(source: str | Path, timeout: int = 20) -> dict:
    """Load an ELPA `manifest.json` from a local path, directory, or HTTP(S) URL."""
    raw = str(source).strip()
    if raw.startswith(("http://", "https://")):
        url = raw if raw.endswith(".json") else raw.rstrip("/") + "/manifest.json"
        req = Request(url, headers={"User-Agent": "emacs-gfx-archive-release/1"})
        with urlopen(req, timeout=timeout) as resp:
            data = json.loads(resp.read().decode("utf-8"))
    else:
        path = Path(raw)
        if path.is_dir():
            path = path / "manifest.json"
        if not path.is_file():
            raise FileNotFoundError(f"Manifest file not found: {path}")
        data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or not isinstance(data.get("packages"), list):
        raise ValueError(f"Invalid ELPA manifest format at {source}")
    return data


def build_probe_archive(root: Path, out_dir: Path) -> dict:
    """Build a deterministic probe ELPA archive using `scripts/build-elpa-archive.py`."""
    script = root / "scripts" / "build-elpa-archive.py"
    env = dict(os.environ, GIT_PAGER="cat")
    proc = subprocess.run(
        [sys.executable, str(script), "--out", str(out_dir)],
        cwd=root,
        capture_output=True,
        text=True,
        timeout=180,
        env=env,
    )
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip()
        raise RuntimeError(f"Probe archive build failed (rc={proc.returncode}): {detail}")
    return load_manifest(out_dir / "manifest.json")


def find_stale_internal_requires(
    packages_by_name: dict[str, dict], target_names: set[str] | list[str] | None = None
) -> list[dict]:
    """Return internal workspace dependencies whose declared lower bound lags current version."""
    selected = sorted(packages_by_name if target_names is None else target_names)
    stale: list[dict] = []
    for name in selected:
        pkg = packages_by_name.get(name)
        if not pkg:
            continue
        for pair in pkg.get("requirements") or ():
            if len(pair) != 2:
                continue
            dep, declared = str(pair[0]), str(pair[1])
            if dep == "emacs" or dep not in packages_by_name:
                continue
            current = str(packages_by_name[dep]["version"])
            if compare_versions(declared, current) < 0:
                stale.append(
                    {
                        "package": name,
                        "dependency": dep,
                        "declared": declared,
                        "current": current,
                    }
                )
    return stale


def analyze_manifest_drift(local_manifest: dict, live_manifest: dict) -> dict:
    """Compare LOCAL_MANIFEST against LIVE_MANIFEST for immutable-archive compliance.

    Classifies each local package as:
    - `same`: exact tarball filename and SHA-256 already served live.
    - `new`: new package or higher version than live (safe to publish).
    - `drift`: tarball filename already exists live with different SHA-256 (must bump).
    - `downgrade`: version is lower than live version (invalid).
    """
    local_pkgs = {item["name"]: item for item in local_manifest.get("packages", ())}
    live_by_file = {item["file"]: item for item in live_manifest.get("packages", ())}
    live_by_name = {item["name"]: item for item in live_manifest.get("packages", ())}

    rows: list[dict] = []
    for name in sorted(local_pkgs):
        item = local_pkgs[name]
        ver = str(item["version"])
        fname = str(item["file"])
        sha = str(item["sha256"])
        live_same_name = live_by_name.get(name)
        live_ver = str(live_same_name["version"]) if live_same_name else None
        live_same_file = live_by_file.get(fname)

        if live_same_file is not None:
            if str(live_same_file.get("sha256", "")) == sha:
                status = "same"
            else:
                status = "drift"
        elif live_ver is not None and compare_versions(ver, live_ver) <= 0:
            status = "downgrade"
        else:
            status = "new"

        rows.append(
            {
                "name": name,
                "version": ver,
                "live_version": live_ver,
                "status": status,
                "file": fname,
                "sha256": sha,
                "live_sha256": str(live_same_file.get("sha256", "")) if live_same_file else None,
            }
        )

    drifting = [r for r in rows if r["status"] == "drift"]
    downgrades = [r for r in rows if r["status"] == "downgrade"]
    new_pkgs = [r for r in rows if r["status"] == "new"]
    same_pkgs = [r for r in rows if r["status"] == "same"]

    changed_names = {r["name"] for r in rows if r["status"] in ("new", "drift")}
    stale_requires = find_stale_internal_requires(local_pkgs, target_names=changed_names)

    return {
        "ok": not drifting and not downgrades and not stale_requires,
        "rows": rows,
        "drifting": drifting,
        "downgrades": downgrades,
        "new": new_pkgs,
        "same": same_pkgs,
        "stale_requires": stale_requires,
    }


def check_archive_drift(local_source: str | Path, live_source: str | Path) -> dict:
    """Load both manifests and return the immutable-archive drift report."""
    local_manifest = load_manifest(local_source)
    live_manifest = load_manifest(live_source)
    return analyze_manifest_drift(local_manifest, live_manifest)


def format_drift_error(report: dict, live_source: str = DEFAULT_LIVE_MANIFEST) -> str:
    """Format a human-readable error message explaining drift or stale requires."""
    lines: list[str] = []
    if report["drifting"]:
        lines.append(
            f"Immutable archive violation against {live_source}: "
            "shipped bytes changed without bumping `;; Version:`:"
        )
        for row in report["drifting"]:
            lines.append(
                f"  - {row['name']} ({row['file']}): local {row['sha256'][:12]} "
                f"!= live {(row['live_sha256'] or '')[:12]}  -> bump past {row['version']}"
            )
    if report["downgrades"]:
        lines.append(f"Version downgrade detected against {live_source}:")
        for row in report["downgrades"]:
            lines.append(
                f"  - {row['name']}: local {row['version']} <= live {row['live_version']}"
            )
    if report["stale_requires"]:
        lines.append("Stale internal Package-Requires lower bound(s) in changed package(s):")
        for item in report["stale_requires"]:
            lines.append(
                f"  - {item['package']}: ({item['dependency']} \"{item['declared']}\") "
                f"-> \"{item['current']}\""
            )
    if report["drifting"] or report["downgrades"]:
        lines.append("Fix: run `python3 scripts/archive_release.py bump --write` (or `make archive-bump`), commit, then rebuild.")
    elif report["stale_requires"]:
        lines.append("Fix: run `python3 scripts/archive_release.py sync-requires --write`, commit, then rebuild.")
    return "\n".join(lines)


def _load_local_manifest_or_probe(root: Path, archive_dir: Path | None) -> dict:
    if archive_dir is not None:
        return load_manifest(archive_dir)
    with tempfile.TemporaryDirectory(prefix="egfx-archive-probe-") as tmp:
        return build_probe_archive(root, Path(tmp) / "packages")


def cmd_drift(args: argparse.Namespace) -> int:
    local_manifest = _load_local_manifest_or_probe(args.root, args.dir)
    live_manifest = load_manifest(args.live, timeout=args.timeout)
    report = analyze_manifest_drift(local_manifest, live_manifest)

    if args.json:
        print(json.dumps(report, indent=2))
    else:
        for row in report["rows"]:
            live_ver = row["live_version"] or "—"
            print(
                f"{row['status']:9s} {row['name']:16s} local={row['version']:8s} "
                f"live={live_ver:8s} {row['file']}"
            )
        print()
        print(
            f"{len(report['rows'])} package(s): "
            f"{len(report['drifting'])} drift, "
            f"{len(report['new'])} new, "
            f"{len(report['same'])} unchanged, "
            f"{len(report['downgrades'])} downgrade, "
            f"{len(report['stale_requires'])} stale-requires"
        )
        if not report["ok"]:
            print()
            print(format_drift_error(report, str(args.live)))

    return 0 if report["ok"] else 1


def _workspace_header_map(root: Path) -> tuple[dict[str, Path], dict[str, dict]]:
    dirs = workspace_layout.package_dirs(root)
    headers = {name: read_package_header(pdir, name) for name, pdir in dirs.items()}
    return dirs, headers


def cmd_bump(args: argparse.Namespace) -> int:
    pkg_dirs, headers = _workspace_header_map(args.root)
    live_by_name: dict[str, dict] = {}
    targets: list[str] = []

    if args.package:
        unknown = sorted(set(args.package) - set(pkg_dirs))
        if unknown:
            raise ValueError(f"Unknown package(s): {', '.join(unknown)}")
        targets = sorted(dict.fromkeys(args.package))
        try:
            live_manifest = load_manifest(args.live, timeout=args.timeout)
            live_by_name = {item["name"]: item for item in live_manifest.get("packages", ())}
        except Exception:
            live_by_name = {}
    else:
        local_manifest = _load_local_manifest_or_probe(args.root, args.dir)
        live_manifest = load_manifest(args.live, timeout=args.timeout)
        live_by_name = {item["name"]: item for item in live_manifest.get("packages", ())}
        report = analyze_manifest_drift(local_manifest, live_manifest)
        targets = [r["name"] for r in report["drifting"]] + [r["name"] for r in report["downgrades"]]

    planned_bumps: list[dict] = []
    projected_versions = {name: info["version"] for name, info in headers.items()}

    for name in targets:
        cur_ver = headers[name]["version"]
        live_ver = str(live_by_name[name]["version"]) if name in live_by_name else None
        base_ver = cur_ver
        if live_ver and compare_versions(live_ver, base_ver) > 0:
            base_ver = live_ver
        next_ver = bump_version(base_ver, args.level)
        planned_bumps.append(
            {
                "package": name,
                "from": cur_ver,
                "to": next_ver,
                "live": live_ver,
            }
        )
        projected_versions[name] = next_ver

    # Determine which packages are shipping changes (bumped + already-ahead new packages)
    changed_set = set(targets)
    if live_by_name:
        for name, ver in projected_versions.items():
            live_item = live_by_name.get(name)
            if live_item is None or compare_versions(ver, str(live_item["version"])) > 0:
                changed_set.add(name)

    planned_requires: list[dict] = []
    if not args.no_sync_requires:
        projected_meta = {
            name: {"version": projected_versions[name], "requirements": info["requirements"]}
            for name, info in headers.items()
        }
        planned_requires = find_stale_internal_requires(projected_meta, target_names=changed_set)

    if args.write:
        for item in planned_bumps:
            rewrite_package_version(pkg_dirs[item["package"]], item["package"], item["to"])
        if planned_requires:
            grouped: dict[str, dict[str, str]] = {}
            for req in planned_requires:
                grouped.setdefault(req["package"], {})[req["dependency"]] = req["current"]
            for pkg, updates in sorted(grouped.items()):
                rewrite_package_requires(pkg_dirs[pkg], pkg, updates)

    payload = {
        "mode": "write" if args.write else "preview",
        "bumps": planned_bumps,
        "requires_updates": planned_requires,
    }
    if args.json:
        print(json.dumps(payload, indent=2))
    else:
        if not planned_bumps and not planned_requires:
            print("All packages are aligned with the live archive; no version bump needed.")
        else:
            verb = "Bumped" if args.write else "Would bump"
            for item in planned_bumps:
                print(f"{verb} {item['package']}: {item['from']} -> {item['to']}")
            req_verb = "Synced" if args.write else "Would sync"
            for req in planned_requires:
                print(
                    f"{req_verb} Package-Requires in {req['package']}: "
                    f"{req['dependency']} {req['declared']} -> {req['current']}"
                )
            if not args.write:
                print("\nDry-run only. Re-run with `--write` to apply.")
    return 0


def cmd_sync_requires(args: argparse.Namespace) -> int:
    if args.write and args.check:
        raise ValueError("--write and --check cannot be combined")
    pkg_dirs, headers = _workspace_header_map(args.root)
    if args.package:
        unknown = sorted(set(args.package) - set(pkg_dirs))
        if unknown:
            raise ValueError(f"Unknown package(s): {', '.join(unknown)}")
        target_names: set[str] | None = set(args.package)
    elif args.all:
        target_names = None
    else:
        local_manifest = _load_local_manifest_or_probe(args.root, args.dir)
        live_manifest = load_manifest(args.live, timeout=args.timeout)
        report = analyze_manifest_drift(local_manifest, live_manifest)
        target_names = {r["name"] for r in report["rows"] if r["status"] in ("new", "drift")}

    meta = {
        name: {"version": info["version"], "requirements": info["requirements"]}
        for name, info in headers.items()
    }
    stale = find_stale_internal_requires(meta, target_names=target_names)
    updated_pkgs: list[str] = []
    if args.write and stale:
        grouped: dict[str, dict[str, str]] = {}
        for item in stale:
            grouped.setdefault(item["package"], {})[item["dependency"]] = item["current"]
        for pkg, updates in sorted(grouped.items()):
            changed, _ = rewrite_package_requires(pkg_dirs[pkg], pkg, updates)
            if changed:
                updated_pkgs.append(pkg)

    payload = {
        "mode": "write" if args.write else ("check" if args.check else "preview"),
        "stale": stale,
        "updated_packages": updated_pkgs,
        "ok": not stale or args.write,
    }
    if args.json:
        print(json.dumps(payload, indent=2))
    elif not stale:
        print("Internal Package-Requires lower bounds are current.")
    else:
        verb = "Updated" if args.write else "Stale"
        for item in stale:
            print(
                f"{verb} {item['package']}: "
                f"({item['dependency']} \"{item['declared']}\") -> \"{item['current']}\""
            )
        if not args.write and not args.check:
            print("\nDry-run only. Re-run with `--write` to apply.")

    return 1 if (args.check and stale) else 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT, help=argparse.SUPPRESS)
    sub = parser.add_subparsers(dest="command", required=True)

    p_drift = sub.add_parser("drift", help="Check local archive against live manifest for immutable drift")
    p_drift.add_argument("--dir", type=Path, default=None, help="Built packages/ directory (probes in tempdir if omitted)")
    p_drift.add_argument("--live", default=DEFAULT_LIVE_MANIFEST, help="Live manifest URL or local path")
    p_drift.add_argument("--timeout", type=int, default=20)
    p_drift.add_argument("--json", action="store_true")
    p_drift.set_defaults(func=cmd_drift)

    p_bump = sub.add_parser("bump", help="Bump Version headers for drifting (or selected) packages")
    p_bump.add_argument("--package", action="append", default=[], help="Explicit package(s) to bump (default: all drifting)")
    p_bump.add_argument("--level", choices=("patch", "minor", "major"), default="patch")
    p_bump.add_argument("--dir", type=Path, default=None, help="Built packages/ directory (probes in tempdir if omitted)")
    p_bump.add_argument("--live", default=DEFAULT_LIVE_MANIFEST, help="Live manifest URL or local path")
    p_bump.add_argument("--timeout", type=int, default=20)
    p_bump.add_argument("--no-sync-requires", action="store_true", help="Do not sync internal Package-Requires bounds")
    p_bump.add_argument("--write", action="store_true", help="Write updated headers to disk (default: preview)")
    p_bump.add_argument("--json", action="store_true")
    p_bump.set_defaults(func=cmd_bump)

    p_sync = sub.add_parser("sync-requires", help="Check or align internal Package-Requires lower bounds")
    p_sync.add_argument("--package", action="append", default=[], help="Package(s) to check (default: changed vs live)")
    p_sync.add_argument("--all", action="store_true", help="Check all workspace packages regardless of drift")
    p_sync.add_argument("--dir", type=Path, default=None, help="Built packages/ directory (probes in tempdir if omitted)")
    p_sync.add_argument("--live", default=DEFAULT_LIVE_MANIFEST, help="Live manifest URL or local path")
    p_sync.add_argument("--timeout", type=int, default=20)
    p_sync.add_argument("--write", action="store_true")
    p_sync.add_argument("--check", action="store_true")
    p_sync.add_argument("--json", action="store_true")
    p_sync.set_defaults(func=cmd_sync_requires)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    args.root = args.root.resolve()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
