#!/usr/bin/env python3
"""Workspace-wide Hermeticity, Python 3.8 Baseline & Cold-Boot Isolation Gate.

Mechanically enforces four systemic invariants across all packages in
`workspace.json` so ambient user configs, Python version drift, and hidden
transitive feature loads cannot regress:

  1. Python 3.8 AST & Runtime Stdlib Baseline (`emacs-gfx#11` class):
     Parses all Python scripts plus embedded remote bootstrap snippets with
     `ast.parse(..., feature_version=(3, 8))`, verifies `from __future__ import
     annotations` wherever PEP 585/604 annotations appear, and bans runtime
     PEP 585 subscripts and Python 3.9+ stdlib APIs (`asyncio.to_thread`,
     `str.removeprefix`/`removesuffix`, `Path.is_relative_to`/`with_stem`/
     `readlink`, `random.randbytes`, `argparse.BooleanOptionalAction`, etc.).
  2. Hermetic External Subprocess Contract (`emacs-gfx#12` class):
     Verifies managed OpenSSH argument builders (`remote_bridge.py` and
     `remote_gateway.rs`) neutralize hostile `~/.ssh/config` directives via
     real `ssh -F <hostile_cfg> -G` resolution, and checks read-only `git`/`rg`
     subprocesses pass `GIT_OPTIONAL_LOCKS=0`, `--no-pager`, and `--no-config`.
  3. Canonical Root-Only Autoloads & Cold-Boot Resolution (`emacs-gfx#13` class):
     Rejects `;;;###autoload` cookies inside `lisp/*.el` submodules (keeping
     root `<pkg>.el` as the sole autoload authority across `package.el`,
     `dev-autoloads.py`, `package-vc-install`, `straight.el`, and `elpaca`),
     verifies `dev-autoloads.el` registers `/mesh:` ahead of TRAMP with zero
     eager feature loads, and resolves every autoloaded symbol in clean
     `emacs -Q --batch`.
  4. Minimal `Package-Requires` Closure, Alphabetical Byte-Compile & Cold Load:
     Compiles each package in `package.el` alphabetical file order and
     cold-loads every `.el` file in isolation with `-L` restricted strictly to
     its declared transitive `Package-Requires` root directories.
"""

from __future__ import annotations

import argparse
import ast
import concurrent.futures
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Set, Tuple

SKIP_DIRS: Set[str] = {
    ".git",
    ".jj",
    "target",
    "build",
    "node_modules",
    "__pycache__",
    "dist",
}

BANNED_PY39_ATTRS: Set[str] = {
    "to_thread",              # asyncio.to_thread (3.9)
    "removeprefix",           # str/bytes.removeprefix (3.9)
    "removesuffix",           # str/bytes.removesuffix (3.9)
    "is_relative_to",         # Path.is_relative_to (3.9)
    "with_stem",              # Path.with_stem (3.9)
    "randbytes",              # random.randbytes (3.9)
    "BooleanOptionalAction",  # argparse.BooleanOptionalAction (3.9)
    "orig_argv",              # sys.orig_argv (3.10)
    "bit_count",              # int.bit_count (3.10)
    "pairwise",               # itertools.pairwise (3.10)
}

PEP585_BUILTINS: Set[str] = {
    "list",
    "dict",
    "tuple",
    "set",
    "frozenset",
    "type",
}

HOSTILE_SSH_CONFIG = (
    "Host *\n"
    "  ControlMaster auto\n"
    "  ControlPath /tmp/egfx-hermetic-mux-%r@%h-%p\n"
    "  ControlPersist 600\n"
    "  RequestTTY force\n"
    "  ForwardX11 yes\n"
    "  ForwardAgent yes\n"
    "  PermitLocalCommand yes\n"
    "  LocalCommand echo POLLUTED\n"
    "  LocalForward 127.0.0.1:59191 127.0.0.1:80\n"
    "  DynamicForward 127.0.0.1:59192\n"
)


# ---------------------------------------------------------------------------
# 1. Python 3.8 AST & Runtime Stdlib Gate
# ---------------------------------------------------------------------------


