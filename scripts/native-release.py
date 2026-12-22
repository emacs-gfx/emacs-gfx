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

BINARY_SUFFIX = {
    "darwin-arm64": "",
    "darwin-x86_64": "",
    "linux-x86_64": "",
    "linux-arm64": "",
    "windows-x86_64": ".exe",
}


def platform_suffix(spec: dict, plat: str) -> str:
    return BINARY_SUFFIX[plat] if spec.get("kind") == "binary" else PLATFORM_SUFFIX[plat]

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
        "include_manifests": ("egfx-mesh", "egfx-browser-host"),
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
    "egfx-browser-host": {
        "source_package": "egfx-browser",
        "module": "egfx-browser-host",
        "kind": "binary",
        "make_target": "host",
        "write_manifest": False,
        "version": "2",
        "repo": "emacs-gfx/egfx-browser",
        "description": "Standalone headless/floating native OS WebView host binary for egfx-browser (24/7 Keep Alive, --headless tabs, Semantic Watchers, and WebKit syscall fallback).",
        "platforms": ("darwin-arm64", "darwin-x86_64", "linux-x86_64", "linux-arm64", "windows-x86_64"),
        "smoke": "--version",
    },
    "egfx-audio": {
        "module": "egfx-audio-native",
        "version": "1",
        "repo": "emacs-gfx/egfx-audio",
        "description": "Zero-dependency OS-native low-latency streaming PCM & 32-voice BGM/SFX audio mixer (CoreAudio, WinMM waveOut, dlopen PulseAudio).",
        "platforms": ("darwin-arm64", "darwin-x86_64", "linux-x86_64", "linux-arm64", "windows-x86_64"),
        "smoke": (
            '(progn '
            '(unless (and (fboundp (quote egfx-audio--native-version)) (= (egfx-audio--native-version) 1)) '
            '  (error "egfx-audio--native-version expected 1")) '
            '(unless (fboundp (quote egfx-audio--native-status)) '
            '  (error "egfx-audio--native-status missing")))'
        ),
    },
    "egfx-retro": {
        "module": "egfx-retro-native",
        "version": "1",
        "repo": "emacs-gfx/egfx-games",
        "description": "Libretro console host dynamic module with 4-port Gamepad, rewind ring buffer, and shared egfx-audio sink.",
        "platforms": ("darwin-arm64", "darwin-x86_64", "linux-x86_64", "linux-arm64", "windows-x86_64"),
        "smoke": (
            '(progn '
            '(unless (and (fboundp (quote egfx-retro--native-available-p)) (egfx-retro--native-available-p)) '
            '  (error "egfx-retro--native-available-p failed")) '
            '(unless (fboundp (quote egfx-retro--native-register-egfx)) '
            '  (error "egfx-retro--native-register-egfx missing")))'
        ),
    },
    "egfx-doom": {
        "module": "egfx-doom-native",
        "version": "1",
        "repo": "emacs-gfx/egfx-games",
        "description": "Native 3D DOOM / Freedoom FPS provider over egfx ABI v3 with Pointer Lock, Gamepad, and DMX digital SFX.",
        "platforms": ("darwin-arm64", "darwin-x86_64", "linux-x86_64", "linux-arm64", "windows-x86_64"),
        "smoke": (
            '(progn '
            '(unless (and (fboundp (quote egfx-doom--native-available-p)) (egfx-doom--native-available-p)) '
            '  (error "egfx-doom--native-available-p failed")) '
            '(unless (fboundp (quote egfx-doom--native-register-egfx)) '
            '  (error "egfx-doom--native-register-egfx missing")))'
        ),
    },
    "egfx-tyrian": {
        "module": "egfx-tyrian-native",
        "version": "1",
        "repo": "emacs-gfx/egfx-games",
        "description": "Zero-SDL native OpenTyrian vertical shoot-'em-up provider over egfx ABI v3 with AdLib OPL2 FM music & digital SFX.",
        "platforms": ("darwin-arm64", "darwin-x86_64", "linux-x86_64", "linux-arm64", "windows-x86_64"),
        "smoke": (
            '(progn '
            '(unless (and (fboundp (quote egfx-tyrian--native-available-p)) (egfx-tyrian--native-available-p)) '
            '  (error "egfx-tyrian--native-available-p failed")) '
            '(unless (fboundp (quote egfx-tyrian--native-register-egfx)) '
            '  (error "egfx-tyrian--native-register-egfx missing")))'
        ),
    },
    "egfx-wgpu": {
        "module": "egfx-wgpu-native",
        "version": "2",
        "repo": "emacs-gfx/egfx-wgpu",
        "rust": True,
        "description": "Zero-copy Rust wgpu 2.0 direct-GPU provider (WGSL hot-reload, PNG textures, 2D sprite batch, 3D depth mesh, CRT/Bloom post-fx).",
        "platforms": ("darwin-arm64", "darwin-x86_64", "linux-x86_64", "linux-arm64", "windows-x86_64"),
        "smoke": (
            '(progn '
            '(unless (fboundp (quote egfx-wgpu--native-version)) '
            '  (error "egfx-wgpu--native-version missing")) '
            '(unless (fboundp (quote egfx-wgpu--native-register-egfx)) '
            '  (error "egfx-wgpu--native-register-egfx missing")))'
        ),
    },
    "egfx-bevy": {
        "module": "egfx-bevy-native",
        "version": "1",
        "repo": "emacs-gfx/egfx-games",
        "rust": True,
        "description": "Zero-copy Bevy 0.15 ECS 3D host prototype mounted on egfx via egfx-wgpu-core.",
        "platforms": ("darwin-arm64", "darwin-x86_64", "linux-x86_64", "linux-arm64", "windows-x86_64"),
        "smoke": (
            '(progn '
            '(unless (fboundp (quote egfx-bevy--native-version)) '
            '  (error "egfx-bevy--native-version missing")) '
            '(unless (fboundp (quote egfx-bevy--native-register-egfx)) '
            '  (error "egfx-bevy--native-register-egfx missing")))'
        ),
    },
    "egfx-mesh": {
        "module": "egfx-meshd",
        "kind": "binary",
        "version": "1",
        "repo": "emacs-gfx/emacs-gfx",
        "rust": True,
        "description": "Multi-machine Emacs Mesh Runtime daemon (P2P fabric, persistent GPU terminal PTY, /mesh: CAS VFS, Attention Inbox).",
        "platforms": ("darwin-arm64", "darwin-x86_64", "linux-x86_64", "linux-arm64", "windows-x86_64"),
        "smoke": "--version",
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
    emacs_root = os.environ.get("EMACS_ROOT", "").strip()
    if emacs_root:
        candidate = Path(emacs_root) / "include"
        if (candidate / "emacs-module.h").is_file():
            return str(candidate)
    expr = (
        '(let ((f (locate-file "emacs-module.h" '
        '(list (expand-file-name "../include" invocation-directory) '
        '(expand-file-name "../Resources/include" invocation-directory) '
        '(expand-file-name "../../../include" invocation-directory) '
        '(expand-file-name "../include" data-directory) '
        '(expand-file-name "../../../../include" data-directory) '
        '"/Applications/Emacs.app/Contents/Resources/include" '
        '"/opt/homebrew/include" "/ucrt64/include" "/mingw64/include" '
        '"/usr/local/include" "/usr/include")))) '
        '(when f (princ (directory-file-name (file-name-directory f)))))'
    )
    res = subprocess.run([emacs, "-Q", "--batch", "--eval", expr], capture_output=True, text=True, encoding="utf-8", errors="replace", check=True)
    inc = res.stdout.strip()
    if not inc or not (Path(inc) / "emacs-module.h").is_file():
        raise RuntimeError(f"Could not locate emacs-module.h via {emacs}")
    return inc


def verify_macos_arch(module_path: Path, expected_arch: str) -> None:
    """Verify built Mach-O binary matches expected_arch (catches silent arm64/x86_64 mixups)."""
    if sys.platform != "darwin":
        return
    lipo = shutil.which("lipo")
    if lipo:
        res = subprocess.run([lipo, "-archs", str(module_path)], capture_output=True, text=True, encoding="utf-8", errors="replace", check=False)
        if res.returncode != 0:
            raise RuntimeError(f"lipo -archs failed for {module_path}: {res.stderr.strip()}")
        actual_archs = res.stdout.strip().split()
        if actual_archs != [expected_arch]:
            raise RuntimeError(
                f"Mach-O architecture mismatch for {module_path.name}: "
                f"expected {expected_arch}, got {' '.join(actual_archs) or 'unknown'}"
            )
        return
    res = subprocess.run(["file", "-b", str(module_path)], capture_output=True, text=True, encoding="utf-8", errors="replace", check=False)
    if res.returncode != 0 or expected_arch not in res.stdout:
        raise RuntimeError(
            f"Mach-O architecture verification failed for {module_path.name}: "
            f"expected {expected_arch}, file reported: {res.stdout.strip()}"
        )


def smoke_verify(module_path: Path, package: str, emacs: str) -> None:
    spec = NATIVE_PACKAGES[package]
    if spec.get("kind") == "binary":
        res = subprocess.run(
            [str(module_path.resolve()), spec["smoke"]],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=30,
        )
        if res.returncode != 0 or spec["module"] not in (res.stdout + res.stderr):
            raise RuntimeError(f"Binary smoke test failed for {package} ({module_path}):\n{res.stdout}\n{res.stderr}")
        return
    expr = f'(progn (module-load {json.dumps(str(module_path.resolve()))}) {spec["smoke"]})'
    res = subprocess.run([emacs, "-Q", "--batch", "--eval", expr], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=30)
    if res.returncode != 0:
        raise RuntimeError(f"Smoke test failed for {package} ({module_path}):\n{res.stdout}\n{res.stderr}")


def windows_com_interop_smoke(output: Path, emacs: str, plat: str) -> None:
    """Verify Windows COM STA/MTA startup-order compatibility between egfx-core and egfx-browser-webview."""
    core_spec = NATIVE_PACKAGES["egfx"]
    wv_spec = NATIVE_PACKAGES["egfx-browser"]
    core_dll = output / "egfx" / core_spec["version"] / f"{core_spec['module']}-v{core_spec['version']}-{plat}.dll"
    wv_dll = output / "egfx-browser" / wv_spec["version"] / f"{wv_spec['module']}-v{wv_spec['version']}-{plat}.dll"
    if not (core_dll.is_file() and wv_dll.is_file()):
        return

    # 1. Joint Emacs Lisp main-thread load + DirectWrite measure + provider registration.
    joint_expr = (
        "(progn "
        f"(module-load {json.dumps(str(core_dll.resolve()))}) "
        f"(module-load {json.dumps(str(wv_dll.resolve()))}) "
        '(let ((m (egfx--native-measure-text "EGAF 你好" 14.0 "Segoe UI" 0))) '
        '  (unless (and (vectorp m) (> (aref m 0) 0.0) (> (aref m 1) 0.0)) '
        '    (error "egfx--native-measure-text returned invalid metrics: %S" m))) '
        '(unless (egfx-browser--native-register-egfx (egfx--native-abi-handle)) '
        '  (error "egfx-browser--native-register-egfx failed after text measure")))'
    )
    res = subprocess.run([emacs, "-Q", "--batch", "--eval", joint_expr], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=30)
    if res.returncode != 0:
        raise RuntimeError(f"Windows joint Emacs smoke test failed:\n{res.stdout}\n{res.stderr}")

    # 2. Native Win32 COM apartment & live WebView2 startup-order regression binary.
    test_src = workspace_layout.package_path(ROOT, "egfx-browser") / "native" / "tests" / "test_win32_com_interop.c"
    egfx_inc = workspace_layout.package_path(ROOT, "egfx") / "native" / "include"
    wv_inc = workspace_layout.package_path(ROOT, "egfx-browser") / "native"
    cc = os.environ.get("CC", "gcc")
    with tempfile.TemporaryDirectory(prefix="egfx-win32-com-smoke-") as tmp:
        exe = Path(tmp) / "test_win32_com_interop.exe"
        comp = subprocess.run(
            [
                cc, "-std=c11", "-Wall", "-Wextra", "-O2",
                f"-I{egfx_inc}", f"-I{wv_inc}",
                str(test_src), "-o", str(exe),
                "-luser32", "-lole32",
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=60,
        )
        if comp.returncode != 0 or not exe.is_file():
            raise RuntimeError(f"Failed to compile test_win32_com_interop.c:\n{comp.stdout}\n{comp.stderr}")
        run = subprocess.run(
            [str(exe), str(core_dll.resolve()), str(wv_dll.resolve())],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=90,
        )
        if run.returncode != 0:
            raise RuntimeError(
                f"Windows COM startup-order interop test failed (exit={run.returncode}):\n"
                f"{run.stdout}\n{run.stderr}"
            )
        print(run.stdout.strip())


def build_package(package: str, output: Path, emacs: str, arch: str | None = None,
                  portable: bool = True, skip_smoke: bool = False) -> dict:
    spec = NATIVE_PACKAGES[package]
    plat = host_platform(arch)
    native_plat = host_platform()
    cross = plat != native_plat
    if cross and sys.platform != "darwin":
        raise ValueError(f"Cross-compilation from {native_plat} to {plat} is only supported on macOS")

    source_pkg = spec.get("source_package", package)
    pkg_dir = workspace_layout.package_path(ROOT, source_pkg)
    is_binary = spec.get("kind") == "binary"
    native_src = pkg_dir / ("kernel" if (is_binary and spec.get("rust")) else "native")
    emacs_include = "" if is_binary else resolve_emacs_include(emacs)
    suffix = platform_suffix(spec, plat)
    module_name = spec["module"]
    version = spec["version"]
    out_filename = f"{module_name}-v{version}-{plat}{suffix}"
    dest = output / package / version / out_filename
    dest.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix=f"egfx-native-{package}-") as tmp:
        env = dict(os.environ)
        env["EMACS"] = emacs
        if emacs_include:
            env["EMACS_INCLUDE"] = emacs_include
        egfx_inc = str(workspace_layout.package_path(ROOT, "egfx") / "native" / "include")
        audio_dir = str(workspace_layout.package_path(ROOT, "egfx-audio") / "native")
        if is_binary and spec.get("rust"):
            built = Path(tmp) / f"{module_name}{suffix}"
            cargo_dir = (Path(tmp) / "cargo-target").as_posix()
            env["CARGO_TARGET_DIR"] = cargo_dir
            cmd = [
                "make", "-C", str(native_src), "PROFILE=release",
                f"CARGO_TARGET_DIR={cargo_dir}",
                f"DEST_BIN={built.as_posix()}",
            ]
            if arch and sys.platform == "darwin":
                cmd.append(f"ARCH={arch}")
            res = subprocess.run(cmd, env=env, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=600)
        elif spec.get("rust"):
            # Build in-tree so Cargo workspace/path deps resolve cleanly, with isolated target/obj dirs.
            work = native_src
            obj_dir = str(Path(tmp) / "obj")
            built = Path(tmp) / f"{module_name}{suffix}"
            env["CARGO_TARGET_DIR"] = str(Path(tmp) / "cargo-target")
            cmd = [
                "make", "-C", str(work), "PROFILE=portable",
                f"EMACS={emacs}",
                f"EMACS_INCLUDE={emacs_include}",
                f"EGFX_INCLUDE={egfx_inc}",
                f"CARGO_TARGET_DIR={env['CARGO_TARGET_DIR']}",
                f"OBJ_DIR={obj_dir}",
                f"MODULE={built}",
            ]
            if portable:
                cmd.append("PORTABLE=1")
            if arch and sys.platform == "darwin":
                cmd.append(f"ARCH={arch}")
            res = subprocess.run(cmd, env=env, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=600)
        else:
            work = Path(tmp) / "native"
            shutil.copytree(native_src, work, ignore=shutil.ignore_patterns("build", "target", "*.o", "*.so", "*.dylib", "*.dll"))
            cmd = [
                "make", "-C", str(work), "PROFILE=portable",
                f"EMACS={emacs}",
                f"EGFX_INCLUDE={egfx_inc}",
                f"EGFX_AUDIO_ROOT={audio_dir}",
            ]
            if emacs_include:
                cmd.append(f"EMACS_INCLUDE={emacs_include}")
            if portable:
                cmd.append("PORTABLE=1")
            if arch and sys.platform == "darwin":
                cmd.append(f"ARCH={arch}")
            if spec.get("make_target"):
                cmd.append(str(spec["make_target"]))
            res = subprocess.run(cmd, env=env, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=300)
            built = work / f"{module_name}{suffix}"
        if res.returncode != 0 or not built.is_file():
            raise RuntimeError(f"Native build failed for {package} ({plat}):\n{res.stdout}\n{res.stderr}")
        if sys.platform == "darwin":
            verify_macos_arch(built, plat.split("-", 1)[1])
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

    module_entries: dict[str, dict] = {}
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
        module_entries[pkg] = {
            "name": spec["module"],
            "version": ver,
            "description": spec["description"],
            "platforms": plat_map,
        }

    for pkg, entry in sorted(module_entries.items()):
        spec = NATIVE_PACKAGES[pkg]
        if not spec.get("write_manifest", True):
            continue
        modules = [entry]
        for extra_pkg in spec.get("include_manifests", ()):
            extra_entry = module_entries.get(extra_pkg)
            if extra_entry is None and NATIVE_PACKAGES[extra_pkg].get("write_manifest", True):
                extra_dst = workspace_layout.package_path(ROOT, extra_pkg) / "native" / "manifest.json"
                if extra_dst.is_file():
                    existing = json.loads(extra_dst.read_text(encoding="utf-8"))
                    if existing.get("modules"):
                        extra_entry = existing["modules"][0]
            if extra_entry is not None:
                modules.append(extra_entry)
        manifest = {
            "schema": 1,
            "package": pkg,
            "modules": modules,
        }
        if write_packages:
            dst = workspace_layout.package_path(ROOT, pkg) / "native" / "manifest.json"
            dst.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
            print(f"Wrote {dst}")


def sync_releases(write_packages: bool, check_only: bool) -> int:
    """Inspect or synchronize package native/manifest.json files against live GitHub Releases."""
    release_cache: dict[tuple[str, str], dict[str, dict]] = {}
    mismatches: list[str] = []
    updated = 0
    module_entries: dict[str, dict] = {}

    for pkg, spec in sorted(NATIVE_PACKAGES.items()):
        repo = spec["repo"]
        ver = spec["version"]
        tag = f"native-v{ver}"
        key = (repo, tag)
        if key not in release_cache:
            res = subprocess.run(
                ["gh", "release", "view", tag, "--repo", repo, "--json", "assets"],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                check=True,
            )
            assets = json.loads(res.stdout).get("assets", [])
            release_cache[key] = {a["name"]: a for a in assets if a.get("name")}
        assets_by_name = release_cache[key]

        plat_map: dict[str, dict] = {}
        for plat in sorted(spec["platforms"]):
            suffix = platform_suffix(spec, plat)
            fname = f"{spec['module']}-v{ver}-{plat}{suffix}"
            asset = assets_by_name.get(fname)
            if not asset:
                mismatches.append(f"{pkg} ({plat}): missing GitHub Release asset {repo}@{tag}/{fname}")
                continue
            raw_digest = str(asset.get("digest") or "")
            if not raw_digest.startswith("sha256:"):
                raise RuntimeError(f"Asset {repo}@{tag}/{fname} has no sha256 digest in GitHub API response")
            sha = raw_digest.split(":", 1)[1].lower()
            size = int(asset["size"])
            plat_map[plat] = {
                "file": fname,
                "urls": [f"https://github.com/{repo}/releases/download/{tag}/{fname}"],
                "sha256": sha,
                "size": size,
            }

        module_entries[pkg] = {
            "name": spec["module"],
            "version": ver,
            "description": spec["description"],
            "platforms": plat_map,
        }

    for pkg, spec in sorted(NATIVE_PACKAGES.items()):
        if not spec.get("write_manifest", True):
            continue
        repo = spec["repo"]
        tag = f"native-v{spec['version']}"
        modules = [module_entries[pkg]]
        for extra_pkg in spec.get("include_manifests", ()):
            extra_mod = module_entries.get(extra_pkg)
            if extra_mod and extra_mod.get("platforms"):
                modules.append(extra_mod)
        manifest = {
            "schema": 1,
            "package": pkg,
            "modules": modules,
        }
        dst = workspace_layout.package_path(ROOT, pkg) / "native" / "manifest.json"
        rendered = json.dumps(manifest, indent=2) + "\n"
        current = dst.read_text(encoding="utf-8") if dst.is_file() else ""
        if current != rendered:
            if check_only:
                mismatches.append(f"{dst.relative_to(ROOT)}: differs from live GitHub Release {repo}@{tag}")
            elif write_packages:
                dst.write_text(rendered, encoding="utf-8")
                updated += 1
                print(f"Synced {dst.relative_to(ROOT)} from {repo}@{tag}")
            else:
                print(f"[DIFF] {dst.relative_to(ROOT)} differs from {repo}@{tag}")
        else:
            print(f"OK {dst.relative_to(ROOT)} matches {repo}@{tag}")

    if mismatches:
        for msg in mismatches:
            print(f"ERROR: {msg}", file=sys.stderr)
        return 1
    if write_packages:
        print(f"Synced {updated} manifest file(s).")
    return 0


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

    p_sync = sub.add_parser("sync-releases")
    p_sync.add_argument("--write-packages", action="store_true")
    p_sync.add_argument("--check", action="store_true")

    args = parser.parse_args()
    if args.cmd == "build":
        for pkg in args.packages:
            rec = build_package(pkg, args.output, args.emacs, args.arch, skip_smoke=args.skip_smoke)
            print(f"Built {rec['package']} ({rec['platform']}): {rec['file']} [{rec['sha256'][:12]}]")
        plat = host_platform(args.arch)
        if not args.skip_smoke and plat.startswith("windows-"):
            windows_com_interop_smoke(args.output, args.emacs, plat)
    elif args.cmd == "manifest":
        assemble_manifests(args.input, args.write_packages)
    elif args.cmd == "sync-releases":
        return sync_releases(write_packages=args.write_packages, check_only=args.check)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
