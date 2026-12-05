#!/usr/bin/env python3
"""Live GPU pixel regression verification runner for egfx.

Runs `scripts/egfx-gpu-verify.el` inside a full-configuration graphical Emacs
instance on macOS (Metal via `pi-skill eac`) or Linux (Vulkan via isolated
`emacs --daemon` + `make-frame-on-display`, locally or over `pi-skill
ssh-connect`).
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import shlex
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import zlib

EXCLUDED_SUFFIXES = frozenset({
    ".dylib", ".so", ".dll", ".o", ".elc", ".eln", ".pyc",
})
EXCLUDED_DIR_NAMES = frozenset({"__pycache__", ".git", ".jj"})


def elisp_str(value: str) -> str:
    """Return an Elisp double-quoted string literal for VALUE."""
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


# ---------------------------------------------------------------------------
# Minimal S-expression parser for Elisp plist results
# ---------------------------------------------------------------------------

class _Sym(str):
    """Distinct type for parsed Elisp symbols."""


def _tokenize_sexp(text: str) -> list[tuple[str, str]]:
    tokens: list[tuple[str, str]] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch in " \t\r\n\f":
            i += 1
        elif ch == ";":
            while i < n and text[i] != "\n":
                i += 1
        elif ch in "()":
            tokens.append((ch, ch))
            i += 1
        elif ch == '"':
            buf: list[str] = []
            i += 1
            while i < n and text[i] != '"':
                if text[i] == "\\" and i + 1 < n:
                    nxt = text[i + 1]
                    if nxt == "n":
                        buf.append("\n")
                    elif nxt == "t":
                        buf.append("\t")
                    elif nxt == "r":
                        buf.append("\r")
                    else:
                        buf.append(nxt)
                    i += 2
                else:
                    buf.append(text[i])
                    i += 1
            if i < n and text[i] == '"':
                i += 1
            tokens.append(("str", "".join(buf)))
        else:
            start = i
            while i < n and text[i] not in ' \t\r\n\f()";':
                i += 1
            tokens.append(("atom", text[start:i]))
    return tokens


def _parse_sexp_forms(text: str) -> list[object]:
    tokens = _tokenize_sexp(text)
    pos = 0
    n = len(tokens)

    def parse_one() -> object:
        nonlocal pos
        if pos >= n:
            raise ValueError("Unexpected end of S-expression")
        kind, val = tokens[pos]
        pos += 1
        if kind == "(":
            items: list[object] = []
            while pos < n and tokens[pos][0] != ")":
                items.append(parse_one())
            if pos >= n or tokens[pos][0] != ")":
                raise ValueError("Unterminated S-expression list")
            pos += 1
            return items
        if kind == ")":
            raise ValueError("Unexpected ')'")
        if kind == "str":
            return val
        # Atom: int, float, or symbol.
        try:
            return int(val)
        except ValueError:
            pass
        try:
            return float(val)
        except ValueError:
            pass
        return _Sym(val)

    forms: list[object] = []
    while pos < n:
        forms.append(parse_one())
    return forms


def _plist_to_dict(seq: object) -> dict[str, object]:
    if not isinstance(seq, list) or len(seq) % 2 != 0:
        raise ValueError(f"Expected even-length Elisp plist, got: {seq!r}")
    out: dict[str, object] = {}
    for idx in range(0, len(seq), 2):
        key = seq[idx]
        if not isinstance(key, _Sym) or not key.startswith(":"):
            raise ValueError(f"Expected keyword key in plist, got: {key!r}")
        out[str(key)] = seq[idx + 1]
    return out


def parse_verify_result(raw: str) -> dict[str, object]:
    """Extract and parse the `(:ok ... :gpu-api ... :failed ... :metrics ...)` plist."""
    forms = _parse_sexp_forms(raw)
    for form in reversed(forms):
        if isinstance(form, list) and len(form) >= 2 and isinstance(form[0], _Sym) and form[0] == ":ok":
            parsed = _plist_to_dict(form)
            metrics_raw = parsed.get(":metrics")
            if isinstance(metrics_raw, list):
                parsed[":metrics"] = _plist_to_dict(metrics_raw)
            elif metrics_raw == _Sym("nil"):
                parsed[":metrics"] = {}
            return parsed
    raise ValueError(f"Could not locate verifier result plist in output:\n{raw}")


# ---------------------------------------------------------------------------
# Pure-stdlib P6 PPM -> RGB8 PNG converter
# ---------------------------------------------------------------------------

def _png_chunk(tag: bytes, payload: bytes) -> bytes:
    return (
        struct.pack(">I", len(payload))
        + tag
        + payload
        + struct.pack(">I", zlib.crc32(tag + payload) & 0xFFFFFFFF)
    )


def ppm_to_png(ppm_path: Path, png_path: Path) -> tuple[int, int]:
    """Convert binary P6 RGB24 PPM at PPM_PATH to an 8-bit RGB PNG at PNG_PATH."""
    data = ppm_path.read_bytes()
    pos = 0
    n = len(data)

    def next_token() -> bytes:
        nonlocal pos
        while pos < n:
            b = data[pos]
            if b in b" \t\r\n":
                pos += 1
            elif b == ord("#"):
                while pos < n and data[pos] != ord("\n"):
                    pos += 1
            else:
                break
        start = pos
        while pos < n and data[pos] not in b" \t\r\n#":
            pos += 1
        return data[start:pos]

    magic = next_token()
    if magic != b"P6":
        raise ValueError(f"Expected P6 PPM magic, got {magic!r}")
    width = int(next_token())
    height = int(next_token())
    maxval = int(next_token())
    if maxval != 255 or width <= 0 or height <= 0:
        raise ValueError(f"Unsupported PPM header: {width}x{height} maxval={maxval}")
    if pos >= n or data[pos] not in b" \t\r\n":
        raise ValueError("Missing whitespace delimiter after PPM header")
    pos += 1
    expected = width * height * 3
    rgb = data[pos : pos + expected]
    if len(rgb) != expected:
        raise ValueError(f"Truncated PPM pixel payload: got {len(rgb)}, expected {expected}")

    row_bytes = width * 3
    raw_scanlines = bytearray()
    for y in range(height):
        raw_scanlines.append(0)
        start = y * row_bytes
        raw_scanlines.extend(rgb[start : start + row_bytes])

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    png_bytes = (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", zlib.compress(bytes(raw_scanlines), level=6))
        + _png_chunk(b"IEND", b"")
    )
    png_path.parent.mkdir(parents=True, exist_ok=True)
    png_path.write_bytes(png_bytes)
    return width, height


# ---------------------------------------------------------------------------
# Subprocess and tarball helpers
# ---------------------------------------------------------------------------

def run_cmd(
    cmd: list[str],
    *,
    cwd: Path | None = None,
    input_text: str | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 180,
    check: bool = True,
) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        input=input_text,
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )
    if check and proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip()
        raise RuntimeError(
            f"Command failed (rc={proc.returncode}): {' '.join(cmd)}"
            + (f"\n{detail}" if detail else "")
        )
    return proc


def pack_egfx_tarball(egfx_dir: Path, tar_path: Path) -> None:
    """Pack EGFX_DIR into TAR_PATH excluding build/binary artifacts."""
    with tarfile.open(tar_path, "w:gz") as tf:
        for root, dirs, files in os.walk(egfx_dir):
            rel_root = Path(root).relative_to(egfx_dir)
            pruned: list[str] = []
            for d in sorted(dirs):
                if d in EXCLUDED_DIR_NAMES:
                    continue
                if rel_root == Path("native") and d == "build":
                    continue
                pruned.append(d)
            dirs[:] = pruned
            for fname in sorted(files):
                if fname == ".DS_Store" or fname.startswith("._"):
                    continue
                fpath = Path(root) / fname
                if fpath.suffix.lower() in EXCLUDED_SUFFIXES:
                    continue
                arcname = fpath.relative_to(egfx_dir).as_posix()
                tf.add(fpath, arcname=arcname, recursive=False)


def _format_val(val: object) -> str:
    if isinstance(val, _Sym):
        return str(val)
    if isinstance(val, list):
        return "(" + " ".join(_format_val(x) for x in val) + ")"
    return repr(val)


def print_summary(
    *,
    target: str,
    result: dict[str, object],
    host: str | None = None,
    display: str | None = None,
    out_path: Path | None = None,
) -> bool:
    ok_sym = result.get(":ok")
    failed = result.get(":failed")
    gpu_api = result.get(":gpu-api")
    metrics = result.get(":metrics") if isinstance(result.get(":metrics"), dict) else {}

    ok = (ok_sym == _Sym("t")) and (failed == _Sym("nil") or failed == [])
    where = target if target == "macos" else f"{target} ({host}, DISPLAY={display})"
    status = "PASS" if ok else "FAIL"
    print(f"[egfx-gpu-verify] {status} target={where} gpu-api={gpu_api}")

    metric_keys = [
        ":canvas-size",
        ":backend",
        ":scale-factor",
        ":red-bleed",
        ":blue-cover",
        ":z-top-white",
        ":light-dark-ink",
        ":light-emoji-vivid",
        ":dark-white-ink",
        ":dark-emoji-vivid",
        ":poly-arm",
        ":poly-notch",
        ":donut-ring",
        ":donut-hole",
        ":tiff-bytes",
        ":camera-gen",
        ":camera-items",
        ":anim-done",
        ":anim-still-running",
        ":pixel-center",
        ":stress-cycles-ok",
        ":module-path",
    ]
    for key in metric_keys:
        if key in metrics:
            print(f"  {key[1:]}: {_format_val(metrics[key])}")

    if out_path is not None:
        print(f"  out: {out_path}")

    if isinstance(failed, list) and failed:
        print("  failures:")
        for item in failed:
            print(f"    - {item}")
    elif not ok and failed != _Sym("nil"):
        print(f"  failures: {failed!r}")
    return ok


# ---------------------------------------------------------------------------
# macOS (Metal via `pi-skill eac`)
# ---------------------------------------------------------------------------

def run_macos(egfx_dir: Path, args: argparse.Namespace) -> int:
    if not shutil.which("pi-skill"):
        raise RuntimeError("`pi-skill` not found in PATH")
    if not args.no_build:
        run_cmd(["make", "-C", str(egfx_dir / "native"), "PROFILE=portable"])

    inst_name = f"egfx-gpu-verify-{os.getpid()}"
    verify_el = (egfx_dir / "scripts" / "egfx-gpu-verify.el").resolve()
    has_workspace = (egfx_dir.parent.parent / "workspace.json").is_file()
    open_cmd = [
        "pi-skill", "eac", "instance", "open",
        "--name", inst_name,
        *(["--overlay-pkg", "egfx"] if has_workspace else ["--overlay", str(egfx_dir)]),
        "--wait", "30",
    ]
    eval_expr = (
        f"(progn\n"
        f"  (load-file {elisp_str(str(verify_el))})\n"
        f"  (egfx-gpu-verify-run (selected-frame) {args.stress} nil))\n"
    )
    out_path = Path(args.out).resolve() if args.out else None

    opened = False
    try:
        run_cmd(open_cmd, cwd=egfx_dir, timeout=60)
        opened = True
        proc = run_cmd(
            ["pi-skill", "eac", "--server", inst_name, "eval", "-"],
            input_text=eval_expr,
            timeout=180,
        )
        result = parse_verify_result(proc.stdout)

        if out_path is not None:
            out_path.parent.mkdir(parents=True, exist_ok=True)
            preview_opened = False
            try:
                run_cmd(
                    ["pi-skill", "eac", "--server", inst_name, "eval", "-"],
                    input_text="(egfx-gpu-verify-preview-open (selected-frame))\n",
                    timeout=60,
                )
                preview_opened = True
                run_cmd(
                    [
                        "pi-skill", "eac", "--server", inst_name,
                        "capture", "--frame", "selected", "--out", str(out_path),
                    ],
                    timeout=60,
                )
            finally:
                if preview_opened:
                    run_cmd(
                        ["pi-skill", "eac", "--server", inst_name, "eval", "-"],
                        input_text="(egfx-gpu-verify-preview-close)\n",
                        timeout=30,
                        check=False,
                    )
    finally:
        if opened:
            run_cmd(
                ["pi-skill", "eac", "instance", "close", "--name", inst_name],
                timeout=30,
                check=False,
            )

    ok = print_summary(target="macos", result=result, out_path=out_path)
    return 0 if ok else 1


# ---------------------------------------------------------------------------
# Linux (Vulkan via isolated full-config `emacs --daemon` + X11 frame)
# ---------------------------------------------------------------------------

def _linux_driver_elisp(
    egfx_root: str,
    display: str,
    stress: int,
    ppm_path: str | None,
) -> str:
    ppm_arg = elisp_str(ppm_path) if ppm_path else "nil"
    verify_el = f"{egfx_root}/scripts/egfx-gpu-verify.el"
    lisp_dir = f"{egfx_root}/lisp"
    return (
        f"(let ((load-path (cons {elisp_str(egfx_root)} (cons {elisp_str(lisp_dir)} load-path)))\n"
        f"      (load-prefer-newer t)\n"
        f"      (fr nil))\n"
        f"  (unwind-protect\n"
        f"      (progn\n"
        f"        (setq fr (make-frame-on-display {elisp_str(display)}\n"
        f"                                        '((width . 100)\n"
        f"                                          (height . 40)\n"
        f"                                          (no-focus-on-map . t)\n"
        f"                                          (inhibit-switch-frame . t))))\n"
        f"        (redisplay t)\n"
        f"        (sleep-for 0.2)\n"
        f"        (load-file {elisp_str(verify_el)})\n"
        f"        (egfx-gpu-verify-run fr {stress} {ppm_arg}))\n"
        f"    (when (and fr (frame-live-p fr))\n"
        f"      (delete-frame fr t))))"
    )


def run_linux_local(egfx_dir: Path, args: argparse.Namespace) -> int:
    if not args.no_build:
        run_cmd(["make", "-C", str(egfx_dir / "native"), "PROFILE=portable"])

    tag = f"egfx-gpu-verify-{os.getpid()}"
    out_path = Path(args.out).resolve() if args.out else None

    with tempfile.TemporaryDirectory(prefix="egfx-gpu-verify-") as tmp:
        tmp_dir = Path(tmp)
        ppm_path = str(tmp_dir / "snapshot.ppm") if out_path else None
        log_path = tmp_dir / "daemon.log"

        env = dict(os.environ)
        env["PATH"] = f"{Path.home() / '.local' / 'bin'}:/usr/local/bin:{env.get('PATH', '')}"
        env["DISPLAY"] = args.display
        env.setdefault("XAUTHORITY", str(Path.home() / ".Xauthority"))
        env["EMACSLOADPATH"] = f"{egfx_dir}:{egfx_dir / 'lisp'}:"

        driver = _linux_driver_elisp(str(egfx_dir), args.display, args.stress, ppm_path)
        daemon_started = False
        try:
            with open(log_path, "wb") as log_fh:
                proc = subprocess.run(
                    ["emacs", f"--daemon={tag}"],
                    env=env,
                    stdin=subprocess.DEVNULL,
                    stdout=log_fh,
                    stderr=subprocess.STDOUT,
                    timeout=90,
                    check=False,
                )
            if proc.returncode != 0:
                log_txt = log_path.read_text(encoding="utf-8", errors="replace")
                raise RuntimeError(f"Failed to start emacs --daemon={tag}:\n{log_txt}")
            daemon_started = True
            eval_proc = run_cmd(
                ["emacsclient", "-s", tag, "--eval", driver],
                env=env,
                timeout=180,
            )
            result = parse_verify_result(eval_proc.stdout)
            if out_path is not None and ppm_path and Path(ppm_path).is_file():
                ppm_to_png(Path(ppm_path), out_path)
        finally:
            if daemon_started:
                run_cmd(
                    ["emacsclient", "-s", tag, "--eval", "(kill-emacs)"],
                    env=env,
                    timeout=20,
                    check=False,
                )

    ok = print_summary(
        target="linux",
        result=result,
        host="local",
        display=args.display,
        out_path=out_path,
    )
    return 0 if ok else 1


def run_linux_remote(egfx_dir: Path, args: argparse.Namespace) -> int:
    if not shutil.which("pi-skill"):
        raise RuntimeError("`pi-skill` not found in PATH")

    tag = f"egfx-gpu-verify-{os.getpid()}"
    remote_dir = f"/tmp/{tag}"
    remote_tar = f"/tmp/{tag}.tar.gz"
    out_path = Path(args.out).resolve() if args.out else None
    remote_ppm = f"{remote_dir}/snapshot.ppm" if out_path else None

    def ssh_run(script: str, *, timeout: int = 180, check: bool = True) -> subprocess.CompletedProcess[str]:
        return run_cmd(
            ["pi-skill", "ssh-connect", "run", args.host, "--", "sh", "-c", script],
            timeout=timeout,
            check=check,
        )

    with tempfile.TemporaryDirectory(prefix="egfx-gpu-verify-") as tmp:
        tmp_dir = Path(tmp)
        local_tar = tmp_dir / f"{tag}.tar.gz"
        local_ppm = tmp_dir / "snapshot.ppm"
        pack_egfx_tarball(egfx_dir, local_tar)

        try:
            run_cmd(
                ["pi-skill", "ssh-connect", "put", str(local_tar), args.host, "--to", remote_tar],
                timeout=120,
            )
            ssh_run(
                f"set -eu; rm -rf {shlex.quote(remote_dir)} && "
                f"mkdir -p {shlex.quote(remote_dir)} && "
                f"tar -xzf {shlex.quote(remote_tar)} -C {shlex.quote(remote_dir)} && "
                f"rm -f {shlex.quote(remote_tar)}",
                timeout=60,
            )
            if not args.no_build:
                ssh_run(
                    'export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"; '
                    f"make -C {shlex.quote(remote_dir + '/native')} PROFILE=portable",
                    timeout=180,
                )

            driver = _linux_driver_elisp(remote_dir, args.display, args.stress, remote_ppm)
            log_path = f"{remote_dir}/daemon.log"
            loadpath = f"{remote_dir}:{remote_dir}/lisp:"
            run_script = (
                "set -eu\n"
                'export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"\n'
                f"export DISPLAY={shlex.quote(args.display)}\n"
                'export XAUTHORITY="${XAUTHORITY:-$HOME/.Xauthority}"\n'
                f"export EMACSLOADPATH={shlex.quote(loadpath)}\n"
                f"if ! emacs --daemon={shlex.quote(tag)} </dev/null >{shlex.quote(log_path)} 2>&1; then\n"
                f"  cat {shlex.quote(log_path)} >&2 || true\n"
                "  exit 1\n"
                "fi\n"
                f"emacsclient -s {shlex.quote(tag)} --eval {shlex.quote(driver)}\n"
            )
            eval_proc = ssh_run(run_script, timeout=180)
            result = parse_verify_result(eval_proc.stdout)

            if out_path is not None and remote_ppm is not None:
                run_cmd(
                    ["pi-skill", "ssh-connect", "get", remote_ppm, args.host, "--to", str(local_ppm)],
                    timeout=60,
                )
                ppm_to_png(local_ppm, out_path)
        finally:
            cleanup_script = (
                'export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"\n'
                f"emacsclient -s {shlex.quote(tag)} --eval '(kill-emacs)' >/dev/null 2>&1 || true\n"
                "sleep 0.2\n"
                "ps -eo pid=,comm=,args= | "
                f"awk -v pat={shlex.quote('--daemon=' + tag)} "
                "'$2 ~ /^emacs/ && index($0, pat) { print $1 }' | "
                "xargs -r kill 2>/dev/null || true\n"
                f"rm -rf {shlex.quote(remote_dir)} {shlex.quote(remote_tar)}\n"
            )
            ssh_run(cleanup_script, timeout=30, check=False)

    ok = print_summary(
        target="linux",
        result=result,
        host=args.host,
        display=args.display,
        out_path=out_path,
    )
    return 0 if ok else 1


def main(argv: list[str] | None = None) -> int:
    default_target = "macos" if sys.platform == "darwin" else "linux"
    parser = argparse.ArgumentParser(
        description="Run live GPU pixel regression checks for egfx.",
    )
    parser.add_argument(
        "--target",
        choices=("macos", "linux"),
        default=default_target,
        help=f"Target GPU platform (default: {default_target}).",
    )
    parser.add_argument(
        "--host",
        default="lightos",
        help="Target host for --target linux (default: lightos; 'local' runs without SSH).",
    )
    parser.add_argument(
        "--display",
        default=":0",
        help="X11 DISPLAY for --target linux (default: :0).",
    )
    parser.add_argument(
        "--stress",
        type=int,
        default=5,
        help="Number of rapid create/draw/destroy stress cycles (default: 5).",
    )
    parser.add_argument(
        "--out",
        default=None,
        help="Optional PNG output path (macOS live window capture; Linux PPM->PNG).",
    )
    parser.add_argument(
        "--no-build",
        action="store_true",
        help="Skip rebuilding native egfx-core library before verification.",
    )
    args = parser.parse_args(argv)
    egfx_dir = Path(__file__).resolve().parent.parent

    if args.target == "macos":
        return run_macos(egfx_dir, args)
    if args.host == "local":
        return run_linux_local(egfx_dir, args)
    return run_linux_remote(egfx_dir, args)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as exc:
        print(f"[egfx-gpu-verify] ERROR: {exc}", file=sys.stderr)
        raise SystemExit(1)