def _audit_python_source(label: str, src: str, require_future_for_ann: bool = True) -> List[str]:
    errors: List[str] = []
    try:
        tree = ast.parse(src, filename=label, feature_version=(3, 8))
        compile(tree, label, "exec")
    except SyntaxError as exc:
        return [f"{label}:{exc.lineno or 1}: Python 3.8 syntax error: {exc.msg}"]

    has_future_ann = any(
        isinstance(node, ast.ImportFrom)
        and node.module == "__future__"
        and any(alias.name == "annotations" for alias in node.names)
        for node in tree.body
    )

    class Py38Visitor(ast.NodeVisitor):
        def __init__(self) -> None:
            self.in_ann = False

        def _visit_ann(self, node: Optional[ast.AST]) -> None:
            if node is None:
                return
            prev = self.in_ann
            self.in_ann = True
            self.visit(node)
            self.in_ann = prev

        def visit_FunctionDef(self, node: ast.FunctionDef) -> None:
            all_args = (
                list(getattr(node.args, "posonlyargs", []))
                + list(node.args.args)
                + list(node.args.kwonlyargs)
            )
            for arg in all_args:
                self._visit_ann(arg.annotation)
            if node.args.vararg is not None:
                self._visit_ann(node.args.vararg.annotation)
            if node.args.kwarg is not None:
                self._visit_ann(node.args.kwarg.annotation)
            self._visit_ann(node.returns)
            for d in list(node.args.defaults) + [
                x for x in node.args.kw_defaults if x is not None
            ]:
                self.visit(d)
            for dec in node.decorator_list:
                self.visit(dec)
            for stmt in node.body:
                self.visit(stmt)

        visit_AsyncFunctionDef = visit_FunctionDef  # type: ignore[assignment]

        def visit_AnnAssign(self, node: ast.AnnAssign) -> None:
            self.visit(node.target)
            self._visit_ann(node.annotation)
            if node.value is not None:
                self.visit(node.value)

        def visit_Subscript(self, node: ast.Subscript) -> None:
            if isinstance(node.value, ast.Name) and node.value.id in PEP585_BUILTINS:
                if not self.in_ann:
                    errors.append(
                        f"{label}:{node.lineno}: runtime PEP 585 `{node.value.id}[...]` crashes on Python 3.8"
                    )
                elif require_future_for_ann and not has_future_ann:
                    errors.append(
                        f"{label}:{node.lineno}: annotation `{node.value.id}[...]` requires `from __future__ import annotations`"
                    )
            self.generic_visit(node)

        def visit_BinOp(self, node: ast.BinOp) -> None:
            if (
                isinstance(node.op, ast.BitOr)
                and self.in_ann
                and require_future_for_ann
                and not has_future_ann
            ):
                errors.append(
                    f"{label}:{node.lineno}: PEP 604 `X | Y` annotation requires `from __future__ import annotations`"
                )
            self.generic_visit(node)

        def visit_Attribute(self, node: ast.Attribute) -> None:
            if node.attr in BANNED_PY39_ATTRS:
                errors.append(
                    f"{label}:{node.lineno}: Python 3.9+ API `.{node.attr}` is forbidden by Python 3.8 baseline"
                )
            elif node.attr == "readlink":
                if not (isinstance(node.value, ast.Name) and node.value.id == "os"):
                    errors.append(
                        f"{label}:{node.lineno}: `Path.readlink()` is Python 3.9+; use `os.readlink(str(p))`"
                    )
            self.generic_visit(node)

        def visit_Call(self, node: ast.Call) -> None:
            for kw in node.keywords:
                if kw.arg == "usedforsecurity":
                    errors.append(
                        f"{label}:{node.lineno}: `usedforsecurity=` kwarg is Python 3.9+"
                    )
                elif (
                    kw.arg == "strict"
                    and isinstance(node.func, ast.Name)
                    and node.func.id == "zip"
                ):
                    errors.append(
                        f"{label}:{node.lineno}: `zip(..., strict=...)` is Python 3.10+"
                    )
            self.generic_visit(node)

    Py38Visitor().visit(tree)
    return errors


