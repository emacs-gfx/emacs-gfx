"""Supervisor and stdin/stdout NDJSON bridge for `native/egfx-browser-host`."""

from __future__ import annotations

import asyncio
import json
import os
import shutil
import sys
from pathlib import Path
from typing import Any, Callable

from .protocol import (
    ERR_INTERNAL,
    ERR_NOT_FOUND,
    ERR_TIMEOUT,
    RpcFail,
    encode_frame,
    load_asset_manifest,
    native_cache_dirs,
)


class WorkerBridge:
    """On-demand native WebView host process supervisor with idle auto-reap."""

    def __init__(
        self,
        app_root: Path,
        on_event: Callable[[dict[str, Any]], None],
        idle_sec: float | None = None,
    ) -> None:
        self.app_root = app_root.resolve()
        self.on_event = on_event
        env_idle = os.environ.get("EGFX_BROWSER_WORKER_IDLE_SEC")
        self.idle_sec = (
            float(env_idle)
            if env_idle
            else (idle_sec if idle_sec is not None else 30.0)
        )
        self.proc: asyncio.subprocess.Process | None = None
        self._reader_task: asyncio.Task[None] | None = None
        self._stderr_task: asyncio.Task[None] | None = None
        self._idle_handle: asyncio.TimerHandle | None = None
        self._start_lock = asyncio.Lock()
        self._seq = 0
        self._pending: dict[int, asyncio.Future[dict[str, Any]]] = {}
        self.active_tabs: set[str] = set()
        self._defuddle_cache: str | None = None
        self._clip_cache: str | None = None

    def binary_path(self) -> Path | None:
        exe = (
            "egfx-browser-host.exe"
            if sys.platform == "win32"
            else "egfx-browser-host"
        )
        candidates = [
            self.app_root / "native" / exe,
            self.app_root / "native" / "build" / exe,
            *(d / "egfx-browser-host" / "2" / exe for d in native_cache_dirs()),
            *(d / "egfx-browser" / "2" / exe for d in native_cache_dirs()),
        ]
        env_bin = os.environ.get("EGFX_BROWSER_HOST_BIN")
        if env_bin:
            candidates.insert(0, Path(env_bin).expanduser())
        for c in candidates:
            if c.is_file() and os.access(str(c), os.X_OK):
                return c
        return None

    def running(self) -> bool:
        return self.proc is not None and self.proc.returncode is None

    def _cancel_idle_timer(self) -> None:
        if self._idle_handle is not None:
            self._idle_handle.cancel()
            self._idle_handle = None

    def _arm_idle_timer_if_empty(self) -> None:
        self._cancel_idle_timer()
        if not self.active_tabs and self.running() and self.idle_sec > 0:
            loop = asyncio.get_running_loop()
            self._idle_handle = loop.call_later(
                self.idle_sec,
                lambda: asyncio.create_task(self.shutdown_if_idle()),
            )

    async def shutdown_if_idle(self) -> None:
        if not self.active_tabs:
            await self.stop()

    async def ensure_started(self) -> None:
        self._cancel_idle_timer()
        if self.running():
            return
        async with self._start_lock:
            if self.running():
                return
            bin_path = self.binary_path()
            if not bin_path:
                raise RpcFail(
                    ERR_NOT_FOUND,
                    "独立宿主二进制 egfx-browser-host 未构建",
                    "notfound",
                    hint=f"执行 make -C {self.app_root / 'native'} host 构建独立原生宿主",
                )
            cmd = [str(bin_path)]
            env = dict(os.environ)
            if (
                sys.platform.startswith("linux")
                and not env.get("DISPLAY")
                and not env.get("WAYLAND_DISPLAY")
            ):
                xvfb = shutil.which("xvfb-run")
                if xvfb:
                    cmd = [
                        xvfb,
                        "-a",
                        "-s",
                        "-screen 0 1440x900x24 -nolisten tcp",
                        str(bin_path),
                    ]
                    env.setdefault("WEBKIT_DISABLE_COMPOSITING_MODE", "1")
            self.proc = await asyncio.create_subprocess_exec(
                *cmd,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                env=env,
                limit=64 * 1024 * 1024,
            )
            self._reader_task = asyncio.create_task(self._read_stdout())
            self._stderr_task = asyncio.create_task(self._drain_stderr())

    async def _drain_stderr(self) -> None:
        assert self.proc and self.proc.stderr
        try:
            while True:
                line = await self.proc.stderr.readline()
                if not line:
                    break
        except Exception:
            pass

    async def _read_stdout(self) -> None:
        proc = self.proc
        if not proc or not proc.stdout:
            return
        try:
            while True:
                line = await proc.stdout.readline()
                if not line:
                    break
                text = line.decode("utf-8", errors="replace").strip()
                if not text:
                    continue
                try:
                    msg = json.loads(text)
                except Exception:
                    continue
                if not isinstance(msg, dict):
                    continue
                req_id = msg.get("id")
                if isinstance(req_id, int) and req_id in self._pending:
                    fut = self._pending.pop(req_id)
                    if not fut.done():
                        fut.set_result(msg)
                elif msg.get("event"):
                    ev_name = msg.get("event")
                    if ev_name in ("tab_destroyed", "window_closed"):
                        tid = msg.get("tab_id")
                        if isinstance(tid, str):
                            self.active_tabs.discard(tid)
                            self._arm_idle_timer_if_empty()
                    self.on_event(msg)
        finally:
            dead_tabs = list(self.active_tabs)
            self.active_tabs.clear()
            for req_id, fut in list(self._pending.items()):
                self._pending.pop(req_id, None)
                if not fut.done():
                    fut.set_exception(
                        RpcFail(ERR_INTERNAL, "egfx-browser-host 进程意外退出", "external")
                    )
            if dead_tabs:
                self.on_event({"event": "worker_exited", "tab_ids": dead_tabs})

    async def call(
        self, cmd: str, params: dict[str, Any], timeout: float = 15.0
    ) -> dict[str, Any]:
        await self.ensure_started()
        assert self.proc and self.proc.stdin
        self._seq += 1
        req_id = self._seq
        fut: asyncio.Future[dict[str, Any]] = (
            asyncio.get_running_loop().create_future()
        )
        self._pending[req_id] = fut
        frame = encode_frame({"id": req_id, "cmd": cmd, **params})
        self.proc.stdin.write(frame)
        await self.proc.stdin.drain()
        try:
            resp = await asyncio.wait_for(fut, timeout=timeout)
        except asyncio.TimeoutError as exc:
            self._pending.pop(req_id, None)
            raise RpcFail(
                ERR_TIMEOUT, f"worker 命令 {cmd} 超时 ({timeout}s)", "timeout"
            ) from exc
        if not resp.get("ok", False):
            raise RpcFail(
                ERR_INTERNAL,
                str(resp.get("error") or f"worker {cmd} 失败"),
                "external",
            )
        return resp

    async def spawn_tab(self, params: dict[str, Any]) -> dict[str, Any]:
        tid = str(params["tab_id"])
        self._cancel_idle_timer()
        req = dict(params)
        req["mode"] = str(req.get("mode") or "headless")
        resp = await self.call("spawn_tab", req, timeout=20.0)
        self.active_tabs.add(tid)
        return resp

    async def destroy_tab(self, tab_id: str) -> dict[str, Any]:
        if not self.running():
            self.active_tabs.discard(tab_id)
            return {"ok": True}
        resp = await self.call("destroy_tab", {"tab_id": tab_id}, timeout=10.0)
        self.active_tabs.discard(tab_id)
        self._arm_idle_timer_if_empty()
        return resp

    def _clip_spec(self) -> dict[str, Any]:
        manifest = load_asset_manifest(self.app_root)
        scripts = manifest.get("scripts") if isinstance(manifest.get("scripts"), dict) else {}
        spec = scripts.get("clip-engine")
        if not isinstance(spec, dict):
            raise RpcFail(ERR_INTERNAL, "assets/manifest.json 缺少 clip-engine 定义", "internal")
        return spec

    def _clip_bundle_js(self) -> str:
        if self._defuddle_cache is None:
            manifest = load_asset_manifest(self.app_root)
            scripts = manifest.get("scripts") if isinstance(manifest.get("scripts"), dict) else {}
            df_spec = scripts.get("defuddle") if isinstance(scripts.get("defuddle"), dict) else {}
            ce_spec = self._clip_spec()
            df = self.app_root / str(df_spec.get("path") or "assets/defuddle.js")
            ce = self.app_root / str(ce_spec.get("path") or "assets/egfx-clip-engine.js")
            df_glob = str(df_spec.get("global") or "Defuddle")
            ce_glob = str(ce_spec.get("global") or "__egfxClipEngine")
            ce_ver = int(ce_spec["version"])
            raw_df = df.read_text(encoding="utf-8") if df.is_file() else ""
            raw_ce = ce.read_text(encoding="utf-8") if ce.is_file() else ""
            self._defuddle_cache = (
                f"if(!window.{df_glob}){{(function(define,module,exports){{\n"
                + raw_df
                + "\n}).call(window,void 0,void 0,void 0);}\n"
                if raw_df
                else ""
            )
            self._clip_cache = (
                f"if(!window.{ce_glob}||window.{ce_glob}.version!=={ce_ver}){{\n"
                + raw_ce
                + "\n}\n"
                if raw_ce
                else ""
            )
        return (self._defuddle_cache or "") + "\n" + (self._clip_cache or "")

    async def extract_page(
        self,
        tab_id: str,
        fmt: str = "md",
        full_page: bool = True,
        timeout: float = 15.0,
    ) -> dict[str, Any]:
        mode = (
            "reader-emacs"
            if fmt == "reader"
            else ("clip-org" if fmt == "org" else "clip-md")
        )
        ce_spec = self._clip_spec()
        ce_glob = str(ce_spec.get("global") or "__egfxClipEngine")
        ce_ver = int(ce_spec["version"])
        sentinel = str(ce_spec["sentinel"])
        opts = json.dumps({"mode": mode, "fullPage": bool(full_page)})
        probe = (
            "(function(o){"
            f"if(!window.{ce_glob}||window.{ce_glob}.version!=={ce_ver})"
            f"return {json.dumps(sentinel)};"
            f"return window.{ce_glob}.run(o);"
            f"}})({opts})"
        )
        res = await self.call("eval_js", {"tab_id": tab_id, "script": probe}, timeout=timeout)
        raw = str(res.get("value") or "")
        if raw == sentinel:
            full_script = self._clip_bundle_js() + "\n" + probe
            res = await self.call(
                "eval_js", {"tab_id": tab_id, "script": full_script}, timeout=timeout
            )
            raw = str(res.get("value") or "")
        try:
            parsed = json.loads(raw) if raw else {}
        except Exception:
            parsed = {"ok": True, "text": raw, "markdown": raw}
        if isinstance(parsed, dict):
            if fmt == "text" and "text" not in parsed:
                parsed["text"] = parsed.get("markdown") or parsed.get("org") or ""
            return parsed
        return {"ok": True, "text": str(parsed), "markdown": str(parsed)}

    async def stop(self) -> None:
        self._cancel_idle_timer()
        proc = self.proc
        self.proc = None
        self.active_tabs.clear()
        if proc and proc.returncode is None:
            try:
                if proc.stdin:
                    proc.stdin.write(encode_frame({"id": 0, "cmd": "quit"}))
                    await proc.stdin.drain()
                    proc.stdin.close()
                await asyncio.wait_for(proc.wait(), timeout=2.0)
            except Exception:
                try:
                    proc.kill()
                    await proc.wait()
                except Exception:
                    pass
