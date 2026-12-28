#!/usr/bin/env python3
"""Project layered monorepo directories to read-only Git repositories.

Reads enabled projection declarations from `workspace.json` (via `scripts/workspace_layout.py`):
  - `packages/<pkg>/` -> `emacs-gfx/<pkg>` (standalone engine/library projections)
  - `apps/<app>/`     -> `emacs-gfx/<app>` (standalone application projections)
  - `games/`          -> `emacs-gfx/egfx-games` (layered game ecosystem projection)

Supports both GitHub (`https://github.com`) and self-hosted Forgejo/Gitea
(`--host https://forgejo.vhkd.top`, with optional `--ensure-forgejo-repos` and
`--reconcile-missing` so newly declared or previously uninitialized target
repositories are created and populated automatically).

Uses `splitsh-lite` when available on PATH and falls back to standard
`git subtree split`. Requires only standard Git and Python 3.8+.
"""
from __future__ import annotations

import argparse
import base64
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from typing import Dict, List, Optional, Tuple
from urllib.error import HTTPError
from urllib.parse import urlsplit, urlunsplit
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import workspace_layout

DEFAULT_HOST = "https://github.com"


def normalize_host(host: str) -> str:
    """Normalize a Git forge base URL without trailing slash."""
    cleaned = (host or DEFAULT_HOST).strip().rstrip("/")
    if not cleaned.startswith(("http://", "https://")):
        cleaned = f"https://{cleaned}"
    return cleaned


def git_changed_files(root: Path, base_ref: str, head_ref: str = "HEAD") -> List[str]:
    """Return repo-relative POSIX paths changed between BASE_REF and HEAD_REF."""
    if not base_ref or set(base_ref) == {"0"}:
        return [t["prefix"] for t in workspace_layout.projection_targets(root)]
    env = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_PAGER="cat")
    proc = subprocess.run(
        ["git", "--no-pager", "-C", str(root), "diff", "--name-only", base_ref, head_ref],
        capture_output=True,
        text=True,
        env=env,
        timeout=60,
    )
    if proc.returncode != 0:
        # Force-push or shallow history where base_ref is unreachable: reconcile all targets.
        return [t["prefix"] for t in workspace_layout.projection_targets(root)]
    return [line.strip() for line in proc.stdout.splitlines() if line.strip()]


def remote_url(
    repo: str,
    *,
    host: str = DEFAULT_HOST,
    token: Optional[str] = None,
    token_user: str = "x-access-token",
) -> str:
    """Return HTTP(S) remote URL for OWNER/REPO on HOST (embedding token if supplied)."""
    base = normalize_host(host)
    if not token:
        return f"{base}/{repo}.git"
    parts = urlsplit(base)
    user = (token_user or "x-access-token").strip()
    netloc = f"{user}:{token}@{parts.netloc}"
    base_with_auth = urlunsplit((parts.scheme, netloc, parts.path.rstrip("/"), "", ""))
    return f"{base_with_auth}/{repo}.git"


def forgejo_api_request(
    api_base: str,
    path: str,
    *,
    token: str,
    token_user: Optional[str] = None,
    method: str = "GET",
    payload: Optional[dict] = None,
) -> Tuple[int, object]:
    """Perform a Forgejo/Gitea `/api/v1` JSON request."""
    url = f"{api_base.rstrip('/')}{path}"
    headers: Dict[str, str] = {
        "Accept": "application/json",
        "User-Agent": "emacs-gfx-project-repos/1",
    }
    if token_user and token_user not in ("x-access-token", "token", "oauth2"):
        basic = base64.b64encode(f"{token_user}:{token}".encode("utf-8")).decode("ascii")
        headers["Authorization"] = f"Basic {basic}"
    else:
        headers["Authorization"] = f"token {token}"
    data = None
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = Request(url, data=data, headers=headers, method=method)
    try:
        with urlopen(req, timeout=20) as resp:
            raw = resp.read().decode("utf-8")
            return resp.status, (json.loads(raw) if raw else None)
    except HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")[:300]
        return exc.code, body