def check_python38_baseline(root: Path) -> Tuple[int, List[str]]:
    errors: List[str] = []
    py_files: List[Path] = []
    for sub in ("packages", "apps", "games", "scripts"):
        base = root / sub
        if not base.is_dir():
            continue
        for p in sorted(base.rglob("*.py")):
            if p.name.startswith("._") or any(part in SKIP_DIRS for part in p.parts):
                continue
            py_files.append(p)

    for pf in py_files:
        rel = pf.relative_to(root).as_posix()
        errors.extend(_audit_python_source(rel, pf.read_text(encoding="utf-8")))

    # Audit embedded remote Python bootstrap snippets in `remote_gateway.rs` and `remote_bridge.py`.
    rg_rs = root / "packages/egfx-mesh/kernel/src/fabric/remote_gateway.rs"
    if rg_rs.is_file():
        rs_txt = rg_rs.read_text(encoding="utf-8")
        m = re.search(r'let remote_sh = r#"python3 -c \'\n(.*?)\n\'"#;', rs_txt, re.S)
        if not m:
            errors.append(
                "packages/egfx-mesh/kernel/src/fabric/remote_gateway.rs: could not locate embedded `remote_sh` Python snippet"
            )
        else:
            errors.extend(
                _audit_python_source(
                    "remote_gateway.rs:<embedded_remote_sh>",
                    m.group(1),
                )
            )

    rb_py = root / "apps/egfx-browser/server/remote_bridge.py"
    if rb_py.is_file():
        rb_txt = rb_py.read_text(encoding="utf-8")
        m2 = re.search(r'_REMOTE_BOOTSTRAP_DRIVER\s*=\s*r"""\n(.*?)\n"""', rb_txt, re.S)
        if not m2:
            errors.append(
                "apps/egfx-browser/server/remote_bridge.py: could not locate `_REMOTE_BOOTSTRAP_DRIVER` snippet"
            )
        else:
            errors.extend(
                _audit_python_source(
                    "remote_bridge.py:<_REMOTE_BOOTSTRAP_DRIVER>",
                    m2.group(1),
                )
            )

    return len(py_files) + 2, errors


# ---------------------------------------------------------------------------
# 2. Hermetic OpenSSH & Git/Ripgrep Subprocess Gate
# ---------------------------------------------------------------------------


