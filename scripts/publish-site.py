#!/usr/bin/env python3
"""Build, preview, publish, and verify the Emacs GFX website and ELPA archive.

Publishes `site/dist/` (Astro docs plus `packages/` ELPA archive) to the static
GitHub Pages repository (`https://github.com/emacs-gfx/emacs-gfx.github.io.git`).
Runs in dry-run preview mode by default; pass `--yes` to commit and push.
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
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import archive_release
import workspace_layout

DEFAULT_REPO = "https://github.com/emacs-gfx/emacs-gfx.github.io.git"
DEFAULT_BRANCH = "main"
DEFAULT_ARCHIVE_URL = "https://emacs-gfx.github.io/packages/"
PKG_NAME_RE = re.compile(r"^[a-z][a-z0-9-]*$")


def run_cmd(
    cmd: list[str],
    *,
    cwd: Path | None = None,
    capture: bool = False,
    timeout: int | None = None,
    check: bool = True,
) -> subprocess.CompletedProcess[str]:
    """Run an external command without a shell and with git pagination disabled."""
    env = dict(os.environ, GIT_PAGER="cat")
    proc = subprocess.run(
        cmd,
        cwd=cwd,
        capture_output=capture,
        text=True,
        timeout=timeout,
        env=env,
    )
    if check and proc.returncode != 0:
        detail = ""
        if capture:
            detail = (proc.stderr or proc.stdout or "").strip()
            if detail:
                detail = f": {detail[-600:]}"
        raise RuntimeError(f"Command failed (rc={proc.returncode}): {' '.join(cmd)}{detail}")
    return proc


def source_short_sha(root: Path) -> str:
    """Return short HEAD SHA of the monorepo, or 'unknown' if unavailable."""
    proc = run_cmd(
        ["git", "--no-pager", "-C", str(root), "rev-parse", "--short", "HEAD"],
        capture=True,
        check=False,
        timeout=30,
    )
    sha = proc.stdout.strip()
    return sha if proc.returncode == 0 and sha else "unknown"


def build_site(root: Path, dist_dir: Path, emacs: str) -> None:
    """Build the Astro documentation site and ELPA package archive."""
    run_cmd(
        [
            "make",
            "-C",
            str(root),
            "site-build",
            f"EMACS={emacs}",
            f"PYTHON={sys.executable}",
            f"SITE_DIST={dist_dir}",
        ],
        timeout=600,
    )


def validate_dist(dist_dir: Path) -> None:
    """Verify required website and ELPA archive build artifacts exist."""
    if not dist_dir.is_dir():
        raise FileNotFoundError(
            f"Built site directory not found: {dist_dir} (run `make site-build` first)"
        )
    index_html = dist_dir / "index.html"
    if not index_html.is_file():
        raise FileNotFoundError(
            f"Missing built site homepage: {index_html} (run `make site-build` first)"
        )
    archive_contents = dist_dir / "packages" / "archive-contents"
    if not archive_contents.is_file() or archive_contents.stat().st_size == 0:
        raise FileNotFoundError(
            f"Missing or empty ELPA archive-contents: {archive_contents} "
            "(run `make site-build` or `make archive` first)"
        )


def expected_packages(root: Path) -> list[str]:
    """Return sorted workspace package names validated as Elisp symbol names."""
    names = sorted(workspace_layout.package_dirs(root).keys())
    if not names:
        raise RuntimeError(f"No workspace packages discovered under {root}")
    for name in names:
        if not PKG_NAME_RE.fullmatch(name):
            raise ValueError(f"Invalid Elisp package symbol name: {name!r}")
    return names


def load_manifest_versions(dist_dir: Path) -> dict[str, str] | None:
    """Load `{package_name: version}` from `packages/manifest.json` when present."""
    manifest_path = dist_dir / "packages" / "manifest.json"
    if not manifest_path.is_file():
        return None
    data = json.loads(manifest_path.read_text(encoding="utf-8"))
    packages = data.get("packages")
    if not isinstance(packages, list):
        return None
    versions: dict[str, str] = {}
    for entry in packages:
        if isinstance(entry, dict) and isinstance(entry.get("name"), str) and isinstance(entry.get("version"), str):
            name = entry["name"]
            if PKG_NAME_RE.fullmatch(name):
                versions[name] = entry["version"]
    return versions or None


def summarize_status(status_lines: list[str]) -> str:
    """Summarize `git status --short` lines into added/modified/deleted counts."""
    if not status_lines:
        return "0 changed files"
    added = modified = deleted = renamed = other = 0
    for line in status_lines:
        code = line[:2]
        if "A" in code or code == "??":
            added += 1
        elif "D" in code:
            deleted += 1
        elif "R" in code:
            renamed += 1
        elif "M" in code:
            modified += 1
        else:
            other += 1
    parts: list[str] = []
    if added:
        parts.append(f"{added} added")
    if modified:
        parts.append(f"{modified} modified")
    if deleted:
        parts.append(f"{deleted} deleted")
    if renamed:
        parts.append(f"{renamed} renamed")
    if other:
        parts.append(f"{other} other")
    return f"{len(status_lines)} changed ({', '.join(parts)})"


def sync_and_publish(
    dist_dir: Path,
    *,
    repo: str,
    branch: str,
    yes: bool,
    short_sha: str,
    allow_drift: bool = False,
) -> bool:
    """Clone Pages repo into a temp directory, verify immutability, rsync dist, and preview or push.

    Returns True when a new commit was pushed to origin, False otherwise.
    """
    with tempfile.TemporaryDirectory(prefix="egfx-site-publish-") as tmp:
        clone_dir = Path(tmp) / "pages"
        run_cmd(
            [
                "git",
                "--no-pager",
                "clone",
                "--depth",
                "1",
                "--branch",
                branch,
                "--",
                repo,
                str(clone_dir),
            ],
            timeout=180,
        )
        local_manifest = dist_dir / "packages" / "manifest.json"
        live_manifest = clone_dir / "packages" / "manifest.json"
        if not allow_drift and local_manifest.is_file() and live_manifest.is_file():
            report = archive_release.check_archive_drift(local_manifest, live_manifest)
            if not report["ok"]:
                raise RuntimeError(
                    archive_release.format_drift_error(report, f"{repo} ({branch})")
                )
        run_cmd(
            [
                "rsync",
                "-a",
                "--delete",
                "--exclude=.git",
                "--",
                f"{dist_dir.as_posix().rstrip('/')}/",
                f"{clone_dir.as_posix().rstrip('/')}/",
            ],
            timeout=120,
        )
        (clone_dir / ".nojekyll").write_text("", encoding="utf-8")
        run_cmd(["git", "--no-pager", "-C", str(clone_dir), "add", "-A"], timeout=60)

        status_proc = run_cmd(
            ["git", "--no-pager", "-C", str(clone_dir), "status", "--short"],
            capture=True,
            timeout=60,
        )
        status_lines = [line for line in status_proc.stdout.splitlines() if line.strip()]

        print(f"Target repository: {repo} ({branch})")
        print(f"Source directory:  {dist_dir} (monorepo {short_sha})")
        if status_lines:
            print("git status --short:")
            for line in status_lines:
                print(f"  {line}")
        else:
            print("git status --short: (clean)")
        print(f"Summary: {summarize_status(status_lines)}")

        diff_proc = run_cmd(
            ["git", "--no-pager", "-C", str(clone_dir), "diff", "--cached", "--quiet"],
            capture=True,
            check=False,
            timeout=60,
        )
        if diff_proc.returncode not in (0, 1):
            detail = (diff_proc.stderr or diff_proc.stdout or "").strip()
            raise RuntimeError(f"git diff --cached --quiet failed (rc={diff_proc.returncode}): {detail}")
        has_changes = diff_proc.returncode == 1

        if not yes:
            print("Preview mode (--yes not set): no commit or push performed.")
            print("DRY_RUN_OK")
            return False

        if not has_changes:
            print("NO_CHANGES")
            return False

        commit_msg = f"chore(site): publish website and ELPA package archive ({short_sha})"
        run_cmd(
            ["git", "--no-pager", "-C", str(clone_dir), "commit", "-m", commit_msg],
            timeout=60,
        )
        published_sha = run_cmd(
            ["git", "--no-pager", "-C", str(clone_dir), "rev-parse", "--short", "HEAD"],
            capture=True,
            timeout=30,
        ).stdout.strip()
        run_cmd(
            ["git", "--no-pager", "-C", str(clone_dir), "push", "origin", branch],
            timeout=180,
        )
        print(f"PUBLISHED_OK: {published_sha} -> {repo} ({branch})")
        return True


def verify_live_archive(
    archive_url: str,
    *,
    emacs: str,
    packages: list[str],
    expected_versions: dict[str, str] | None = None,
    retries: int = 6,
    delay_seconds: float = 10.0,
) -> None:
    """Verify the live ELPA archive using clean `emacs -Q --batch`."""
    normalized_url = archive_url.rstrip("/") + "/"
    pkg_sexp = "(" + " ".join(packages) + ")"
    if expected_versions:
        ver_sexp = (
            "("
            + " ".join(
                f"({name} . {json.dumps(ver)})"
                for name, ver in sorted(expected_versions.items())
            )
            + ")"
        )
    else:
        ver_sexp = "nil"

    attempts = max(1, retries)
    last_error = ""
    for attempt in range(1, attempts + 1):
        with tempfile.TemporaryDirectory(prefix="egfx-live-verify-") as tmp:
            elpa_dir = Path(tmp) / "elpa"
            expr = f"""