def ensure_forgejo_repo(
    item: dict,
    *,
    api_base: str,
    public_host: str,
    token: str,
    token_user: Optional[str] = None,
) -> bool:
    """Ensure Forgejo repository `item['repo']` exists; return True if newly created or empty."""
    repo_slug = item["repo"]
    if "/" not in repo_slug:
        raise ValueError(f"Expected OWNER/REPO slug, got {repo_slug!r}")
    owner, name = repo_slug.split("/", 1)
    status, data = forgejo_api_request(
        api_base,
        f"/repos/{owner}/{name}",
        token=token,
        token_user=token_user,
    )
    if status == 200 and isinstance(data, dict):
        return bool(data.get("empty"))
    if status != 404:
        raise RuntimeError(f"Forgejo repo probe failed for {repo_slug} (HTTP {status}): {data}")

    desc = (
        f"Read-only projection of `{item['prefix']}/` from "
        f"{public_host.rstrip('/')}/{owner}/emacs-gfx."
    )
    create_status, create_data = forgejo_api_request(
        api_base,
        f"/orgs/{owner}/repos",
        token=token,
        token_user=token_user,
        method="POST",
        payload={
            "name": name,
            "description": desc,
            "private": False,
            "auto_init": False,
            "default_branch": item["branch"],
        },
    )
    if create_status not in (200, 201):
        raise RuntimeError(
            f"Forgejo repo creation failed for {repo_slug} (HTTP {create_status}): {create_data}"
        )
    # Disable Actions on read-only projected sub-repos to keep the runner queue clean.
    forgejo_api_request(
        api_base,
        f"/repos/{owner}/{name}",
        token=token,
        token_user=token_user,
        method="PATCH",
        payload={"has_actions": False},
    )
    print(f"created Forgejo repository {repo_slug}", flush=True)
    return True


def remote_branch_missing(
    root: Path,
    repo: str,
    branch: str,
    *,
    host: str,
    token: Optional[str],
    token_user: str,
) -> bool:
    """Return True when `refs/heads/<branch>` does not exist on the remote repository."""
    url = remote_url(repo, host=host, token=token, token_user=token_user)
    base = normalize_host(host)
    env = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_PAGER="cat", GIT_TERMINAL_PROMPT="0")
    proc = subprocess.run(
        [
            "git",
            "--no-pager",
            "-C",
            str(root),
            "-c",
            f"http.{base}.proxy=",
            "ls-remote",
            "--heads",
            url,
            f"refs/heads/{branch}",
        ],
        capture_output=True,
        text=True,
        env=env,
        timeout=30,
    )
    return proc.returncode != 0 or not proc.stdout.strip()


def select_targets(
    root: Path,
    *,
    targets: Optional[List[str]] = None,
    changed_since: Optional[str] = None,
    head_ref: str = "HEAD",
) -> List[dict]:
    """Select projection targets by explicit ID list, git diff range, or all."""
    all_targets = workspace_layout.projection_targets(root)
    by_id = {t["id"]: t for t in all_targets}
    if targets:
        unknown = [tid for tid in targets if tid not in by_id]
        if unknown:
            raise ValueError(f"Unknown or disabled projection target(s): {', '.join(unknown)}")
        return [by_id[tid] for tid in targets]
    if changed_since is not None:
        changed = git_changed_files(root, changed_since, head_ref)
        return workspace_layout.affected_projections(root, changed)
    return all_targets


def split_prefix(root: Path, prefix: str, *, rev: str = "HEAD", engine: str = "auto") -> str:
    """Split PREFIX at REV into a standalone commit SHA and return it."""
    use_splitsh = (engine == "splitsh") or (engine == "auto" and shutil.which("splitsh-lite"))
    if use_splitsh:
        cmd = ["splitsh-lite", f"--prefix={prefix}"]
        if rev != "HEAD":
            cmd.append(f"--origin={rev}")
        sha = subprocess.check_output(cmd, cwd=root, text=True).strip()
        if not sha:
            raise RuntimeError(f"splitsh-lite produced empty SHA for {prefix}")
        return sha
    env = dict(os.environ, GIT_PAGER="cat")
    sha = subprocess.check_output(
        ["git", "--no-pager", "-C", str(root), "subtree", "split", f"--prefix={prefix}", rev],
        text=True,
        env=env,
    ).strip().splitlines()[-1]
    if not sha:
        raise RuntimeError(f"git subtree split produced empty SHA for {prefix}")
    return sha