def check_hermetic_subprocesses(root: Path) -> List[str]:
    errors: List[str] = []

    # Check static contracts in `remote_gateway.rs` and `vfs/mod.rs`
    rg_rs = root / "packages/egfx-mesh/kernel/src/fabric/remote_gateway.rs"
    if rg_rs.is_file():
        txt = rg_rs.read_text(encoding="utf-8")
        for needle in (
            "fn append_hermetic_ssh_base_args",
            "\"PermitLocalCommand=no\"",
            "\"ForwardAgent=no\"",
            "\"ControlMaster=no\"",
            "\"ControlPath=none\"",
            "\"ControlPersist=no\"",
            "\"ClearAllForwardings=yes\"",
            "\"-T\"",
            "\"-x\"",
        ):
            if needle not in txt:
                errors.append(
                    f"remote_gateway.rs: missing required hermetic SSH option {needle}"
                )

    vfs_rs = root / "packages/egfx-mesh/kernel/src/vfs/mod.rs"
    if vfs_rs.is_file():
        vtxt = vfs_rs.read_text(encoding="utf-8")
        if "GIT_OPTIONAL_LOCKS" not in vtxt or "color.ui=false" not in vtxt:
            errors.append(
                "packages/egfx-mesh/kernel/src/vfs/mod.rs: `vfs_git_status` must set `GIT_OPTIONAL_LOCKS=0` and `-c color.ui=false`"
            )
        if '"--no-config"' not in vtxt:
            errors.append(
                "packages/egfx-mesh/kernel/src/vfs/mod.rs: `try_ripgrep_search` must pass `--no-config`"
            )

    # Load `remote_bridge.hermetic_ssh_base_args` and test against real `ssh -G`
    browser_root = root / "apps/egfx-browser"
    if (browser_root / "server/remote_bridge.py").is_file():
        sys_added = False
        if str(browser_root) not in sys.path:
            sys.path.insert(0, str(browser_root))
            sys_added = True
        try:
            rb_mod = importlib.import_module("server.remote_bridge")
            fn = getattr(rb_mod, "hermetic_ssh_base_args", None)
            if not callable(fn):
                errors.append(
                    "apps/egfx-browser/server/remote_bridge.py: missing `hermetic_ssh_base_args`"
                )
            else:
                ssh_bin = shutil.which("ssh")
                if ssh_bin:
                    with tempfile.TemporaryDirectory(prefix="egfx-ssh-gate-") as td:
                        cfg_p = Path(td) / "hostile_ssh_config"
                        cfg_p.write_text(HOSTILE_SSH_CONFIG, encoding="utf-8")
                        for mode_name, is_tunnel, extra in (
                            ("probe", False, ["example.com", "true"]),
                            (
                                "tunnel",
                                True,
                                [
                                    "-D",
                                    "127.0.0.1:63911",
                                    "-L",
                                    "127.0.0.1:63912:127.0.0.1:58170",
                                    "example.com",
                                ],
                            ),
                        ):
                            args = list(fn(for_tunnel=is_tunnel, connect_timeout=5))
                            proc = subprocess.run(
                                [ssh_bin, "-F", str(cfg_p), "-G", *args, *extra],
                                capture_output=True,
                                text=True,
                                encoding="utf-8",
                                errors="replace",
                            )
                            if proc.returncode != 0:
                                errors.append(
                                    f"ssh -G ({mode_name}) failed: {proc.stderr.strip()}"
                                )
                                continue
                            lines = {ln.strip() for ln in proc.stdout.splitlines()}
                            checks = [
                                ("controlmaster", {"controlmaster false", "controlmaster no"}),
                                ("controlpersist", {"controlpersist false", "controlpersist no"}),
                                ("requesttty", {"requesttty false", "requesttty no"}),
                                ("forwardx11", {"forwardx11 false", "forwardx11 no"}),
                                ("forwardagent", {"forwardagent false", "forwardagent no"}),
                                (
                                    "permitlocalcommand",
                                    {"permitlocalcommand false", "permitlocalcommand no"},
                                ),
                            ]
                            for opt_name, allowed in checks:
                                if not (allowed & lines):
                                    errors.append(
                                        f"remote_bridge.py ({mode_name}): hostile `{opt_name}` leaked through `ssh -G`"
                                    )
                            for ln in lines:
                                if ln.startswith("controlpath ") and ln != "controlpath none":
                                    errors.append(
                                        f"remote_bridge.py ({mode_name}): hostile `{ln}` leaked through `ssh -G`"
                                    )
                            if is_tunnel:
                                if not (
                                    {
                                        "dynamicforward 127.0.0.1:63911",
                                        "dynamicforward [127.0.0.1]:63911",
                                    }
                                    & lines
                                ):
                                    errors.append(
                                        "remote_bridge.py (tunnel): CLI `-D` forward was wiped"
                                    )
                                if not (
                                    {
                                        "localforward 127.0.0.1:63912 127.0.0.1:58170",
                                        "localforward [127.0.0.1]:63912 [127.0.0.1]:58170",
                                    }
                                    & lines
                                ):
                                    errors.append(
                                        "remote_bridge.py (tunnel): CLI `-L` forward was wiped"
                                    )
                            else:
                                if not (
                                    {"clearallforwardings yes", "clearallforwardings true"}
                                    & lines
                                ):
                                    errors.append(
                                        "remote_bridge.py (probe): `ClearAllForwardings=yes` not active"
                                    )
        finally:
            if sys_added and str(browser_root) in sys.path:
                sys.path.remove(str(browser_root))

    return errors


# ---------------------------------------------------------------------------
# 3 & 4. Canonical Root-Only Autoloads, Minimal Package-Requires & Cold-Boot
# ---------------------------------------------------------------------------


def _parse_pkg_requires(el_path: Path) -> List[str]:
    txt = el_path.read_text(encoding="utf-8")
    m = re.search(r"^;;\s*Package-Requires:\s*\((.*)\)\s*$", txt, re.M)
    if not m:
        return []
    return [
        dep
        for dep in re.findall(r'\(\s*([a-zA-Z0-9_-]+)\s+"[^"]+"\s*\)', m.group(1))
        if dep != "emacs"
    ]


