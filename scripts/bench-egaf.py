#!/usr/bin/env python3
"""Universal CLI runner for EGAF Performance Benchmark & Bottleneck Profiler.

Examples:
  # Run against a live GUI Emacs server (real user config + real Metal/Vulkan/D3D11 GPU):
  python3 scripts/bench-egaf.py --server egaf-perf

  # Benchmark specific apps and save Markdown + JSON report:
  python3 scripts/bench-egaf.py --server egaf-perf --apps egaf-monitor egaf-ncm egaf-xyz egaf-market --out /tmp/bench.md

  # Quick headless batch regression check (mock backend, zero GUI):
  python3 scripts/bench-egaf.py --headless
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
def _is_egaf_app_dir(p: Path) -> bool:
    if not p.is_dir() or p.name.startswith("egfx-"):
        return False
    entry = p / f"{p.name}.el"
    if not entry.is_file():
        return False
    if p.name.startswith("egaf-"):
        return True
    try:
        head = entry.read_text(encoding="utf-8", errors="ignore")[:2048]
    except OSError:
        return False
    return "(egaf " in head


def discover_app_dirs() -> list[Path]:
    apps_dir = ROOT / "apps"
    if not apps_dir.is_dir():
        return []
    return sorted(p for p in apps_dir.iterdir() if _is_egaf_app_dir(p))


_BASE_PKGS = [
    ROOT / "packages/egfx",
    ROOT / "packages/egfx-audio",
    ROOT / "packages/egfx-mesh",
    ROOT / "packages/egaf",
    ROOT / "packages/evoke",
    *discover_app_dirs(),
]

LOAD_DIRS = [
    d
    for pkg in _BASE_PKGS
    for d in (pkg, pkg / "lisp")
    if d.is_dir()
]

DEFAULT_APPS = [
    *[p.name for p in discover_app_dirs()],
    "egaf-gallery",
]


def build_elisp_driver(
    apps: list[str] | None, out_md: Path, out_json: Path, tmp_dir: Path
) -> str:
    req_candidates = apps if apps is not None else DEFAULT_APPS
    add_paths = "\n  ".join(
        f'(add-to-list \'load-path "{d.as_posix()}")'
        for d in reversed(LOAD_DIRS)
        if d.is_dir()
    )
    reqs = "\n  ".join(
        f"(ignore-errors (require '{app}))"
        for app in req_candidates
        if app != "egaf-gallery"
    )
    targets_expr = (
        f"'({' '.join(apps)})"
        if apps is not None
        else "nil"
    )
    ncm_sock = (tmp_dir / "ncm-bench-mpv.sock").as_posix()
    xyz_sock = (tmp_dir / "xyz-bench-mpv.sock").as_posix()
    return f""";;; -*- lexical-binding: t; -*-