def push_commit(
    root: Path,
    sha: str,
    repo: str,
    branch: str,
    *,
    host: str = DEFAULT_HOST,
    token: Optional[str] = None,
    token_user: str = "x-access-token",
    force: bool = True,
    env: Optional[Dict[str, str]] = None,
) -> None:
    """Push projected commit SHA to REPO's BRANCH on HOST."""
    base = normalize_host(host)
    url = remote_url(repo, host=base, token=token, token_user=token_user)
    run_env = dict(env or os.environ, GIT_PAGER="cat", GIT_TERMINAL_PROMPT="0")
    cmd = ["git", "--no-pager", "-C", str(root), "-c", f"http.{base}.proxy=", "push"]
    if force:
        cmd.append("--force")
    cmd += [url, f"{sha}:refs/heads/{branch}"]
    proc = subprocess.run(cmd, capture_output=True, text=True, env=run_env, timeout=300)
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip()
        if token:
            detail = detail.replace(token, "***")
        raise RuntimeError(f"git push to {repo} ({branch}) failed: {detail[-300:]}")


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument(
        "--target",
        action="append",
        default=[],
        help="project only this target id (repeatable, e.g. egfx, egfx-browser)",
    )
    parser.add_argument(
        "--changed-since",
        default=None,
        help="project only targets touched between this Git ref and --rev",
    )
    parser.add_argument(
        "--rev",
        default="HEAD",
        help="monorepo Git revision to project (default: HEAD)",
    )
    parser.add_argument("--engine", choices=("auto", "splitsh", "subtree"), default="auto")
    parser.add_argument(
        "--host",
        default=os.environ.get("PROJECTION_HOST") or DEFAULT_HOST,
        help=f"target Git forge base URL (default: {DEFAULT_HOST})",
    )
    parser.add_argument(
        "--public-host",
        default=os.environ.get("PROJECTION_PUBLIC_HOST") or "",
        help="public-facing forge URL used in auto-created repository descriptions",
    )
    parser.add_argument(
        "--api-url",
        default=os.environ.get("PROJECTION_API_URL") or "",
        help="Forgejo/Gitea API v1 base URL (default: <host>/api/v1)",
    )
    parser.add_argument(
        "--token-user",
        default=os.environ.get("PROJECTION_TOKEN_USER") or "x-access-token",
        help="HTTP Basic username paired with PROJECTION_TOKEN (default: x-access-token)",
    )
    parser.add_argument(
        "--ensure-forgejo-repos",
        action="store_true",
        help="auto-create missing target repositories via Forgejo/Gitea /api/v1",
    )
    parser.add_argument(
        "--reconcile-missing",
        action="store_true",
        help="also project any enabled target whose remote branch is missing or empty",
    )
    parser.add_argument(
        "--no-force",
        action="store_true",
        help="do not pass --force when pushing projected branches",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="print targets without splitting or pushing",
    )
    args = parser.parse_args(argv)

    root = args.root.resolve()
    host = normalize_host(args.host)
    public_host = normalize_host(args.public_host) if args.public_host else host
    api_base = args.api_url.strip().rstrip("/") if args.api_url else f"{host}/api/v1"
    token = os.environ.get("PROJECTION_TOKEN") or os.environ.get("GH_TOKEN") or None

    all_targets = workspace_layout.projection_targets(root)
    selected = select_targets(
        root,
        targets=args.target or None,
        changed_since=args.changed_since,
        head_ref=args.rev,
    )
    selected_ids = {item["id"] for item in selected}

    if not args.dry_run and (args.ensure_forgejo_repos or args.reconcile_missing) and not args.target:
        for item in all_targets:
            is_empty = False
            if args.ensure_forgejo_repos:
                if not token:
                    raise RuntimeError("--ensure-forgejo-repos requires PROJECTION_TOKEN")
                is_empty = ensure_forgejo_repo(
                    item,
                    api_base=api_base,
                    public_host=public_host,
                    token=token,
                    token_user=args.token_user,
                )
            elif args.reconcile_missing:
                is_empty = remote_branch_missing(
                    root,
                    item["repo"],
                    item["branch"],
                    host=host,
                    token=token,
                    token_user=args.token_user,
                )
            if args.reconcile_missing and is_empty and item["id"] not in selected_ids:
                selected.append(item)
                selected_ids.add(item["id"])
    elif not args.dry_run and args.ensure_forgejo_repos:
        if not token:
            raise RuntimeError("--ensure-forgejo-repos requires PROJECTION_TOKEN")
        for item in selected:
            ensure_forgejo_repo(
                item,
                api_base=api_base,
                public_host=public_host,
                token=token,
                token_user=args.token_user,
            )

    if not selected:
        print("No projection targets affected.")
        return 0

    for item in selected:
        verb = "would project" if args.dry_run else "project"
        print(f"{verb} {item['id']}: {item['prefix']}/ -> {host}/{item['repo']} ({item['branch']})")
    if args.dry_run:
        return 0

    env = dict(os.environ)
    failures: List[Tuple[str, str]] = []
    for item in selected:
        try:
            sha = split_prefix(root, item["prefix"], rev=args.rev, engine=args.engine)
            push_commit(
                root,
                sha,
                item["repo"],
                item["branch"],
                host=host,
                token=token,
                token_user=args.token_user,
                force=not args.no_force,
                env=env,
            )
            print(f"ok {item['id']} ({sha[:12]}) -> {host}/{item['repo']}", flush=True)
        except Exception as exc:
            failures.append((item["id"], str(exc)))
            print(f"FAIL {item['id']}: {exc}", file=sys.stderr, flush=True)

    print(
        f"\nprojected {len(selected) - len(failures)} of {len(selected)} target(s); "
        f"{len(failures)} failure(s)"
    )
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
