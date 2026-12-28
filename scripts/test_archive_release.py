#!/usr/bin/env python3
"""Unit and integration tests for immutable ELPA archive drift guard and SemVer bump."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS_DIR))
import archive_release


def load_publish_site():
    spec = importlib.util.spec_from_file_location(
        "publish_site", SCRIPTS_DIR / "publish-site.py"
    )
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def load_script_module(module_name: str, filename: str):
    spec = importlib.util.spec_from_file_location(module_name, SCRIPTS_DIR / filename)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def make_manifest(entries: list[dict]) -> dict:
    return {"schema": 1, "archive_url": "https://emacs-gfx.github.io/packages/", "packages": entries}


class ArchiveReleaseUnitTests(unittest.TestCase):
    def test_version_compare_and_bump(self):
        self.assertEqual(archive_release.compare_versions("0.6.0", "0.6"), 0)
        self.assertEqual(archive_release.compare_versions("0.6.0", "0.6.1"), -1)
        self.assertEqual(archive_release.compare_versions("0.10.0", "0.6.9"), 1)
        self.assertEqual(archive_release.bump_version("0.6.0", "patch"), "0.6.1")
        self.assertEqual(archive_release.bump_version("0.6.9", "minor"), "0.7.0")
        self.assertEqual(archive_release.bump_version("0.6.9", "major"), "1.0.0")
        self.assertEqual(archive_release.bump_version("1.2", "patch"), "1.2.1")

    def test_analyze_drift_classifies_same_new_drift_downgrade_and_stale_requires(self):
        live = make_manifest([
            {"name": "egfx", "version": "0.1.0", "file": "egfx-0.1.0.tar", "sha256": "aaa", "requirements": [["emacs", "29.1"]]},
            {"name": "egfx-browser", "version": "0.6.0", "file": "egfx-browser-0.6.0.tar", "sha256": "bbb", "requirements": [["emacs", "29.1"], ["egfx", "0.1.0"]]},
            {"name": "egfx-doom", "version": "0.2.0", "file": "egfx-doom-0.2.0.tar", "sha256": "ccc", "requirements": [["emacs", "29.1"], ["egfx", "0.1.0"]]},
            {"name": "egfx-audio", "version": "0.1.0", "file": "egfx-audio-0.1.0.tar", "sha256": "ddd", "requirements": [["emacs", "29.1"]]},
        ])
        local = make_manifest([
            # bumped cleanly
            {"name": "egfx", "version": "0.1.1", "file": "egfx-0.1.1.tar", "sha256": "aaa2", "requirements": [["emacs", "29.1"]]},
            # bytes changed without version bump + stale req on egfx (0.1.0 < 0.1.1)
            {"name": "egfx-browser", "version": "0.6.0", "file": "egfx-browser-0.6.0.tar", "sha256": "bbb2", "requirements": [["emacs", "29.1"], ["egfx", "0.1.0"]]},
            # version downgraded
            {"name": "egfx-doom", "version": "0.1.9", "file": "egfx-doom-0.1.9.tar", "sha256": "ccc2", "requirements": [["emacs", "29.1"], ["egfx", "0.1.0"]]},
            # unchanged
            {"name": "egfx-audio", "version": "0.1.0", "file": "egfx-audio-0.1.0.tar", "sha256": "ddd", "requirements": [["emacs", "29.1"]]},
        ])
        report = archive_release.analyze_manifest_drift(local, live)
        self.assertFalse(report["ok"])
        self.assertEqual([r["name"] for r in report["new"]], ["egfx"])
        self.assertEqual([r["name"] for r in report["drifting"]], ["egfx-browser"])
        self.assertEqual([r["name"] for r in report["downgrades"]], ["egfx-doom"])
        self.assertEqual([r["name"] for r in report["same"]], ["egfx-audio"])
        # Only changed packages (new/drift) are checked for stale internal requires; unchanged egfx-audio ignored
        self.assertEqual(
            report["stale_requires"],
            [{"package": "egfx-browser", "dependency": "egfx", "declared": "0.1.0", "current": "0.1.1"}],
        )

    def test_bump_and_sync_requires_in_temp_workspace(self):
        with tempfile.TemporaryDirectory(prefix="egfx-ar-test-") as tmp:
            root = Path(tmp)
            (root / "workspace.json").write_text(
                json.dumps(
                    {
                        "schema": 2,
                        "packages": {
                            "egfx": {"path": "packages/egfx"},
                            "egfx-browser": {"path": "apps/egfx-browser"},
                            "egfx-audio": {"path": "packages/egfx-audio"},
                        },
                    }
                ),
                encoding="utf-8",
            )
            (root / "packages/egfx").mkdir(parents=True)
            (root / "packages/egfx/egfx.el").write_text(
                ";;; egfx.el --- Core -*- lexical-binding: t; -*-\n"
                ";; Version: 0.1.0\n"
                ";; Package-Requires: ((emacs \"29.1\"))\n"
                "(provide 'egfx)\n",
                encoding="utf-8",
            )
            (root / "apps/egfx-browser").mkdir(parents=True)
            (root / "apps/egfx-browser/egfx-browser.el").write_text(
                ";;; egfx-browser.el --- Browser -*- lexical-binding: t; -*-\n"
                ";; Version: 0.6.0\n"
                ";; Package-Requires: ((emacs \"29.1\") (egfx \"0.1.0\"))\n"
                "(provide 'egfx-browser)\n",
                encoding="utf-8",
            )
            (root / "packages/egfx-audio").mkdir(parents=True)
            (root / "packages/egfx-audio/egfx-audio.el").write_text(
                ";;; egfx-audio.el --- Audio -*- lexical-binding: t; -*-\n"
                ";; Version: 0.1.0\n"
                ";; Package-Requires: ((emacs \"29.1\") (egfx \"0.1.0\"))\n"
                "(provide 'egfx-audio)\n",
                encoding="utf-8",
            )

            live_path = root / "live-manifest.json"
            local_dir = root / "dist" / "packages"
            local_dir.mkdir(parents=True)
            live_path.write_text(
                json.dumps(
                    make_manifest([
                        {"name": "egfx", "version": "0.1.0", "file": "egfx-0.1.0.tar", "sha256": "h1", "requirements": [["emacs", "29.1"]]},
                        {"name": "egfx-browser", "version": "0.6.0", "file": "egfx-browser-0.6.0.tar", "sha256": "h2", "requirements": [["emacs", "29.1"], ["egfx", "0.1.0"]]},
                        {"name": "egfx-audio", "version": "0.1.0", "file": "egfx-audio-0.1.0.tar", "sha256": "h3", "requirements": [["emacs", "29.1"], ["egfx", "0.1.0"]]},
                    ])
                ),
                encoding="utf-8",
            )
            # egfx and egfx-browser drifted; egfx-audio unchanged
            (local_dir / "manifest.json").write_text(
                json.dumps(
                    make_manifest([
                        {"name": "egfx", "version": "0.1.0", "file": "egfx-0.1.0.tar", "sha256": "h1-new", "requirements": [["emacs", "29.1"]]},
                        {"name": "egfx-browser", "version": "0.6.0", "file": "egfx-browser-0.6.0.tar", "sha256": "h2-new", "requirements": [["emacs", "29.1"], ["egfx", "0.1.0"]]},
                        {"name": "egfx-audio", "version": "0.1.0", "file": "egfx-audio-0.1.0.tar", "sha256": "h3", "requirements": [["emacs", "29.1"], ["egfx", "0.1.0"]]},
                    ])
                ),
                encoding="utf-8",
            )

            # Dry-run bump leaves files untouched
            rc = archive_release.main(
                ["--root", str(root), "bump", "--dir", str(local_dir), "--live", str(live_path)]
            )
            self.assertEqual(rc, 0)
            self.assertEqual(
                archive_release.read_package_header(root / "apps/egfx-browser", "egfx-browser")["version"],
                "0.6.0",
            )

            # Write bump updates egfx -> 0.1.1, egfx-browser -> 0.6.1, and aligns browser's egfx req -> 0.1.1
            rc = archive_release.main(
                ["--root", str(root), "bump", "--dir", str(local_dir), "--live", str(live_path), "--write"]
            )
            self.assertEqual(rc, 0)
            egfx_hdr = archive_release.read_package_header(root / "packages/egfx", "egfx")
            browser_hdr = archive_release.read_package_header(root / "apps/egfx-browser", "egfx-browser")
            audio_hdr = archive_release.read_package_header(root / "packages/egfx-audio", "egfx-audio")
            self.assertEqual(egfx_hdr["version"], "0.1.1")
            self.assertEqual(browser_hdr["version"], "0.6.1")
            self.assertEqual(browser_hdr["requirements"], [("emacs", "29.1"), ("egfx", "0.1.1")])
            # Unchanged package stays untouched
            self.assertEqual(audio_hdr["version"], "0.1.0")
            self.assertEqual(audio_hdr["requirements"], [("emacs", "29.1"), ("egfx", "0.1.0")])

    def test_publish_site_blocks_immutable_drift_and_allows_bumped_release(self):
        publish_site = load_publish_site()
        with tempfile.TemporaryDirectory(prefix="egfx-pub-gate-") as tmp:
            base = Path(tmp)
            remote_bare = base / "pages.git"
            seed = base / "seed"
            dist = base / "dist"
            subprocess.run(["git", "init", "--bare", "-b", "main", str(remote_bare)], check=True, capture_output=True)
            subprocess.run(["git", "clone", str(remote_bare), str(seed)], check=True, capture_output=True)
            subprocess.run(["git", "-C", str(seed), "config", "user.email", "test@example.com"], check=True)
            subprocess.run(["git", "-C", str(seed), "config", "user.name", "Test"], check=True)
            (seed / "index.html").write_text("<h1>ok</h1>\n", encoding="utf-8")
            (seed / "packages").mkdir()
            (seed / "packages/archive-contents").write_text("(1)\n", encoding="utf-8")
            (seed / "packages/egfx-browser-0.6.0.tar").write_bytes(b"v060-old")
            (seed / "packages/manifest.json").write_text(
                json.dumps(
                    make_manifest([
                        {"name": "egfx-browser", "version": "0.6.0", "file": "egfx-browser-0.6.0.tar", "sha256": "oldhash", "requirements": [["emacs", "29.1"]]},
                    ])
                ),
                encoding="utf-8",
            )
            subprocess.run(["git", "-C", str(seed), "add", "-A"], check=True)
            subprocess.run(["git", "-C", str(seed), "commit", "-m", "seed"], check=True, capture_output=True)
            subprocess.run(["git", "-C", str(seed), "push", "origin", "main"], check=True, capture_output=True)

            # Build drifting dist (same 0.6.0 filename, different sha256)
            (dist / "packages").mkdir(parents=True)
            (dist / "index.html").write_text("<h1>new</h1>\n", encoding="utf-8")
            (dist / "packages/archive-contents").write_text("(1)\n", encoding="utf-8")
            (dist / "packages/egfx-browser-0.6.0.tar").write_bytes(b"v060-changed")
            (dist / "packages/manifest.json").write_text(
                json.dumps(
                    make_manifest([
                        {"name": "egfx-browser", "version": "0.6.0", "file": "egfx-browser-0.6.0.tar", "sha256": "newhash", "requirements": [["emacs", "29.1"]]},
                    ])
                ),
                encoding="utf-8",
            )
            with self.assertRaises(RuntimeError) as ctx:
                publish_site.sync_and_publish(
                    dist,
                    repo=str(remote_bare),
                    branch="main",
                    yes=True,
                    short_sha="deadbeef",
                )
            self.assertIn("Immutable archive violation", str(ctx.exception))
            self.assertIn("egfx-browser", str(ctx.exception))

            # Now bump to 0.6.1 -> gate passes and pushes cleanly
            (dist / "packages/egfx-browser-0.6.0.tar").unlink()
            (dist / "packages/egfx-browser-0.6.1.tar").write_bytes(b"v061")
            (dist / "packages/manifest.json").write_text(
                json.dumps(
                    make_manifest([
                        {"name": "egfx-browser", "version": "0.6.1", "file": "egfx-browser-0.6.1.tar", "sha256": "v061hash", "requirements": [["emacs", "29.1"]]},
                    ])
                ),
                encoding="utf-8",
            )
            pushed = publish_site.sync_and_publish(
                dist,
                repo=str(remote_bare),
                branch="main",
                yes=True,
                short_sha="deadbeef",
            )
            self.assertTrue(pushed)

    def test_forgejo_projection_and_domestic_archive_helpers(self):
        import hashlib

        project_repos = load_script_module("project_repos", "project-repos.py")
        build_archive = load_script_module("build_elpa_archive", "build-elpa-archive.py")
        sync_forgejo = load_script_module("sync_forgejo_archive", "sync-forgejo-archive.py")

        # 1. project-repos.py host & auth URL formatting
        self.assertEqual(
            project_repos.remote_url("emacs-gfx/egfx-browser", host="https://forgejo.vhkd.top"),
            "https://forgejo.vhkd.top/emacs-gfx/egfx-browser.git",
        )
        self.assertEqual(
            project_repos.remote_url(
                "emacs-gfx/egfx-browser",
                host="http://127.0.0.1:13000/",
                token="tok123",
            ),
            "http://x-access-token:tok123@127.0.0.1:13000/emacs-gfx/egfx-browser.git",
        )

        # 2. dev_snapshot_version handles leading-zero UTC hours cleanly (`03:20:46` -> `.32046`)
        v1 = build_archive.dev_snapshot_version("0.6.13", "2026-12-28T08:05:09+08:00")
        v2 = build_archive.dev_snapshot_version("0.6.13", "2026-12-28T19:20:46+08:00")
        self.assertEqual(v1, "0.6.13.20261228.509")
        self.assertEqual(v2, "0.6.13.20261228.112046")
        self.assertEqual(archive_release.compare_versions("0.6.13", v1), -1)
        self.assertEqual(archive_release.compare_versions(v1, v2), -1)
        self.assertEqual(archive_release.compare_versions(v2, "0.6.14"), -1)

        # 3. inject_native_mirror prepends domestic URL without mutating sha256 or dropping GitHub fallback
        raw_manifest = json.dumps(
            {
                "schema": 1,
                "package": "egfx",
                "modules": [
                    {
                        "name": "egfx-core",
                        "version": "3",
                        "platforms": {
                            "darwin-arm64": {
                                "file": "egfx-core-v3-darwin-arm64.dylib",
                                "urls": [
                                    "https://github.com/emacs-gfx/egfx/releases/download/native-v3/egfx-core-v3-darwin-arm64.dylib"
                                ],
                                "sha256": "abc123",
                            }
                        },
                    }
                ],
            }
        ).encode("utf-8")
        injected = json.loads(
            build_archive.inject_native_mirror(raw_manifest, "https://vhkd.top/egfx/native/").decode("utf-8")
        )
        urls = injected["modules"][0]["platforms"]["darwin-arm64"]["urls"]
        self.assertEqual(
            urls,
            [
                "https://vhkd.top/egfx/native/egfx-core-v3-darwin-arm64.dylib",
                "https://github.com/emacs-gfx/egfx/releases/download/native-v3/egfx-core-v3-darwin-arm64.dylib",
            ],
        )

        # 4. Forgejo tree & blob links
        self.assertEqual(
            build_archive.forge_repo_url("https://forgejo.vhkd.top", "emacs-gfx/egfx-browser", "apps/egfx-browser"),
            "https://forgejo.vhkd.top/emacs-gfx/egfx-browser",
        )
        self.assertEqual(
            build_archive.forge_repo_url("https://forgejo.vhkd.top", "emacs-gfx/emacs-gfx", "apps/egaf-telegram"),
            "https://forgejo.vhkd.top/emacs-gfx/emacs-gfx/src/branch/main/apps/egaf-telegram",
        )

        # 5. Atomic symlink rotation, release pruning & SHA-256 verified native mirror sync
        with tempfile.TemporaryDirectory(prefix="egfx-fj-sync-") as tmp:
            base = Path(tmp)
            rel_dir = base / "releases"
            for idx in range(1, 5):
                d = rel_dir / f"20261228T0{idx}0000Z-aaaa{idx}" / "packages"
                d.mkdir(parents=True)
                (d / "marker.txt").write_text(f"r{idx}", encoding="utf-8")
                sync_forgejo.atomic_symlink(f"releases/20261228T0{idx}0000Z-aaaa{idx}/packages", base / "packages")
            pruned = sync_forgejo.prune_old_releases(rel_dir, "20261228T040000Z-aaaa4", 2)
            self.assertEqual(pruned, ["20261228T010000Z-aaaa1", "20261228T020000Z-aaaa2"])
            self.assertEqual((base / "packages" / "marker.txt").read_text(encoding="utf-8"), "r4")

            src_bin = base / "src.dylib"
            payload = b"NATIVE_BIN_PAYLOAD"
            src_bin.write_bytes(payload)
            want_sha = hashlib.sha256(payload).hexdigest()
            dest_bin = base / "native" / "test.dylib"
            used = sync_forgejo.download_and_verify([f"file://{src_bin}"], want_sha, dest_bin)
            self.assertTrue(used.startswith("file://"))
            self.assertTrue(sync_forgejo.cached_matches_sha(dest_bin, want_sha))
            self.assertFalse(sync_forgejo.cached_matches_sha(dest_bin, "0" * 64))


if __name__ == "__main__":
    unittest.main()