(progn
  (require 'package)
  (setq package-user-dir {json.dumps(str(elpa_dir))}
        package-archives (list (cons "egfx" {json.dumps(normalized_url)}))
        package-check-signature nil
        url-show-status nil)
  (package-initialize)
  (package-refresh-contents)
  (let* ((archive-file (expand-file-name "archives/egfx/archive-contents" package-user-dir))
         (expected '{pkg_sexp})
         (expected-versions '{ver_sexp})
         (missing nil)
         (mismatched nil)
         (found nil))
    (unless (and (file-regular-p archive-file)
                 (> (file-attribute-size (file-attributes archive-file)) 0))
      (error "Live archive-contents missing or empty: %s" archive-file))
    (dolist (pkg expected)
      (let ((descs (cdr (assq pkg package-archive-contents))))
        (if (and descs (package-desc-p (car descs)))
            (let* ((ver (package-version-join (package-desc-version (car descs))))
                   (want (cdr (assq pkg expected-versions))))
              (when (and want (not (string= ver want)))
                (push (format "%s (live=%s expected=%s)" pkg ver want) mismatched))
              (push (format "%s@%s" pkg ver) found))
          (push pkg missing))))
    (when missing
      (error "Missing packages in live archive %s: %S" {json.dumps(normalized_url)} (nreverse missing)))
    (when mismatched
      (error "Version mismatch in live archive %s: %s"
             {json.dumps(normalized_url)}
             (mapconcat #'identity (nreverse mismatched) ", ")))
    (princ (format "VERIFY_LIVE_OK: %d/%d packages readable from %s (%s)\\n"
                   (length found) (length expected) {json.dumps(normalized_url)}
                   (mapconcat #'identity (nreverse found) ", ")))))
"""
            proc = run_cmd(
                [emacs, "-Q", "--batch", "--eval", expr],
                capture=True,
                check=False,
                timeout=90,
            )
            if proc.returncode == 0 and "VERIFY_LIVE_OK:" in proc.stdout:
                for line in proc.stdout.splitlines():
                    if "VERIFY_LIVE_OK:" in line:
                        print(line.strip())
                return
            last_error = (proc.stderr or proc.stdout or f"rc={proc.returncode}").strip()
            if attempt < attempts:
                print(
                    f"Live verification attempt {attempt}/{attempts} pending "
                    f"({last_error.splitlines()[-1] if last_error else 'error'}); "
                    f"retrying in {delay_seconds:g}s...",
                    file=sys.stderr,
                    flush=True,
                )
                time.sleep(delay_seconds)
    raise RuntimeError(
        f"Live ELPA verification failed after {attempts} attempt(s) for {normalized_url}: {last_error}"
    )


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--yes",
        action="store_true",
        help="Commit and push changes to the Pages repository (default: dry-run preview)",
    )
    parser.add_argument(
        "--skip-build",
        action="store_true",
        help="Skip running `make site-build` and use existing dist output",
    )
    parser.add_argument(
        "--verify-live",
        action="store_true",
        help="Verify the live ELPA archive via clean `emacs -Q --batch`",
    )
    parser.add_argument(
        "--verify-only",
        action="store_true",
        help="Only run live ELPA archive verification without building or publishing",
    )
    parser.add_argument(
        "--repo",
        default=DEFAULT_REPO,
        help=f"GitHub Pages repository URL (default: {DEFAULT_REPO})",
    )
    parser.add_argument(
        "--branch",
        default=DEFAULT_BRANCH,
        help=f"Target branch in Pages repository (default: {DEFAULT_BRANCH})",
    )
    parser.add_argument(
        "--dist",
        type=Path,
        default=ROOT / "site" / "dist",
        help="Built site output directory (default: site/dist)",
    )
    parser.add_argument(
        "--archive-url",
        default=DEFAULT_ARCHIVE_URL,
        help=f"Live ELPA archive URL for verification (default: {DEFAULT_ARCHIVE_URL})",
    )
    parser.add_argument(
        "--emacs",
        default="emacs",
        help="Emacs executable used for build and verification (default: emacs)",
    )
    parser.add_argument(
        "--verify-retries",
        type=int,
        default=6,
        help="Number of live verification attempts while waiting for GitHub Pages (default: 6)",
    )
    parser.add_argument(
        "--verify-delay",
        type=float,
        default=10.0,
        help="Seconds between live verification retries (default: 10)",
    )
    parser.add_argument(
        "--allow-drift",
        action="store_true",
        help="Bypass immutable-archive SHA-256 drift check against live manifest.json (emergency only)",
    )
    args = parser.parse_args(argv)
    if args.verify_only and args.yes:
        parser.error("--verify-only cannot be combined with --yes")
    return args


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    packages = expected_packages(ROOT)

    if args.verify_only:
        verify_live_archive(
            args.archive_url,
            emacs=args.emacs,
            packages=packages,
            retries=args.verify_retries,
            delay_seconds=args.verify_delay,
        )
        return 0

    dist_dir = args.dist.resolve()
    if not args.skip_build:
        build_site(ROOT, dist_dir, args.emacs)

    validate_dist(dist_dir)
    short_sha = source_short_sha(ROOT)
    pushed = sync_and_publish(
        dist_dir,
        repo=args.repo,
        branch=args.branch,
        yes=args.yes,
        short_sha=short_sha,
        allow_drift=args.allow_drift,
    )

    if args.verify_live:
        expected_versions = load_manifest_versions(dist_dir) if pushed else None
        verify_live_archive(
            args.archive_url,
            emacs=args.emacs,
            packages=packages,
            expected_versions=expected_versions,
            retries=args.verify_retries,
            delay_seconds=args.verify_delay,
        )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
