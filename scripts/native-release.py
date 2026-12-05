#!/usr/bin/env python3
"""Build, smoke-test, and assemble prebuilt native module manifests for Emacs GFX."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import workspace_layout

PLATFORM_SUFFIX = {
    "darwin-arm64": ".dylib",
    "darwin-x86_64": ".dylib",
    "linux-x86_64": ".so",
    "linux-arm64": ".so",
    "windows-x86_64": ".dll",
}

NATIVE_PACKAGES = {
    "egfx": {
        "module": "egfx-core",
        "version": "3",
        "repo": "emacs-gfx/egfx",
        "description": "Cross-platform GPU compositor microkernel + GPU-less native child-view containers, 2D SDF vector, image decoding, and native text shaping (CoreText/ImageIO, dlopen Pango/GdkPixbuf, DirectWrite/WIC).",
        "platforms": ("darwin-arm64", "darwin-x86_64", "linux-x86_64", "linux-arm64", "windows-x86_64"),
        "smoke": (
            '(progn '
            '(unless (and (fboundp (quote egfx--native-version)) (= (egfx--native-version) 3)) '
            '  (error "egfx--native-version expected 3")) '
            '(unless (and (fboundp (quote egfx--native-abi-handle)) (user-ptrp (egfx--native-abi-handle))) '
            '  (error "egfx--native-abi-handle invalid")) '
            '(unless (fboundp (quote egfx--native-container-available-p)) '
            '  (error "egfx--native-container-available-p missing")) '
            '(unless (memq (quote egfx-2d) (egfx--native-providers)) '
            '  (error "egfx-2d provider missing: %S" (egfx--native-providers))))'
        ),
    },
    "egfx-browser": {
        "module": "egfx-browser-webview",
        "version": "2",
        "repo": "emacs-gfx/egfx-browser",
        "description": "Cross-platform native OS WebView provider for egfx-browser (macOS WKWebView, Linux dlopen WebKitGTK, Windows Edge WebView2).",
        "platforms": ("darwin-arm64", "darwin-x86_64", "linux-x86_64", "linux-arm64", "windows-x86_64"),
        "smoke": (
            '(progn '
            '(unless (fboundp (quote egfx-browser--native-available-p)) '
            '  (error "egfx-browser--native-available-p missing")) '
            '(unless (fboundp (quote egfx-browser--native-engine)) '
            '  (error "egfx-browser--native-engine missing")) '
            '(unless (fboundp (quote egfx-browser--native-register-egfx)) '
            '  (error "egfx-browser--native-register-egfx missing")))'
        ),
    },
}


def host_platform(arch: str | None = None) -> str:
    sys_name = sys.platform
    if sys_name == "darwin":
        os_tag = "darwin"
    elif sys_name.startswith("linux"):
        os_tag = "linux"
    elif sys_name in ("win32", "cygwin", "msys"):
        os_tag = "windows"
    else:
        raise ValueError(f"Unsupported OS: {sys_name}")
    raw_arch = (arch or platform.machine()).lower()
    if raw_arch in ("arm64", "aarch64"):
        arch_tag = "arm64"
    elif raw_arch in ("x86_64", "amd64", "x64"):
        arch_tag = "x86_64"
    else:
        raise ValueError(f"Unsupported architecture: {raw_arch}")
    return f"{os_tag}-{arch_tag}"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def resolve_emacs_include(emacs: str) -> str:
    expr = (
        '(let ((f (locate-file "emacs-module.h" '
        '(list (expand-file-name "../include" invocation-directory) '
        '(expand-file-name "../Resources/include" invocation-directory) '
        '(expand-file-name "../../../include" invocation-directory) '
        '(expand-file-name "../include" data-directory) '
        '"/Applications/Emacs.app/Contents/Resources/include" '
        '"/opt/homebrew/include" "/usr/local/include" "/usr/include")))) '
        '(when f (princ (directory-file-name (file-name-directory f)))))'
    )
    res = subprocess.run([emacs, "-Q", "--batch", "--eval", expr], capture_output=True, text=True, check=True)
    inc = res.stdout.strip()
    if not inc or not (Path(inc) / "emacs-module.h").is_file():
        raise RuntimeError(f"Could not locate emacs-module.h via {emacs}")
    return inc


def smoke_verify(module_path: Path, package: str, emacs: str) -> None:
    expr = f'(progn (module-load {json.dumps(str(module_path.resolve()))}) {NATIVE_PACKAGES[package]["smoke"]})'
    res = subprocess.run([emacs, "-Q", "--batch", "--eval", expr], capture_output=True, text=True, timeout=30)
    if res.returncode != 0:
        raise RuntimeError(f"Smoke test failed for {package} ({module_path}):\n{res.stdout}\n{res.stderr}")


def build_package(package: str, output: Path, emacs: str, arch: str | None = None,
                  portable: bool = True, skip_smoke: bool = False) -> dict:
    spec = NATIVE_PACKAGES[package]
    plat = host_platform(arch)
    native_plat = host_platform()
    cross = plat != native_plat
    if cross and sys.platform != "darwin":
        raise ValueError(f"Cross-compilation from {native_plat} to {plat} is only supported on macOS")

    pkg_dir = workspace_layout.package_path(ROOT, package)
    native_src = pkg_dir / "native"
    emacs_include = resolve_emacs_include(emacs)
    suffix = PLATFORM_SUFFIX[plat]
    module_name = spec["module"]
    version = spec["version"]
    out_filename = f"{module_name}-v{version}-{plat}{suffix}"
    dest = output / package / version / out_filename
    dest.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix=f"egfx-native-{package}-") as tmp:
        work = Path(tmp) / "native"
        shutil.copytree(native_src, work, ignore=shutil.ignore_patterns("build", "*.o", "*.so", "*.dylib", "*.dll"))
        env = dict(os.environ)
        env["EMACS"] = emacs
        env["EMACS_INCLUDE"] = emacs_include
        cmd = ["make", "-C", str(work), "PROFILE=portable",
               f"EMACS={emacs}", f"EMACS_INCLUDE={emacs_include}"]
        if package == "egfx-browser":
            egfx_inc = str(workspace_layout.package_path(ROOT, "egfx") / "native" / "include")
            cmd.append(f"EGFX_INCLUDE={egfx_inc}")
        if portable:
            cmd.append("PORTABLE=1")
        if arch and sys.platform == "darwin":
            cmd.append(f"ARCH={arch}")

        res = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=300)
        built = work / f"{module_name}{suffix}"
        if res.returncode != 0 or not built.is_file():
            raise RuntimeError(f"Native build failed for {package} ({plat}):\n{res.stdout}\n{res.stderr}")
        if not skip_smoke and not cross:
            smoke_verify(built, package, emacs)
        shutil.copyfile(built, dest)
        dest.chmod(0o755)

    record = {
        "package": package,
        "module": module_name,
        "version": version,
        "platform": plat,
        "file": out_filename,
        "path": f"{package}/{version}/{out_filename}",
        "sha256": sha256_file(dest),
        "size": dest.stat().st_size,
        "built_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    rec_dir = output / "records"
    rec_dir.mkdir(parents=True, exist_ok=True)
    (rec_dir / f"{package}-{module_name}-{plat}.json").write_text(
        json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return record


def assemble_manifests(input_dir: Path, write_packages: bool) -> None:
    rec_dir = input_dir / "records"
    by_pkg: dict[str, dict[str, dict]] = {}
    for rec_file in sorted(rec_dir.glob("*.json")):
        rec = json.loads(rec_file.read_text(encoding="utf-8"))
        by_pkg.setdefault(rec["package"], {})[rec["platform"]] = rec

    for pkg, platforms in sorted(by_pkg.items()):
        spec = NATIVE_PACKAGES[pkg]
        ver = spec["version"]
        plat_map = {}
        for plat, rec in sorted(platforms.items()):
            fname = rec["file"]
            plat_map[plat] = {
                "file": fname,
                "urls": [
                    f"https://github.com/{spec['repo']}/releases/download/native-v{ver}/{fname}",
                ],
                "sha256": rec["sha256"],
                "size": rec["size"],
            }
        manifest = {
            "schema": 1,
            "package": pkg,
            "modules": [
                {
                    "name": spec["module"],
                    "version": ver,
                    "description": spec["description"],
                    "platforms": plat_map,
                }
            ],
        }
        if write_packages:
            dst = workspace_layout.package_path(ROOT, pkg) / "native" / "manifest.json"
            dst.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
            print(f"Wrote {dst}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)
    p_build = sub.add_parser("build")
    p_build.add_argument("--output", type=Path, required=True)
    p_build.add_argument("--package", action="append", dest="packages", required=True)
    p_build.add_argument("--emacs", default="emacs")
    p_build.add_argument("--arch", default=None)
    p_build.add_argument("--skip-smoke", action="store_true")

    p_man = sub.add_parser("manifest")
    p_man.add_argument("--input", type=Path, required=True)
    p_man.add_argument("--write-packages", action="store_true")

    args = parser.parse_args()
    if args.cmd == "build":
        for pkg in args.packages:
            rec = build_package(pkg, args.output, args.emacs, args.arch, skip_smoke=args.skip_smoke)
            print(f"Built {rec['package']} ({rec['platform']}): {rec['file']} [{rec['sha256'][:12]}]")
    elif args.cmd == "manifest":
        assemble_manifests(args.input, args.write_packages)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