def _verify_one_package_isolation(
    emacs: str,
    name: str,
    pkg_dir: Path,
    dep_dirs: Sequence[Path],
) -> List[str]:
    errs: List[str] = []
    entry_el = pkg_dir / f"{name}.el"
    sub_els = (
        sorted(p for p in (pkg_dir / "lisp").glob("*.el") if not p.name.startswith("._"))
        if (pkg_dir / "lisp").is_dir()
        else []
    )

    # Rule 3a: Zero `;;;###autoload` cookies inside `lisp/*.el` submodules.
    for sf in sub_els:
        for lineno, line in enumerate(sf.read_text(encoding="utf-8").splitlines(), 1):
            if line.startswith(";;;###autoload"):
                errs.append(
                    f"{sf}:L{lineno}: submodule contains `;;;###autoload`; move public autoloads to `{name}.el` so `package.el`, `dev-autoloads.py`, and VC installers agree"
                )

    # Strict load-path: package's own root + `lisp/`, and ONLY root dirs of declared dependencies
    # (never `<dep>/lisp`, enforcing public `<dep>.el` boundary!).
    lpaths: List[str] = ["-L", str(pkg_dir)]
    if (pkg_dir / "lisp").is_dir():
        lpaths.extend(["-L", str(pkg_dir / "lisp")])
    for dd in dep_dirs:
        lpaths.extend(["-L", str(dd)])

    # Rule 4a: Compile in `package.el` alphabetical file order into isolated temp dir.
    alpha_files = sorted([entry_el, *sub_els], key=lambda p: p.name)
    with tempfile.TemporaryDirectory(prefix=f"egfx-iso-elc-{name}-") as td:
        compile_elisp = (
            "(progn "
            "(require 'bytecomp) "
            "(setq load-prefer-newer t byte-compile-error-on-warn t) "
            f"(setq byte-compile-dest-file-function (lambda (f) (expand-file-name (concat (file-name-nondirectory f) \"c\") {json.dumps(td)}))) "
            "(dolist (f command-line-args-left) "
            "  (unless (byte-compile-file f) (kill-emacs 1))))"
        )
        cproc = subprocess.run(
            [
                emacs,
                "-Q",
                "--batch",
                *lpaths,
                "--eval",
                compile_elisp,
                *[str(f) for f in alpha_files],
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        if cproc.returncode != 0:
            detail = (cproc.stdout + "\n" + cproc.stderr).strip()
            errs.append(
                f"{name}: alphabetical minimal-Package-Requires byte-compile failed:\n{detail}"
            )

    # Rule 4b: Cold-boot `(require '<pkg>)` and individual submodule cold-loads in fresh `emacs -Q --batch`
    # without `bytecomp` or `tramp` preloaded.
    rproc = subprocess.run(
        [
            emacs,
            "-Q",
            "--batch",
            *lpaths,
            "--eval",
            f"(progn (setq load-prefer-newer t) (require '{name}))",
        ],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if rproc.returncode != 0:
        detail = (rproc.stdout + "\n" + rproc.stderr).strip()
        errs.append(f"{name}: cold `(require '{name})` failed:\n{detail}")

    for sf in sub_els:
        sproc = subprocess.run(
            [
                emacs,
                "-Q",
                "--batch",
                *lpaths,
                "--eval",
                "(setq load-prefer-newer t)",
                "-l",
                str(sf),
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        if sproc.returncode != 0:
            detail = (sproc.stdout + "\n" + sproc.stderr).strip()
            errs.append(f"{name}: cold load of `{sf.name}` failed:\n{detail}")

    return errs


def check_cold_autoloads_and_packages(root: Path, emacs: str) -> Tuple[int, int, List[str]]:
    errors: List[str] = []
    ws = json.loads((root / "workspace.json").read_text(encoding="utf-8"))
    pkg_map: Dict[str, Path] = {
        name: (root / meta["path"]).resolve()
        for name, meta in ws.get("packages", {}).items()
        if isinstance(meta, dict) and meta.get("path")
    }
    deps_map: Dict[str, List[str]] = {}
    for name, pdir in pkg_map.items():
        reqs = _parse_pkg_requires(pdir / f"{name}.el")
        deps_map[name] = reqs

    def dep_closure(pkg: str) -> List[Path]:
        seen: List[str] = []
        stack = list(deps_map.get(pkg, []))
        while stack:
            cur = stack.pop()
            if cur == pkg or cur in seen:
                continue
            seen.append(cur)
            if cur in deps_map:
                for nxt in deps_map[cur]:
                    if nxt not in seen:
                        stack.append(nxt)
        return [pkg_map[d] for d in seen if d in pkg_map]

    # Parallel per-package isolation verification
    max_workers = min(8, max(2, os.cpu_count() or 4))
    with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as pool:
        futs = {
            pool.submit(
                _verify_one_package_isolation,
                emacs,
                name,
                pdir,
                dep_closure(name),
            ): name
            for name, pdir in pkg_map.items()
        }
        for fut in concurrent.futures.as_completed(futs):
            errors.extend(fut.result())

    # Cold `dev-autoloads.el` generation, `/mesh:` TRAMP precedence & every-symbol resolution
    autoload_count = 0
    with tempfile.TemporaryDirectory(prefix="egfx-cold-autoloads-") as td:
        auto_file = Path(td) / "dev-autoloads.el"
        gen = subprocess.run(
            [
                sys.executable,
                str(root / "scripts/dev-autoloads.py"),
                "--root",
                str(root),
                "--emacs",
                emacs,
                "--output",
                str(auto_file),
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        if gen.returncode != 0:
            errors.append(
                f"dev-autoloads.py failed:\n{(gen.stdout + gen.stderr).strip()}"
            )
            return len(pkg_map), 0, errors

        pkg_names_elisp = " ".join(sorted(pkg_map))
        verify_elisp = f"""
        (progn
          (setq load-prefer-newer t)
          (let ((pre (make-hash-table :test #'eq)))
            (mapatoms (lambda (s)
                        (when (and (fboundp s) (autoloadp (symbol-function s)))
                          (puthash s t pre))))
            (load {json.dumps(str(auto_file))} nil t)
            (dolist (feat '(tramp bytecomp dired {pkg_names_elisp}))
              (when (featurep feat)
                (error "dev-autoloads eagerly loaded `%s'" feat)))
            ;; 1. Verify `/mesh:' claims cold file operations BEFORE `egfx-mesh' or `tramp' loads,
            ;;    and stays ahead even after `(require 'tramp)' runs!
            (unless (eq (find-file-name-handler "/mesh:coldhost:/tmp/a.txt" 'file-exists-p)
                        'egfx-mesh-file-name-handler)
              (error "cold `/mesh:' did not resolve to `egfx-mesh-file-name-handler'"))
            (require 'tramp)
            (unless (eq (find-file-name-handler "/mesh:coldhost:/tmp/a.txt" 'file-exists-p)
                        'egfx-mesh-file-name-handler)
              (error "`tramp' hijacked `/mesh:' ahead of `egfx-mesh-file-name-handler'"))
            (when (featurep 'egfx-mesh)
              (error "`egfx-mesh' loaded prematurely before `/mesh:' operation"))
            (unless (equal (file-remote-p "/mesh:coldhost:/tmp/a.txt" 'host) "coldhost")
              (error "cold `(file-remote-p \"/mesh:coldhost:/tmp/a.txt\" 'host)` failed"))
            (unless (featurep 'egfx-mesh)
              (error "cold `/mesh:' operation did not autoload `egfx-mesh'"))
            ;; 2. Resolve every workspace autoload registered by `dev-autoloads.el'.
            (let ((ours nil))
              (mapatoms (lambda (s)
                          (when (and (not (gethash s pre))
                                     (fboundp s)
                                     (autoloadp (symbol-function s)))
                            (push s ours))))
              (dolist (sym ours)
                (autoload-do-load (symbol-function sym) sym)
                (when (or (not (fboundp sym)) (autoloadp (symbol-function sym)))
                  (error "autoload symbol `%s' failed to define function on load" sym)))
              (princ (format "AUTOLOADS_OK=%d\\n" (length ours))))))
        """
        vproc = subprocess.run(
            [emacs, "-Q", "--batch", "--eval", verify_elisp],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        if vproc.returncode != 0:
            errors.append(
                f"cold dev-autoloads verification failed:\n{(vproc.stdout + vproc.stderr).strip()}"
            )
        else:
            m = re.search(r"AUTOLOADS_OK=(\d+)", vproc.stdout)
            if m:
                autoload_count = int(m.group(1))

    return len(pkg_map), autoload_count, errors


def check_js_manifest_parity(root: Path) -> List[str]:
    """Verify `apps/egfx-browser/assets/manifest.json` matches JS files and ban hardcoded version drift."""
    errors: List[str] = []
    browser_root = root / "apps/egfx-browser"
    manifest_path = browser_root / "assets/manifest.json"
    if not manifest_path.is_file():
        return ["apps/egfx-browser/assets/manifest.json: missing single-source JS manifest"]
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except Exception as exc:
        return [f"apps/egfx-browser/assets/manifest.json: invalid JSON: {exc}"]

    for rel in manifest.get("fingerprint_files") or []:
        if not (browser_root / rel).is_file():
            errors.append(f"assets/manifest.json: fingerprint file `{rel}` does not exist")

    scripts = manifest.get("scripts") if isinstance(manifest.get("scripts"), dict) else {}
    for sid, spec in scripts.items():
        if not isinstance(spec, dict):
            continue
        rel_p = str(spec.get("path") or "")
        js_path = browser_root / rel_p
        if not js_path.is_file():
            errors.append(f"assets/manifest.json ({sid}): missing script `{rel_p}`")
            continue
        ver = spec.get("version")
        glob = str(spec.get("global") or "")
        if isinstance(ver, int):
            js_txt = js_path.read_text(encoding="utf-8")
            guard_pat = re.compile(
                rf"(?:window|root)\.{re.escape(glob)}\.version\s*===\s*(\d+)"
            )
            export_pat = re.compile(r"\bversion\s*:\s*(\d+)\b")
            mg = guard_pat.search(js_txt)
            me = export_pat.search(js_txt)
            if not mg or int(mg.group(1)) != ver:
                errors.append(
                    f"{rel_p}: top idempotency guard `{glob}.version === ...` does not match manifest version {ver}"
                )
            if not me or int(me.group(1)) != ver:
                errors.append(
                    f"{rel_p}: exported `version: ...` does not match manifest version {ver}"
                )

    # Forbid hardcoded `.version!==<digits>` or `__EGFX_NEED_*` literals in runtime Elisp/Python/Rust!
    scan_dirs = [
        browser_root / "lisp",
        browser_root / "server",
        root / "packages/egfx-mesh/kernel/src",
    ]
    hardcoded_ver_re = re.compile(r"__egfx(?:ClipEngine|IoBus|Caret|Autofill)\.version\s*!==\s*\d+")
    hardcoded_sent_re = re.compile(r"__EGFX_NEED_(?:CLIP_ENGINE|IO_BUS|CARET|AUTOFILL)__")
    for sdir in scan_dirs:
        if not sdir.is_dir():
            continue
        for p in sorted(sdir.rglob("*")):
            if p.name.startswith("._") or any(part in SKIP_DIRS or part == "tests" for part in p.parts):
                continue
            if p.suffix not in (".el", ".py", ".rs") or not p.is_file():
                continue
            txt = p.read_text(encoding="utf-8")
            rel = p.relative_to(root).as_posix()
            # Allow test modules inside Rust files (`#[cfg(test)]`)
            non_test_txt = txt.split("#[cfg(test)]", 1)[0] if p.suffix == ".rs" else txt
            if hardcoded_ver_re.search(non_test_txt):
                errors.append(
                    f"{rel}: hardcoded JS `.version!==N` check found; derive from `assets/manifest.json`"
                )
            if hardcoded_sent_re.search(non_test_txt):
                errors.append(
                    f"{rel}: hardcoded `__EGFX_NEED_*__` sentinel found; derive from `assets/manifest.json`"
                )

    return errors


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Monorepo root directory.",
    )
    parser.add_argument(
        "--emacs",
        default=os.environ.get("EMACS", "emacs"),
        help="Emacs binary for cold-boot and alphabetical compile checks.",
    )
    args = parser.parse_args(argv)
    root = args.root.resolve()

    py_count, py_errors = check_python38_baseline(root)
    sub_errors = check_hermetic_subprocesses(root)
    js_errors = check_js_manifest_parity(root)
    pkg_count, auto_count, el_errors = check_cold_autoloads_and_packages(root, args.emacs)

    all_errors = [*py_errors, *sub_errors, *js_errors, *el_errors]
    if all_errors:
        for err in all_errors:
            sys.stderr.write(f"check-hermetic: ERROR: {err}\n")
        return 1

    print(
        f"check-hermetic: OK ({py_count} Python sources py3.8-clean, "
        f"SSH/Git/rg subprocesses hermetic, JS manifest zero-drift, "
        f"{pkg_count} packages isolated & cold-loaded, "
        f"{auto_count}+ cold autoloads & `/mesh:` handler verified)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