(require 'cl-lib)
(require 'json)
(let ((load-prefer-newer t))
  {add_paths}
  (when (bound-and-true-p load-path-filter--cache)
    (set 'load-path-filter--cache nil))
  (require 'egfx)
  (when noninteractive
    (setq egfx-default-backend 'mock))
  (require 'egaf)
  ;; Ensure silent audio and isolated mpv sockets during GUI benchmarks
  (when (ignore-errors (require 'egfx-audio nil t))
    (when (boundp 'egfx-audio-muted)
      (setq egfx-audio-muted t)))
  {reqs}
  ;; Populate full real OS snapshot for egaf-monitor when benchmarking
  (unless noninteractive
    (when (and (display-graphic-p) (frame-live-p (selected-frame)))
      (delete-other-windows)
      (set-frame-size (selected-frame) 1280 820 t)
      (redisplay t)))
  (cl-letf (((symbol-function 'egaf-ncm-api--mpv-sock-path)
             (lambda () "{ncm_sock}"))
            ((symbol-function 'egaf-xyz-api--mpv-sock-path)
             (lambda () "{xyz_sock}")))
    (let* ((targets {targets_expr})
         (reports (egaf-bench-all :apps targets))
         (md (egaf-bench-format-report reports))
         (summary
          (mapcar
           (lambda (r)
             (let ((s (plist-get r :summary)))
               `((app . ,(symbol-name (plist-get r :app)))
                 (backend . ,(format "%s" (plist-get r :backend)))
                 (grade . ,(plist-get s :grade))
                 (samples . ,(plist-get s :samples))
                 (p50_ms . ,(plist-get s :interactive-p50-ms))
                 (p95_ms . ,(plist-get s :interactive-p95-ms))
                 (sync_p95_ms . ,(plist-get s :sync-p95-ms))
                 (max_ms . ,(plist-get s :interactive-max-ms))
                 (sub_5ms_ratio . ,(plist-get s :sub-5ms-ratio))
                 (jank_16ms . ,(plist-get s :jank-frames-16ms))
                 (gc_count . ,(plist-get s :total-gc-count))
                 (gc_ms . ,(plist-get s :total-gc-ms))
                 (bottlenecks . ,(vconcat
                                  (mapcar
                                   (lambda (b)
                                     `((layer . ,(symbol-name (plist-get b :layer)))
                                       (severity . ,(symbol-name (plist-get b :severity)))
                                       (scenario . ,(symbol-name (plist-get b :scenario)))
                                       (stage . ,(symbol-name (plist-get b :stage)))
                                       (metric_ms . ,(plist-get b :metric-ms))
                                       (summary . ,(plist-get b :summary))))
                                   (plist-get r :bottlenecks)))))))
           reports)))
    (with-temp-buffer
      (insert md "\n")
      (let ((coding-system-for-write 'utf-8-unix))
        (write-region (point-min) (point-max) "{out_md.as_posix()}" nil 'silent)))
    (with-temp-buffer
      (insert (json-encode (vconcat summary)) "\n")
      (let ((coding-system-for-write 'utf-8-unix))
        (write-region (point-min) (point-max) "{out_json.as_posix()}" nil 'silent)))
    t)))
"""


def main() -> int:
    parser = argparse.ArgumentParser(description="Run EGAF performance benchmark suite.")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument(
        "--server",
        help="Live GUI Emacs server name (e.g. opened via `pi-skill eac instance open --name egaf-perf`)",
    )
    mode.add_argument(
        "--headless",
        action="store_true",
        help="Run in headless batch mode (`mock` backend) for quick CI verification",
    )
    parser.add_argument(
        "--apps",
        nargs="+",
        default=None,
        help="Optional explicit EGAF app symbols to benchmark (auto-discovers all apps/egaf-* by default)",
    )
    parser.add_argument("--out", help="Optional path to write Markdown report")
    parser.add_argument("--json-out", help="Optional path to write JSON summary")
    args = parser.parse_args()

    with tempfile.TemporaryDirectory(prefix="egaf-bench-") as tmp:
        tmp_dir = Path(tmp)
        driver_el = tmp_dir / "run-bench.el"
        out_md = Path(args.out).expanduser().resolve() if args.out else (tmp_dir / "report.md")
        out_json = (
            Path(args.json_out).expanduser().resolve()
            if args.json_out
            else (tmp_dir / "report.json")
        )
        out_md.parent.mkdir(parents=True, exist_ok=True)
        out_json.parent.mkdir(parents=True, exist_ok=True)
        driver_el.write_text(
            build_elisp_driver(args.apps, out_md, out_json, tmp_dir), encoding="utf-8"
        )

        env = os.environ.copy()
        env["PATH"] = f"/opt/homebrew/bin:{env.get('PATH', '')}"

        if args.server:
            cmd = [
                "emacsclient",
                "-s",
                args.server,
                "--eval",
                f'(load "{driver_el.as_posix()}" nil t)',
            ]
        else:
            cmd = [
                env.get("EMACS", "emacs"),
                "-Q",
                "--batch",
                "-l",
                driver_el.as_posix(),
            ]

        proc = subprocess.run(cmd, env=env, capture_output=True, text=True)
        if proc.returncode != 0:
            sys.stderr.write(proc.stderr or proc.stdout)
            return proc.returncode

        if out_md.is_file():
            sys.stdout.write(out_md.read_text(encoding="utf-8"))
        else:
            sys.stderr.write("Benchmark finished without producing report.\n")
            return 1
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
