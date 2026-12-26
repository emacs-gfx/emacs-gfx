#!/usr/bin/env python3
"""L3 Session & Control Broker (`egfx-browserd`) — NDJSON-RPC 2.0 dual-channel daemon."""

from __future__ import annotations

import argparse
import asyncio
import base64
import hmac
import html
import json
import mimetypes
import os
import random
import re
import secrets
import signal
import socket
import struct
import sys
import time
import urllib.request
from pathlib import Path
from typing import Any
from urllib.parse import quote, unquote, urlparse, urlunparse

# Allow running directly as `python3 apps/egfx-browser/server/egfx_browserd.py`
APP_ROOT = Path(__file__).resolve().parent.parent
if str(APP_ROOT) not in sys.path:
    sys.path.insert(0, str(APP_ROOT))

from server.p2p_transport import scan_listening_dev_ports, to_thread_compat  # noqa: E402
from server.protocol import (  # noqa: E402
    BROKER_PROTOCOL_REV,
    ERR_AUTH,
    ERR_BLOCKED,
    ERR_CONFLICT,
    ERR_INTERNAL,
    ERR_METHOD_NOT_FOUND,
    ERR_NOT_FOUND,
    ERR_TIMEOUT,
    ERR_USAGE,
    FALLBACK_ENGINE,
    RUST_KERNEL_INSTALL_HINT,
    RUST_KERNEL_ONLY_RPC_PREFIXES,
    SERVER_VERSION,
    EventRingBuffer,
    RpcFail,
    decode_frame,
    encode_frame,
    fallback_capabilities,
    gen_id,
    generate_token,
    has_local_desktop_gui,
    pid_alive,
    read_broker_info,
    resolve_default_store_dir,
    resolve_runtime_dir,
    server_code_fingerprint,
    write_broker_info,
)
from server.remote_bridge import (  # noqa: E402
    ManagedRemoteGateway,
    call_forwarded_remote_broker,
    disconnect_remote_tunnels,
    effective_proxy_for,
    fetch_remote_tabs_and_cookies_via_tunnel,
    load_live_remotes,
    public_remote_view,
    sanitize_remote_slug,
)
from server.store import BrowserStore  # noqa: E402
from server.worker_bridge import WorkerBridge  # noqa: E402


def _as_bool(val: Any, default: bool = False) -> bool:
    if val is None:
        return default
    if isinstance(val, bool):
        return val
    if isinstance(val, (int, float)):
        return val != 0
    if isinstance(val, str):
        return val.strip().lower() not in ("", "0", "false", "nil", "no", "off")
    return bool(val)


class ClientConn:
    """Single connected NDJSON-RPC client (Emacs GUI/TTY or CLI)."""

    def __init__(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        self.reader = reader
        self.writer = writer
        self.authenticated = False
        self.client_id = ""
        self.label = ""
        self.kind = "cli"
        self.host = socket.gethostname()
        self.pid = 0
        self.session_id = "default"
        self.remote_control = False
        self.subscribed = False
        self.topics: set[str] | None = None
        self.connected_at = time.time()
        self.last_seen = self.connected_at
        self._rev_seq = 0
        self.pending_calls: dict[str, asyncio.Future[dict[str, Any]]] = {}

    def send_nowait(self, obj: dict[str, Any]) -> None:
        if self.writer.is_closing():
            return
        try:
            self.writer.write(encode_frame(obj))
        except Exception:
            pass

    async def send(self, obj: dict[str, Any]) -> None:
        if self.writer.is_closing():
            return
        self.writer.write(encode_frame(obj))
        await self.writer.drain()

    def info_dict(self) -> dict[str, Any]:
        return {
            "client_id": self.client_id,
            "label": self.label,
            "kind": self.kind,
            "host": self.host,
            "pid": self.pid,
            "session_id": self.session_id,
            "remote_control": self.remote_control,
            "subscribed": self.subscribed,
            "connected_at": round(self.connected_at, 3),
        }


class RemotePeerSessionLink:
    """Persistent bidirectional NDJSON-RPC link federating a remote `egfx-browserd`."""

    def __init__(
        self,
        broker: BrowserBroker,
        gateway: ManagedRemoteGateway,
        *,
        needs_initial_reconcile: bool = False,
    ) -> None:
        self.broker = broker
        self.gateway = gateway
        self.local_host = socket.gethostname().split(".")[0] or "local"
        self.remote_client_id = f"rpeer_{self.local_host}_{os.getpid()}_{gateway.slug}"
        self.connected = False
        self.closed = False
        self._needs_initial_reconcile = needs_initial_reconcile

        self._reader: asyncio.StreamReader | None = None
        self._writer: asyncio.StreamWriter | None = None
        self._req_seq = 0
        self._pending: dict[int, asyncio.Future[dict[str, Any]]] = {}
        self._remote_epoch: tuple[Any, Any] | None = None
        self._last_remote_seq = 0
        self._applying_remote_event = False
        self._connected_ev = asyncio.Event()

        self._wake_ev = asyncio.Event()
        self._mirror_dirty = False
        self._mirror_timer: asyncio.TimerHandle | None = None
        self._pending_cookies: list[dict[str, Any]] = []
        self._pending_cookie_domains: set[str] = set()
        self._pending_storage: dict[str, tuple[dict[str, str], bool]] = {}
        self._presence_dirty = False
        self._task: asyncio.Task[None] = asyncio.create_task(self._run_loop())

    def _compute_presence(self) -> tuple[str, str, bool]:
        scoped = self.broker._app_clients(self.gateway.session_id)
        gui = scoped[0] if scoped else (self.broker._app_clients()[0] if self.broker._app_clients() else None)
        if gui is not None:
            lbl = f"{gui.label or gui.client_id}@{self.local_host}"
            return ("emacs-gui", lbl, bool(gui.remote_control))
        return ("cli", f"remote-peer@{self.local_host}", False)

    def wake(self) -> None:
        self._wake_ev.set()

    def schedule_presence_update(self) -> None:
        if self.closed:
            return
        self._presence_dirty = True
        self._wake_ev.set()

    def schedule_mirror_from_local(self, immediate: bool = False) -> None:
        if self.closed or self._applying_remote_event:
            return
        if self._mirror_timer is not None:
            self._mirror_timer.cancel()
            self._mirror_timer = None
        if immediate:
            self._mirror_dirty = True
            self._wake_ev.set()
        else:
            loop = asyncio.get_running_loop()
            self._mirror_timer = loop.call_later(0.10, self._mark_mirror_ready)

    def _mark_mirror_ready(self) -> None:
        self._mirror_timer = None
        self._mirror_dirty = True
        self._wake_ev.set()

    def enqueue_cookies(
        self,
        cookies: list[dict[str, Any]],
        active_domains: list[str] | None = None,
    ) -> None:
        if self.closed or (not cookies and not active_domains):
            return
        for dom in active_domains or []:
            d = str(dom or "").strip().lower().lstrip(".")
            if d:
                self._pending_cookie_domains.add(d)
                # Drop stale queued cookies for this domain before inserting fresh snapshot
                self._pending_cookies = [
                    c
                    for c in self._pending_cookies
                    if not self.broker._cookie_matches_domain(str(c.get("domain") or ""), d)
                ]
        by_key: dict[tuple[str, str, str], dict[str, Any]] = {
            (str(c.get("domain") or ""), str(c.get("path") or "/"), str(c.get("name") or "")): c
            for c in self._pending_cookies
            if isinstance(c, dict)
        }
        for ck in cookies:
            if isinstance(ck, dict) and ck.get("name"):
                k = (str(ck.get("domain") or ""), str(ck.get("path") or "/"), str(ck.get("name") or ""))
                by_key[k] = ck
        self._pending_cookies = list(by_key.values())
        self._wake_ev.set()

    def enqueue_storage(
        self,
        origin: str,
        items: dict[str, str],
        *,
        allow_empty: bool = False,
    ) -> None:
        if self.closed or not origin:
            return
        canon = self.broker._canonicalize_remote_url(self.gateway.slug, origin).rstrip("/")
        if not canon or (not items and not allow_empty):
            return
        self._pending_storage[canon] = (dict(items), bool(allow_empty))
        self._wake_ev.set()

    async def flush_pending(self, timeout: float = 4.0) -> None:
        """Flush any buffered local tab, cookie, or storage mutations to remote broker."""
        if self.closed:
            return
        if self._mirror_timer is not None:
            self._mirror_timer.cancel()
            self._mirror_timer = None
            self._mirror_dirty = True
        if not (self._mirror_dirty or self._pending_cookies or self._pending_cookie_domains or self._pending_storage):
            return
        if self.connected and self._writer is not None and not self._writer.is_closing():
            if self._mirror_dirty:
                self._mirror_dirty = False
                try:
                    await asyncio.wait_for(self._push_local_tabs_to_remote(), timeout=timeout)
                except Exception:
                    self._mirror_dirty = True
            if self._pending_cookies or self._pending_cookie_domains:
                batch = list(self._pending_cookies)
                doms = sorted(self._pending_cookie_domains)
                self._pending_cookies.clear()
                self._pending_cookie_domains.clear()
                try:
                    await asyncio.wait_for(
                        self._push_cookies_to_remote(batch, doms), timeout=timeout
                    )
                except RpcFail as exc:
                    if exc.code != ERR_USAGE:
                        self.enqueue_cookies(batch, doms)
                except Exception:
                    self.enqueue_cookies(batch, doms)
            if self._pending_storage:
                sbatch = dict(self._pending_storage)
                self._pending_storage.clear()
                try:
                    await asyncio.wait_for(
                        self._push_storage_to_remote(sbatch), timeout=timeout
                    )
                except RpcFail as exc:
                    if exc.code != ERR_USAGE:
                        for orig, (items, allow_e) in sbatch.items():
                            self.enqueue_storage(orig, items, allow_empty=allow_e)
                except Exception:
                    for orig, (items, allow_e) in sbatch.items():
                        self.enqueue_storage(orig, items, allow_empty=allow_e)
        elif (
            self.gateway.has_remote_broker
            and self.gateway.rpc_port > 0
            and self.gateway.remote_token
        ):
            # Fallback direct push if persistent event socket is mid-reconnect
            rpc_p = self.gateway.rpc_port
            rtok = self.gateway.remote_token
            rsid = self.gateway.remote_session_id
            if self._mirror_dirty:
                snap = self.broker.store.get_session(self.gateway.session_id)
                remote_tabs = self._build_remote_tabs_payload(snap.get("tabs") or [])
                act_tid = str(snap.get("active_tab_id") or "")
                try:
                    await to_thread_compat(
                        call_forwarded_remote_broker,
                        rpc_p,
                        rtok,
                        rsid,
                        "session.mirror_tabs",
                        {"session_id": rsid, "tabs": remote_tabs, "active_tab_id": act_tid},
                        timeout,
                    )
                    self._mirror_dirty = False
                except Exception:
                    pass
            if self._pending_cookies or self._pending_cookie_domains:
                batch = list(self._pending_cookies)
                doms = sorted(self._pending_cookie_domains)
                try:
                    await to_thread_compat(
                        call_forwarded_remote_broker,
                        rpc_p,
                        rtok,
                        rsid,
                        "cookies.sync",
                        {
                            "session_id": rsid,
                            "direction": "push",
                            "cookies": batch,
                            "active_domains": doms,
                        },
                        timeout,
                    )
                    self._pending_cookies.clear()
                    self._pending_cookie_domains.clear()
                except Exception:
                    pass
            if self._pending_storage:
                sbatch = dict(self._pending_storage)
                origins_map = {k: v[0] for k, v in sbatch.items()}
                allow_e = any(v[1] for v in sbatch.values())
                try:
                    await to_thread_compat(
                        call_forwarded_remote_broker,
                        rpc_p,
                        rtok,
                        rsid,
                        "storage.sync",
                        {
                            "session_id": rsid,
                            "direction": "push",
                            "origins": origins_map,
                            "allow_empty": allow_e,
                        },
                        timeout,
                    )
                    self._pending_storage.clear()
                except Exception:
                    pass

    async def stop(self) -> None:
        self.closed = True
        if self._mirror_timer is not None:
            self._mirror_timer.cancel()
            self._mirror_timer = None
        self._wake_ev.set()
        if not self._task.done():
            self._task.cancel()
            try:
                await self._task
            except (asyncio.CancelledError, Exception):
                pass
        await self._close_socket()

    async def _close_socket(self) -> None:
        self.connected = False
        self._connected_ev.clear()
        w = self._writer
        self._writer = None
        self._reader = None
        for fut in self._pending.values():
            if not fut.done():
                fut.set_exception(ConnectionError("Remote broker link disconnected"))
        self._pending.clear()
        if w is not None:
            try:
                w.close()
            except Exception:
                pass

    async def _rpc_call(
        self, method: str, params: dict[str, Any] | None = None, timeout: float = 7.0
    ) -> Any:
        w = self._writer
        if w is None or w.is_closing():
            raise ConnectionError("Remote peer link not connected")
        self._req_seq += 1
        rid = self._req_seq
        fut: asyncio.Future[dict[str, Any]] = asyncio.get_running_loop().create_future()
        self._pending[rid] = fut
        w.write(
            encode_frame(
                {
                    "jsonrpc": "2.0",
                    "id": rid,
                    "method": method,
                    "params": params or {},
                }
            )
        )
        await w.drain()
        try:
            msg = await asyncio.wait_for(fut, timeout=timeout)
        except asyncio.TimeoutError as exc:
            self._pending.pop(rid, None)
            raise TimeoutError(f"Remote RPC {method} timed out") from exc
        if msg.get("error"):
            err = msg["error"]
            raise RpcFail(
                int(err.get("code", ERR_INTERNAL)),
                str(err.get("message", "remote error")),
                "external",
            )
        return msg.get("result")

    async def call_remote(
        self, method: str, params: dict[str, Any] | None = None, timeout: float = 10.0
    ) -> Any:
        """Call remote broker over persistent P2P RPC stream (with tunnel fallback)."""
        if not self.connected and not self.closed:
            try:
                await asyncio.wait_for(
                    self._connected_ev.wait(), timeout=min(2.2, timeout * 0.5)
                )
            except asyncio.TimeoutError:
                pass
        if self.connected and self._writer is not None and not self._writer.is_closing():
            try:
                return await self._rpc_call(method, params, timeout=timeout)
            except (ConnectionError, EOFError, ValueError):
                pass
        if self.gateway.has_remote_broker and self.gateway.rpc_port and self.gateway.remote_token:
            return await to_thread_compat(
                call_forwarded_remote_broker,
                self.gateway.rpc_port,
                self.gateway.remote_token,
                self.gateway.remote_session_id,
                method,
                params or {},
                timeout,
            )
        raise RpcFail(ERR_NOT_FOUND, "远端浏览器服务未连接", "notfound")

    async def _run_loop(self) -> None:
        backoff = 0.4
        try:
            while not self.closed:
                if (
                    not self.gateway.has_remote_broker
                    or not self.gateway.rpc_port
                    or not self.gateway.remote_token
                ):
                    try:
                        await asyncio.wait_for(self._wake_ev.wait(), timeout=1.5)
                        self._wake_ev.clear()
                    except asyncio.TimeoutError:
                        pass
                    continue
                try:
                    r, w = await asyncio.wait_for(
                        asyncio.open_connection(
                            "127.0.0.1",
                            self.gateway.rpc_port,
                            limit=64 * 1024 * 1024,
                        ),
                        timeout=6.0,
                    )
                    self._reader = r
                    self._writer = w
                    reader_task = asyncio.create_task(self._reader_pump(r))
                    kind, lbl, rc = self._compute_presence()
                    hello_res = await self._rpc_call(
                        "client.hello",
                        {
                            "token": self.gateway.remote_token,
                            "client_id": self.remote_client_id,
                            "label": lbl,
                            "kind": kind,
                            "pid": os.getpid(),
                            "session_id": self.gateway.remote_session_id,
                            "remote_control": rc,
                        },
                        timeout=5.0,
                    )
                    epoch = (hello_res.get("pid"), hello_res.get("started_at"))
                    srv_seq = int(hello_res.get("latest_seq") or 0)
                    same_epoch = (
                        self._remote_epoch is not None
                        and self._remote_epoch == epoch
                        and 0 < self._last_remote_seq <= srv_seq
                    )
                    self._remote_epoch = epoch
                    if not same_epoch:
                        self._last_remote_seq = srv_seq
                    sub = await self._rpc_call(
                        "events.subscribe",
                        {"since_seq": self._last_remote_seq},
                        timeout=5.0,
                    )
                    self.connected = True
                    self._connected_ev.set()
                    backoff = 0.4

                    for ev in sub.get("replayed") or []:
                        if isinstance(ev, dict):
                            await self._handle_remote_event(ev)
                    if self._needs_initial_reconcile:
                        self._needs_initial_reconcile = False
                        await self._reconcile_after_offline_heal()
                    elif same_epoch and sub.get("resync_required"):
                        await self._pull_full_remote_tabs()

                    writer_task = asyncio.create_task(self._outbound_pump())
                    done, pending = await asyncio.wait(
                        {reader_task, writer_task}, return_when=asyncio.FIRST_COMPLETED
                    )
                    for task in pending:
                        task.cancel()
                    for task in done:
                        try:
                            task.result()
                        except Exception:
                            pass
                except asyncio.CancelledError:
                    raise
                except Exception:
                    pass
                finally:
                    await self._close_socket()

                if self.closed:
                    return
                try:
                    await asyncio.wait_for(self._wake_ev.wait(), timeout=backoff)
                    self._wake_ev.clear()
                except asyncio.TimeoutError:
                    backoff = min(5.0, backoff * 1.6)
        except asyncio.CancelledError:
            return

    async def _reader_pump(self, reader: asyncio.StreamReader) -> None:
        while not self.closed:
            line = await reader.readline()
            if not line:
                raise EOFError("Remote broker stream EOF")
            msg = decode_frame(line)
            if "method" not in msg and "id" in msg:
                rid = msg["id"]
                if isinstance(rid, int) and rid in self._pending:
                    fut = self._pending.pop(rid)
                    if not fut.done():
                        fut.set_result(msg)
                continue
            method = msg.get("method")
            if method == "event":
                params = msg.get("params")
                if isinstance(params, dict):
                    asyncio.create_task(self._handle_remote_event(params))
            elif method == "perform":
                call_id = msg.get("id")
                params = msg.get("params") if isinstance(msg.get("params"), dict) else {}
                asyncio.create_task(self._handle_remote_perform(call_id, params))

    async def _outbound_pump(self) -> None:
        last_hb = time.monotonic()
        while not self.closed and self.connected:
            if self._presence_dirty or (time.monotonic() - last_hb) >= 12.0:
                self._presence_dirty = False
                last_hb = time.monotonic()
                kind, lbl, rc = self._compute_presence()
                try:
                    await self._rpc_call(
                        "client.hello",
                        {
                            "token": self.gateway.remote_token,
                            "client_id": self.remote_client_id,
                            "label": lbl,
                            "kind": kind,
                            "pid": os.getpid(),
                            "session_id": self.gateway.remote_session_id,
                            "remote_control": rc,
                        },
                        timeout=4.0,
                    )
                except Exception:
                    break

            if self._mirror_dirty:
                self._mirror_dirty = False
                try:
                    await self._push_local_tabs_to_remote()
                except Exception:
                    self._mirror_dirty = True
                    break

            if self._pending_cookies or self._pending_cookie_domains:
                batch = list(self._pending_cookies)
                doms = sorted(self._pending_cookie_domains)
                self._pending_cookies.clear()
                self._pending_cookie_domains.clear()
                try:
                    await self._push_cookies_to_remote(batch, doms)
                except RpcFail as exc:
                    # Older pre-0.9.0 remote broker without `cookies.sync`: drop cleanly
                    if exc.code != ERR_USAGE:
                        self.enqueue_cookies(batch, doms)
                except Exception:
                    self.enqueue_cookies(batch, doms)
                    break

            if self._pending_storage:
                sbatch = dict(self._pending_storage)
                self._pending_storage.clear()
                try:
                    await self._push_storage_to_remote(sbatch)
                except RpcFail as exc:
                    if exc.code != ERR_USAGE:
                        for orig, (items, allow_e) in sbatch.items():
                            self.enqueue_storage(orig, items, allow_empty=allow_e)
                except Exception:
                    for orig, (items, allow_e) in sbatch.items():
                        self.enqueue_storage(orig, items, allow_empty=allow_e)
                    break

            try:
                await asyncio.wait_for(self._wake_ev.wait(), timeout=6.0)
                self._wake_ev.clear()
            except asyncio.TimeoutError:
                pass

    def _build_remote_tabs_payload(self, local_tabs: list[dict[str, Any]]) -> list[dict[str, Any]]:
        remote_tabs: list[dict[str, Any]] = []
        for t in local_tabs:
            cu = self.broker._canonicalize_remote_url(self.gateway.slug, str(t.get("url") or ""))
            if not cu or cu == "about:blank":
                continue
            rt = dict(t)
            rt["session_id"] = self.gateway.remote_session_id
            rt["profile"] = "default"
            rt["url"] = cu
            rt["host_mode"] = "embedded"
            rt["owner_client"] = ""
            if rt.get("history_json"):
                rt["history_json"] = self.broker._canonicalize_history_json(
                    self.gateway.slug, rt["history_json"]
                )
            remote_tabs.append(rt)
        return remote_tabs

    async def _push_local_tabs_to_remote(self) -> None:
        snap = self.broker.store.get_session(self.gateway.session_id)
        remote_tabs = self._build_remote_tabs_payload(snap.get("tabs") or [])
        act_tid = str(snap.get("active_tab_id") or "")
        try:
            await self._rpc_call(
                "session.mirror_tabs",
                {
                    "session_id": self.gateway.remote_session_id,
                    "tabs": remote_tabs,
                    "active_tab_id": act_tid,
                },
                timeout=6.0,
            )
            return
        except RpcFail as exc:
            if exc.code != ERR_USAGE:
                raise

        # Backward-compatibility fallback for pre-0.9.0 remote `egfx-browserd`
        rem_res = await self._rpc_call(
            "tab.list", {"session_id": self.gateway.remote_session_id}, timeout=5.0
        )
        cur_rem = rem_res.get("tabs") if isinstance(rem_res, dict) else []
        cur_rem = cur_rem if isinstance(cur_rem, list) else []
        rem_by_id = {str(x.get("tab_id")): x for x in cur_rem if isinstance(x, dict)}
        rem_urls = {str(x.get("url")) for x in cur_rem if isinstance(x, dict)}
        want_ids = {str(x.get("tab_id")) for x in remote_tabs}
        want_urls = {str(x.get("url")) for x in remote_tabs}
        for rtid, rx in rem_by_id.items():
            if rtid not in want_ids and str(rx.get("url")) not in want_urls:
                try:
                    await self._rpc_call(
                        "tab.close",
                        {"session_id": self.gateway.remote_session_id, "tab_id": rtid},
                        timeout=4.0,
                    )
                except Exception:
                    pass
        for rt in remote_tabs:
            if str(rt["tab_id"]) not in rem_by_id and str(rt["url"]) not in rem_urls:
                try:
                    await self._rpc_call(
                        "tab.open",
                        {
                            "session_id": self.gateway.remote_session_id,
                            "tab_id": rt["tab_id"],
                            "url": rt["url"],
                            "pin": bool(rt.get("pinned")),
                            "background": not bool(rt.get("active")),
                        },
                        timeout=5.0,
                    )
                except Exception:
                    pass

    async def _push_cookies_to_remote(
        self,
        cookies: list[dict[str, Any]],
        active_domains: list[str] | None = None,
    ) -> None:
        self.broker._merge_cookie_vault(
            self.gateway.session_id, cookies, active_domains=active_domains
        )
        await self._rpc_call(
            "cookies.sync",
            {
                "session_id": self.gateway.remote_session_id,
                "direction": "push",
                "cookies": cookies,
                "active_domains": active_domains or [],
            },
            timeout=6.0,
        )

    async def _push_storage_to_remote(
        self, batch: dict[str, tuple[dict[str, str], bool]]
    ) -> None:
        origins_map = {orig: items for orig, (items, _ae) in batch.items()}
        allow_e = any(ae for (_items, ae) in batch.values())
        self.broker._merge_storage_vault(
            self.gateway.session_id, origins_map, allow_empty=allow_e
        )
        await self._rpc_call(
            "storage.sync",
            {
                "session_id": self.gateway.remote_session_id,
                "direction": "push",
                "origins": origins_map,
                "allow_empty": allow_e,
            },
            timeout=6.0,
        )

    async def _reconcile_after_offline_heal(self) -> None:
        rsid = self.gateway.remote_session_id
        lsid = self.gateway.session_id
        try:
            pulled_ck = await self._rpc_call(
                "cookies.sync",
                {"session_id": rsid, "direction": "pull"},
                timeout=5.0,
            )
            cks = pulled_ck.get("cookies") if isinstance(pulled_ck, dict) else []
            if isinstance(cks, list) and cks:
                merged_cks = self.broker._merge_cookie_vault(lsid, cks)
                self.broker.publish_event(
                    "remote.cookies",
                    {
                        "session_id": lsid,
                        "profile": self.gateway.profile,
                        "cookies": merged_cks,
                    },
                )
        except Exception:
            pass
        try:
            pulled_st = await self._rpc_call(
                "storage.sync",
                {"session_id": rsid, "direction": "pull"},
                timeout=5.0,
            )
            origins = pulled_st.get("origins") if isinstance(pulled_st, dict) else {}
            if isinstance(origins, dict) and origins:
                mapped_origins = await self.broker._map_remote_storage_origins(
                    origins, lsid, self.gateway.profile
                )
                merged_st = self.broker._merge_storage_vault(lsid, mapped_origins)
                self.broker.publish_event(
                    "remote.storage",
                    {
                        "session_id": lsid,
                        "profile": self.gateway.profile,
                        "origins": merged_st,
                    },
                )
        except Exception:
            pass
        if not self._mirror_dirty:
            try:
                await self._pull_full_remote_tabs()
            except Exception:
                pass

    async def _pull_full_remote_tabs(self) -> None:
        res = await self._rpc_call(
            "tab.list", {"session_id": self.gateway.remote_session_id}, timeout=5.0
        )
        rtabs = res.get("tabs") if isinstance(res, dict) else []
        if not isinstance(rtabs, list):
            return
        self._applying_remote_event = True
        try:
            mapped: list[dict[str, Any]] = []
            for rt in rtabs:
                if not isinstance(rt, dict):
                    continue
                mapped.append(await self._map_remote_tab_to_local(rt))
            synced = self.broker.store.mirror_session_tabs(
                self.gateway.session_id, mapped, preserve_worker_tabs=False
            )
            self.broker.publish_event(
                "session.synced",
                {
                    "session_id": self.gateway.session_id,
                    "source_client": "remote-peer",
                    "tabs": synced,
                },
            )
        finally:
            self._applying_remote_event = False

    async def _map_remote_tab_to_local(self, rtab: dict[str, Any]) -> dict[str, Any]:
        u = await self.broker._ensure_remote_loopback_url(
            str(rtab.get("url") or ""), self.gateway.session_id, self.gateway.profile
        )
        out = dict(rtab)
        out["session_id"] = self.gateway.session_id
        out["profile"] = self.gateway.profile
        out["url"] = u
        out["host_mode"] = "embedded"
        out["owner_client"] = ""
        if out.get("history_json"):
            out["history_json"] = await self.broker._remap_remote_history_json(
                out["history_json"], self.gateway.session_id, self.gateway.profile
            )
        return out

    async def _handle_remote_event(self, ev: dict[str, Any]) -> None:
        seq = int(ev.get("seq") or 0)
        if seq > self._last_remote_seq:
            self._last_remote_seq = seq
        topic = str(ev.get("topic") or "")
        data = ev.get("data") if isinstance(ev.get("data"), dict) else {}
        if data.get("source_client") == self.remote_client_id:
            return
        rsid = self.gateway.remote_session_id
        lsid = self.gateway.session_id

        self._applying_remote_event = True
        try:
            if topic == "tab.opened":
                rtab = data.get("tab")
                if not isinstance(rtab, dict) or rtab.get("session_id") != rsid:
                    return
                mtab = await self._map_remote_tab_to_local(rtab)
                bg = bool(data.get("background", False))
                saved = self.broker.store.open_or_append_tab(
                    lsid,
                    mtab["url"],
                    tab_id=str(mtab.get("tab_id") or "") or None,
                    title=str(mtab.get("title") or ""),
                    profile=self.gateway.profile,
                    pinned=bool(mtab.get("pinned")),
                    active=not bg,
                    host_mode="embedded",
                    owner_client="",
                )
                self.broker.publish_event("tab.opened", {"tab": saved, "background": bg})

            elif topic == "tab.closed":
                if data.get("session_id") and data.get("session_id") != rsid:
                    return
                tid = str(data.get("tab_id") or "")
                if tid and self.broker.store.get_tab(tid):
                    self.broker.store.close_tab(tid)
                    self.broker.publish_event(
                        "tab.closed", {"tab_id": tid, "session_id": lsid}
                    )

            elif topic in ("tab.updated", "activity.changed"):
                rtab = data.get("tab")
                if not isinstance(rtab, dict) or rtab.get("session_id") != rsid:
                    return
                tid = str(rtab.get("tab_id") or "")
                if not tid or not self.broker.store.get_tab(tid):
                    return
                mtab = await self._map_remote_tab_to_local(rtab)
                updated = self.broker.store.update_tab(
                    tid,
                    url=mtab.get("url"),
                    title=mtab.get("title"),
                    pinned=bool(mtab.get("pinned")),
                    zoom=float(mtab.get("zoom") or 1.0),
                    muted=bool(mtab.get("muted")),
                    scroll_x=int(mtab.get("scroll_x") or 0),
                    scroll_y=int(mtab.get("scroll_y") or 0),
                    scroll_ratio=float(mtab.get("scroll_ratio") or 0.0),
                    act_state=str(mtab.get("act_state") or "idle"),
                    act_kind=str(mtab.get("act_kind") or ""),
                    act_msg=str(mtab.get("act_msg") or ""),
                    need_human=bool(mtab.get("need_human")),
                )
                if updated:
                    self.broker.publish_event(topic, {"tab": updated})

            elif topic == "activity.resolved":
                tid = str(data.get("tab_id") or "")
                if tid and self.broker.store.get_tab(tid):
                    updated = self.broker.store.update_tab(
                        tid, act_state="idle", act_kind="", act_msg="", need_human=False
                    )
                    if updated:
                        self.broker.publish_event(
                            "activity.resolved",
                            {
                                "tab_id": tid,
                                "resolved": True,
                                "url": updated["url"],
                                "title": updated["title"],
                            },
                        )

            elif topic == "session.synced":
                if data.get("session_id") != rsid:
                    return
                rtabs = data.get("tabs")
                if not isinstance(rtabs, list):
                    return
                mapped = []
                for rt in rtabs:
                    if isinstance(rt, dict):
                        mapped.append(await self._map_remote_tab_to_local(rt))
                synced = self.broker.store.mirror_session_tabs(
                    lsid, mapped, preserve_worker_tabs=False
                )
                self.broker.publish_event(
                    "session.synced",
                    {"session_id": lsid, "source_client": "remote-peer", "tabs": synced},
                )

            elif topic == "cookies.updated":
                if data.get("session_id") and data.get("session_id") != rsid:
                    return
                try:
                    pulled = await self._rpc_call(
                        "cookies.sync",
                        {"session_id": rsid, "direction": "pull"},
                        timeout=5.0,
                    )
                    cks = pulled.get("cookies") if isinstance(pulled, dict) else []
                    if isinstance(cks, list) and cks:
                        self.broker._merge_cookie_vault(lsid, cks)
                        self.broker.publish_event(
                            "remote.cookies",
                            {
                                "session_id": lsid,
                                "profile": self.gateway.profile,
                                "cookies": cks,
                            },
                        )
                except Exception:
                    pass

            elif topic == "storage.updated":
                if data.get("session_id") and data.get("session_id") != rsid:
                    return
                try:
                    pulled = await self._rpc_call(
                        "storage.sync",
                        {"session_id": rsid, "direction": "pull"},
                        timeout=5.0,
                    )
                    origins = pulled.get("origins") if isinstance(pulled, dict) else {}
                    if isinstance(origins, dict) and origins:
                        mapped_origins = await self.broker._map_remote_storage_origins(
                            origins, lsid, self.gateway.profile
                        )
                        self.broker._merge_storage_vault(
                            lsid, mapped_origins, allow_empty=True
                        )
                        self.broker.publish_event(
                            "remote.storage",
                            {
                                "session_id": lsid,
                                "profile": self.gateway.profile,
                                "origins": mapped_origins,
                            },
                        )
                except Exception:
                    pass

            elif topic == "download.updated":
                payload = dict(data)
                payload["host"] = self.gateway.host
                payload["slug"] = self.gateway.slug
                payload["session_id"] = lsid
                payload["profile"] = self.gateway.profile
                self.broker.publish_event("remote.download", payload)
        finally:
            self._applying_remote_event = False

    async def _handle_remote_perform(self, call_id: Any, params: dict[str, Any]) -> None:
        w = self._writer
        if w is None or w.is_closing():
            return
        tid = str(params.get("tab_id") or "").strip()
        action = str(params.get("action") or "")
        args = params.get("args") if isinstance(params.get("args"), dict) else {}
        lsid = self.gateway.session_id

        if tid and not self.broker.store.get_tab(tid):
            # Fallback to active tab in the federated local session if remote generated a fresh ID
            sess = self.broker.store.get_session(lsid)
            tid = str(sess.get("active_tab_id") or (sess["tabs"][-1]["tab_id"] if sess["tabs"] else ""))

        try:
            res = await self.broker._handle_client_perform(
                {
                    "session_id": lsid,
                    "tab_id": tid,
                    "action": action,
                    "args": args,
                    "timeout": 18.0,
                }
            )
            w.write(encode_frame({"jsonrpc": "2.0", "id": call_id, "result": res}))
            await w.drain()
        except RpcFail as exc:
            w.write(
                encode_frame(
                    {"jsonrpc": "2.0", "id": call_id, "error": exc.to_rpc_error()}
                )
            )
            await w.drain()
        except Exception as exc:
            err = RpcFail(ERR_INTERNAL, str(exc), "internal")
            w.write(
                encode_frame(
                    {"jsonrpc": "2.0", "id": call_id, "error": err.to_rpc_error()}
                )
            )
            await w.drain()


class BrowserBroker:
    """Dual-channel session & live-page broker coordinating Emacs, CLI, and Worker."""

    def __init__(self, runtime_dir: Path, store_dir: Path) -> None:
        self.runtime_dir = runtime_dir
        self.store = BrowserStore(store_dir)
        self.store.reset_orphaned_worker_tabs()
        self.token = generate_token()
        self.events = EventRingBuffer(capacity=1024)
        self.clients: dict[str, ClientConn] = {}
        self._all_conns: set[ClientConn] = set()
        self.prompts: dict[str, asyncio.Future[dict[str, Any]]] = {}
        self.worker = WorkerBridge(APP_ROOT, self._on_worker_event)
        self.started_at = time.time()
        self.code_fingerprint = server_code_fingerprint(APP_ROOT)
        self._server: asyncio.AbstractServer | None = None
        self._stop_event = asyncio.Event()
        self._watchdog_task: asyncio.Task[None] | None = None
        self.sock_path: Path | None = None
        self._sock_ino: int | None = None
        self.transport = "tcp" if sys.platform == "win32" else "unix"
        self.address_str = ""
        # `(slug, remote_port)` -> `(local_port, list[asyncio.AbstractServer])`
        # Bridges `127.0.0.1:<port>`, `[::1]:<port>`, and `localhost:<port>` through
        # local gateway because macOS `WKWebsiteDataStore` bypasses proxies for loopback.
        self._loopback_forwards: dict[tuple[str, int], tuple[int, list[asyncio.AbstractServer]]] = {}
        self._remote_gateways: dict[str, ManagedRemoteGateway] = {}
        self._remote_links: dict[str, RemotePeerSessionLink] = {}
        self._tab_load_events: dict[str, asyncio.Event] = {}
        self._tab_load_errors: dict[str, dict[str, Any]] = {}
        self._tab_boot_locks: dict[str, asyncio.Lock] = {}
        self._static_server: asyncio.AbstractServer | None = None
        self._static_port: int = 0
        self._static_mounts: dict[str, Path] = {}
        self._static_tokens_by_root: dict[str, str] = {}
        self._active_downloads: dict[str, dict[str, Any]] = {}

    @staticmethod
    def _cookie_matches_domain(cookie_domain: str, target_domain: str) -> bool:
        cd = cookie_domain.strip().lower().lstrip(".")
        td = target_domain.strip().lower().lstrip(".")
        if not cd or not td:
            return False
        return cd == td or cd.endswith("." + td) or td.endswith("." + cd)

    def _cookie_vault_path(self, session_id: str) -> Path:
        safe = sanitize_remote_slug(session_id.replace(":", "-"))
        return self.runtime_dir / f"cookies-{safe}.json"

    def _load_cookie_vault(self, session_id: str) -> list[dict[str, Any]]:
        vp = self._cookie_vault_path(session_id)
        if not vp.is_file():
            return []
        try:
            data = json.loads(vp.read_text(encoding="utf-8"))
            if not isinstance(data, list):
                return []
            now = time.time()
            return [
                ck
                for ck in data
                if isinstance(ck, dict)
                and ck.get("name")
                and not (0.0 < float(ck.get("expires") or 0.0) <= now)
            ]
        except Exception:
            return []

    def _merge_cookie_vault(
        self,
        session_id: str,
        incoming: list[dict[str, Any]],
        *,
        active_domains: list[str] | None = None,
    ) -> list[dict[str, Any]]:
        existing = self._load_cookie_vault(session_id)
        norm_doms = [
            str(d or "").strip().lower().lstrip(".")
            for d in (active_domains or [])
            if str(d or "").strip().lstrip(".")
        ]
        now = time.time()
        merged: dict[tuple[str, str, str], dict[str, Any]] = {}
        for ck in existing:
            if isinstance(ck, dict) and ck.get("name"):
                cdom = str(ck.get("domain") or "")
                if norm_doms and any(
                    self._cookie_matches_domain(cdom, d) for d in norm_doms
                ):
                    continue
                k = (cdom, str(ck.get("path") or "/"), str(ck.get("name") or ""))
                merged[k] = ck
        for ck in incoming:
            if isinstance(ck, dict) and ck.get("name"):
                k = (
                    str(ck.get("domain") or ""),
                    str(ck.get("path") or "/"),
                    str(ck.get("name") or ""),
                )
                exp = float(ck.get("expires") or 0.0)
                if 0.0 < exp <= now:
                    merged.pop(k, None)
                else:
                    merged[k] = ck
        out = list(merged.values())[-500:]
        vp = self._cookie_vault_path(session_id)
        tmp = self.runtime_dir / f".cookies.tmp.{os.getpid()}"
        fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.write(fd, json.dumps(out, ensure_ascii=False).encode("utf-8"))
        finally:
            os.close(fd)
        os.replace(str(tmp), str(vp))
        return out

    def _storage_vault_path(self, session_id: str) -> Path:
        safe = sanitize_remote_slug(session_id.replace(":", "-"))
        return self.runtime_dir / f"storage-{safe}.json"

    def _load_storage_vault(self, session_id: str) -> dict[str, dict[str, str]]:
        vp = self._storage_vault_path(session_id)
        if not vp.is_file():
            return {}
        try:
            data = json.loads(vp.read_text(encoding="utf-8"))
            if not isinstance(data, dict):
                return {}
            out: dict[str, dict[str, str]] = {}
            for orig, kv in data.items():
                if isinstance(orig, str) and orig.startswith(("http://", "https://")) and isinstance(kv, dict):
                    clean = {
                        str(k): str(v)
                        for k, v in kv.items()
                        if isinstance(k, str) and isinstance(v, str) and len(v) <= 32768
                    }
                    if clean:
                        out[orig.rstrip("/")] = clean
            return out
        except Exception:
            return {}

    def _merge_storage_vault(
        self,
        session_id: str,
        incoming: dict[str, Any],
        *,
        allow_empty: bool = False,
    ) -> dict[str, dict[str, str]]:
        merged = self._load_storage_vault(session_id)
        for raw_orig, raw_kv in (incoming or {}).items():
            if not isinstance(raw_orig, str) or not raw_orig.startswith(("http://", "https://")):
                continue
            orig = raw_orig.rstrip("/")
            if isinstance(raw_kv, dict):
                prev_kv = merged.get(orig) or {}
                clean: dict[str, str] = {}
                for k, v in list(raw_kv.items())[:128]:
                    if isinstance(k, str) and isinstance(v, str) and len(v) <= 32768:
                        clean[k] = v
                if clean:
                    if not allow_empty and isinstance(prev_kv, dict):
                        for pk, pv in prev_kv.items():
                            if (
                                isinstance(pk, str)
                                and pk.startswith("__egfx_ss__:")
                                and not pk.startswith("__egfx_ss__:__egfx_")
                                and pk not in clean
                                and len(clean) < 128
                            ):
                                clean[pk] = pv
                    merged[orig] = clean
                elif allow_empty:
                    merged.pop(orig, None)
        # Keep at most 200 most recent origins
        if len(merged) > 200:
            keys = list(merged.keys())[-200:]
            merged = {k: merged[k] for k in keys}
        vp = self._storage_vault_path(session_id)
        tmp = self.runtime_dir / f".storage.tmp.{os.getpid()}"
        fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.write(fd, json.dumps(merged, ensure_ascii=False).encode("utf-8"))
        finally:
            os.close(fd)
        os.replace(str(tmp), str(vp))
        return merged

    async def _map_remote_storage_origins(
        self,
        origins: dict[str, Any],
        session_id: str | None,
        profile: str | None,
    ) -> dict[str, dict[str, str]]:
        out: dict[str, dict[str, str]] = {}
        for orig, kv in (origins or {}).items():
            if not isinstance(orig, str) or not isinstance(kv, dict):
                continue
            mapped = (await self._ensure_remote_loopback_url(orig, session_id, profile)).rstrip("/")
            clean = {
                str(k): str(v)
                for k, v in kv.items()
                if isinstance(k, str) and isinstance(v, str) and len(v) <= 32768
            }
            if clean:
                out[mapped] = clean
        return out

    def _canonicalize_remote_url(self, slug: str, url: str) -> str:
        if not url or "://" not in url:
            return url
        parsed = urlparse(url)
        host = (parsed.hostname or "").lower()
        if host not in ("127.0.0.1", "localhost", "::1") or not parsed.port:
            return url
        for (k_slug, rport), (lport, _srv) in self._loopback_forwards.items():
            if k_slug == slug and lport == parsed.port and lport != rport:
                out_host = "localhost" if host == "localhost" else "127.0.0.1"
                return urlunparse(parsed._replace(netloc=f"{out_host}:{rport}"))
        return url

    def _canonicalize_history_json(self, slug: str, raw_hist: Any) -> str:
        try:
            items = json.loads(raw_hist) if isinstance(raw_hist, str) else raw_hist
        except Exception:
            return raw_hist if isinstance(raw_hist, str) else "[]"
        if not isinstance(items, list):
            return "[]"
        out: list[Any] = []
        for item in items:
            if isinstance(item, str) and item:
                out.append(self._canonicalize_remote_url(slug, item))
            elif isinstance(item, dict) and item.get("url"):
                ic = dict(item)
                ic["url"] = self._canonicalize_remote_url(slug, str(ic["url"]))
                out.append(ic)
        return json.dumps(out, ensure_ascii=False)

    async def _remap_remote_history_json(
        self, raw_hist: Any, session_id: str | None, profile: str | None
    ) -> str:
        try:
            items = json.loads(raw_hist) if isinstance(raw_hist, str) else raw_hist
        except Exception:
            return raw_hist if isinstance(raw_hist, str) else "[]"
        if not isinstance(items, list):
            return "[]"
        out: list[Any] = []
        for item in items:
            if isinstance(item, str) and item:
                out.append(
                    await self._ensure_remote_loopback_url(item, session_id, profile)
                )
            elif isinstance(item, dict) and item.get("url"):
                ic = dict(item)
                ic["url"] = await self._ensure_remote_loopback_url(
                    str(ic["url"]), session_id, profile
                )
                out.append(ic)
        return json.dumps(out, ensure_ascii=False)

    def _sync_remote_peer_presence(self) -> None:
        for link in self._remote_links.values():
            link.schedule_presence_update()

    def _schedule_remote_mirror_for_session(self, session_id: str) -> None:
        for slug, gw in self._remote_gateways.items():
            if gw.session_id == session_id and slug in self._remote_links:
                self._remote_links[slug].schedule_mirror_from_local()

    def _on_gateway_state_change(self, entry: dict[str, Any]) -> None:
        slug = str(entry.get("slug") or "")
        if entry.get("link_state") == "connected" and slug in self._remote_gateways:
            gw = self._remote_gateways[slug]
            if (
                slug not in self._remote_links
                and gw.has_remote_broker
                and gw.rpc_port > 0
                and gw.remote_token
            ):
                self._remote_links[slug] = RemotePeerSessionLink(
                    self, gw, needs_initial_reconcile=True
                )
        if slug in self._remote_links:
            entry["peer_federated"] = self._remote_links[slug].connected
        self.publish_event("remote.health", {"remote": public_remote_view(entry)})
        if entry.get("link_state") == "connected" and slug in self._remote_links:
            self._remote_links[slug].wake()

    def _on_gateway_ports_change(
        self, entry: dict[str, Any], added: list[dict[str, Any]]
    ) -> None:
        self.publish_event(
            "remote.ports_changed",
            {"remote": public_remote_view(entry), "added_ports": added},
        )

    def _internal_ports(self) -> set[int]:
        ports: set[int] = set()
        if self._static_port > 0:
            ports.add(self._static_port)
        if self.transport == "tcp" and ":" in self.address_str:
            try:
                ports.add(int(self.address_str.rsplit(":", 1)[1]))
            except ValueError:
                pass
        for gw in self._remote_gateways.values():
            for gp in (gw.socks_port, gw.rpc_port):
                if gp > 0:
                    ports.add(gp)
        return ports

    async def _call_remote_gateway_rpc(
        self,
        gw: ManagedRemoteGateway,
        method: str,
        params: dict[str, Any],
        timeout: float = 12.0,
    ) -> dict[str, Any]:
        link = self._remote_links.get(gw.slug)
        if link is not None and link.connected:
            res = await link._rpc_call(method, params, timeout=timeout)
            return res if isinstance(res, dict) else {"result": res}
        if gw.has_remote_broker and gw.rpc_port > 0 and gw.remote_token:
            res = await to_thread_compat(
                call_forwarded_remote_broker,
                gw.rpc_port,
                gw.remote_token,
                gw.remote_session_id,
                method,
                params,
                timeout,
            )
            return res if isinstance(res, dict) else {"result": res}
        raise RpcFail(
            ERR_NOT_FOUND,
            f"远端 {gw.host} 未运行 egfx-browserd 或当前处于离线模式",
            "notfound",
            hint="确保远端主机在线且已部署 egfx-browser",
        )

    @staticmethod
    def _extract_local_fs_candidate(raw: str, force_file: bool = False) -> Path | None:
        s = (raw or "").strip()
        if not s:
            return None
        if s.startswith("file://"):
            parsed = urlparse(s)
            p_str = unquote(parsed.path or "")
            if sys.platform == "win32" and re.match(r"^/[A-Za-z]:", p_str):
                p_str = p_str[1:]
            p = Path(p_str).expanduser()
            return p if p.exists() else None
        if force_file or s.startswith(("/", "~/", "./", "../")) or (
            sys.platform == "win32" and len(s) >= 3 and s[1:3] in (":\\", ":/")
        ):
            p = Path(s).expanduser()
            if p.exists():
                return p
        return None

    async def _ensure_static_server(self) -> int:
        if self._static_server is not None and self._static_port > 0:
            return self._static_port
        srv: asyncio.AbstractServer | None = None
        for _ in range(16):
            cand = random.randint(52000, 64900)
            try:
                srv = await asyncio.start_server(
                    self._handle_static_http, host="127.0.0.1", port=cand
                )
                break
            except OSError:
                continue
        if srv is None:
            srv = await asyncio.start_server(
                self._handle_static_http, host="127.0.0.1", port=0
            )
        self._static_server = srv
        self._static_port = int(srv.sockets[0].getsockname()[1])
        return self._static_port

    async def _mount_local_static_path(self, raw_path: str | Path) -> dict[str, Any]:
        target = (
            raw_path.expanduser().resolve()
            if isinstance(raw_path, Path)
            else (
                self._extract_local_fs_candidate(str(raw_path), force_file=True)
                or Path(str(raw_path)).expanduser()
            ).resolve()
        )
        if not target.exists():
            raise RpcFail(ERR_NOT_FOUND, f"本地文件或目录不存在: {target}", "notfound")
        port = await self._ensure_static_server()
        if target.is_dir():
            root_dir = target
            rel_entry = "index.html" if (target / "index.html").is_file() else ""
        else:
            root_dir = target.parent
            rel_entry = quote(target.name)
        rkey = str(root_dir)
        tok = self._static_tokens_by_root.get(rkey)
        if not tok:
            tok = secrets.token_hex(16)
            self._static_tokens_by_root[rkey] = tok
            self._static_mounts[tok] = root_dir
        url = f"http://127.0.0.1:{port}/s/{tok}/{rel_entry}"
        return {
            "url": url,
            "path": str(target),
            "name": target.name or str(target),
            "is_dir": target.is_dir(),
        }

    @staticmethod
    def _render_markdown_preview_html(title: str, md_text: str) -> bytes:
        esc_title = html.escape(title)
        esc_md = html.escape(md_text)
        doc = f"""<!doctype html><html><head><meta charset="utf-8">
<title>{esc_title}</title>
<style>
:root{{color-scheme:dark light;--bg:#11161d;--fg:#e6edf3;--muted:#8b949e;--card:#161b22;--bd:#30363d;--acc:#58a6ff}}
@media(prefers-color-scheme:light){{:root{{--bg:#ffffff;--fg:#1f2328;--muted:#59636e;--card:#f6f8fa;--bd:#d0d7de;--acc:#0969da}}}}
body{{margin:0;padding:32px 24px;background:var(--bg);color:var(--fg);font:16px/1.7 "PragmataPro","LXGW WenKai","霞鹜文楷","PingFang SC",sans-serif}}
.wrap{{max-width:860px;margin:0 auto}}
.bar{{display:flex;justify-content:space-between;align-items:center;padding-bottom:12px;margin-bottom:20px;border-bottom:1px solid var(--bd);color:var(--muted);font-size:14px}}
a{{color:var(--acc);text-decoration:none}}a:hover{{text-decoration:underline}}
pre,code{{font-family:"PragmataPro","LXGW WenKai Mono","霞鹜文楷等宽",ui-monospace,monospace}}
pre{{padding:16px;border-radius:10px;background:var(--card);border:1px solid var(--bd);overflow-x:auto;line-height:1.55;white-space:pre-wrap;word-break:break-word}}
</style></head><body><div class="wrap">
<div class="bar"><strong>{esc_title}</strong><a href="?raw=1">Raw Text</a></div>
<pre id="md-src">{esc_md}</pre>
</div></body></html>"""
        return doc.encode("utf-8")

    async def _handle_static_http(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        try:
            req_line = await asyncio.wait_for(reader.readline(), timeout=5.0)
            if not req_line:
                return
            parts = req_line.decode("latin-1", errors="replace").strip().split()
            if len(parts) < 2:
                return
            method, raw_target = parts[0].upper(), parts[1]
            headers: dict[str, str] = {}
            while True:
                hline = await asyncio.wait_for(reader.readline(), timeout=5.0)
                if not hline or hline in (b"\r\n", b"\n"):
                    break
                hs = hline.decode("latin-1", errors="replace").strip()
                if ":" in hs:
                    hk, hv = hs.split(":", 1)
                    headers[hk.strip().lower()] = hv.strip()

            async def _send_simple(code: int, status: str, ctype: str, body: bytes) -> None:
                hdr = (
                    f"HTTP/1.1 {code} {status}\r\n"
                    f"Content-Type: {ctype}\r\n"
                    f"Content-Length: {len(body)}\r\n"
                    "Cache-Control: no-cache\r\n"
                    "Connection: close\r\n\r\n"
                ).encode("latin-1")
                writer.write(hdr)
                if method != "HEAD" and body:
                    writer.write(body)
                await writer.drain()

            if method not in ("GET", "HEAD"):
                await _send_simple(405, "Method Not Allowed", "text/plain; charset=utf-8", b"Method Not Allowed")
                return

            parsed = urlparse(raw_target)
            segs = [s for s in parsed.path.split("/") if s]
            if len(segs) < 2 or segs[0] != "s":
                await _send_simple(404, "Not Found", "text/plain; charset=utf-8", b"Not Found")
                return
            tok = segs[1]
            root_dir = self._static_mounts.get(tok)
            if root_dir is None:
                await _send_simple(404, "Not Found", "text/plain; charset=utf-8", b"Expired Mount")
                return
            rel_decoded = "/".join(unquote(x) for x in segs[2:])
            cand = (root_dir / rel_decoded).resolve() if rel_decoded else root_dir.resolve()
            if cand != root_dir and root_dir not in cand.parents:
                await _send_simple(403, "Forbidden", "text/plain; charset=utf-8", b"Forbidden")
                return
            if not cand.exists():
                await _send_simple(404, "Not Found", "text/plain; charset=utf-8", b"File Not Found")
                return

            query = parsed.query or ""
            if cand.is_dir():
                idx_html = cand / "index.html"
                if idx_html.is_file() and "dir=1" not in query:
                    cand = idx_html
                else:
                    rows: list[str] = []
                    if cand != root_dir:
                        rows.append('<li><a href="../">../</a></li>')
                    for child in sorted(cand.iterdir(), key=lambda x: (not x.is_dir(), x.name.lower()))[:600]:
                        cname = child.name + ("/" if child.is_dir() else "")
                        href = quote(child.name) + ("/" if child.is_dir() else "")
                        sz = "" if child.is_dir() else f" <span style='opacity:.6'>({child.stat().st_size} B)</span>"
                        rows.append(f'<li><a href="{href}">{html.escape(cname)}</a>{sz}</li>')
                    body = (
                        "<!doctype html><html><head><meta charset='utf-8'>"
                        f"<title>{html.escape(cand.name or str(cand))}</title>"
                        "<style>body{margin:0;padding:28px;background:#11161d;color:#e6edf3;"
                        'font:16px/1.7 "PragmataPro","LXGW WenKai","PingFang SC",sans-serif}'
                        "a{color:#58a6ff;text-decoration:none}a:hover{text-decoration:underline}"
                        "li{margin:4px 0}</style></head><body>"
                        f"<h2>{html.escape(str(cand))}</h2><ul>{''.join(rows)}</ul></body></html>"
                    ).encode("utf-8")
                    await _send_simple(200, "OK", "text/html; charset=utf-8", body)
                    return

            ext = cand.suffix.lower()
            if ext in (".md", ".markdown", ".org") and "raw=1" not in query:
                raw_txt = cand.read_text(encoding="utf-8", errors="replace")
                await _send_simple(
                    200,
                    "OK",
                    "text/html; charset=utf-8",
                    self._render_markdown_preview_html(cand.name, raw_txt),
                )
                return

            mime, _ = mimetypes.guess_type(cand.name)
            if not mime:
                mime = {
                    ".mjs": "text/javascript",
                    ".ts": "text/plain",
                    ".el": "text/plain",
                    ".py": "text/plain",
                    ".rs": "text/plain",
                    ".wasm": "application/wasm",
                    ".webp": "image/webp",
                    ".svg": "image/svg+xml",
                }.get(ext, "application/octet-stream")
            if mime.startswith("text/") or mime in ("application/javascript", "application/json"):
                mime = f"{mime}; charset=utf-8"

            fsize = cand.stat().st_size
            start, end = 0, max(0, fsize - 1)
            status_code, status_txt = 200, "OK"
            rng = headers.get("range", "")
            if rng.startswith("bytes=") and fsize > 0:
                spec = rng[6:].split(",", 1)[0].strip()
                if "-" in spec:
                    s_part, e_part = spec.split("-", 1)
                    try:
                        if s_part == "" and e_part:
                            suffix = int(e_part)
                            start = max(0, fsize - suffix)
                            end = fsize - 1
                        else:
                            start = int(s_part) if s_part else 0
                            end = min(fsize - 1, int(e_part)) if e_part else (fsize - 1)
                        if 0 <= start <= end < fsize:
                            status_code, status_txt = 206, "Partial Content"
                    except ValueError:
                        start, end = 0, fsize - 1

            length = (end - start + 1) if fsize > 0 else 0
            extra_hdr = f"Content-Range: bytes {start}-{end}/{fsize}\r\n" if status_code == 206 else ""
            resp_hdr = (
                f"HTTP/1.1 {status_code} {status_txt}\r\n"
                f"Content-Type: {mime}\r\n"
                f"Content-Length: {length}\r\n"
                "Accept-Ranges: bytes\r\n"
                f"{extra_hdr}"
                "Cache-Control: no-cache\r\n"
                "Connection: close\r\n\r\n"
            ).encode("latin-1")
            writer.write(resp_hdr)
            if method != "HEAD" and length > 0:
                with cand.open("rb") as fp:
                    fp.seek(start)
                    rem = length
                    while rem > 0:
                        chunk = fp.read(min(65536, rem))
                        if not chunk:
                            break
                        writer.write(chunk)
                        rem -= len(chunk)
                        await writer.drain()
            else:
                await writer.drain()
        except Exception:
            pass
        finally:
            try:
                writer.close()
            except Exception:
                pass

    def _fs_list_local(self, raw_path: str | None) -> dict[str, Any]:
        home = Path.home().resolve()
        raw = (raw_path or "").strip()
        target = Path(raw).expanduser() if raw else home
        if not target.is_absolute():
            target = (home / target)
        if target.exists():
            d = target.resolve() if target.is_dir() else target.resolve().parent
        elif target.parent.exists() and target.parent.is_dir():
            d = target.parent.resolve()
        else:
            raise RpcFail(ERR_NOT_FOUND, f"目录不存在: {target}", "notfound")
        entries: list[dict[str, Any]] = []
        try:
            children = sorted(
                d.iterdir(), key=lambda x: (not x.is_dir(), x.name.lower())
            )
        except PermissionError as exc:
            raise RpcFail(ERR_BLOCKED, f"无权限读取目录 {d}: {exc}", "blocked") from exc
        for ch in children[:1000]:
            try:
                st = ch.stat()
                is_d = ch.is_dir()
                entries.append(
                    {
                        "name": ch.name + ("/" if is_d else ""),
                        "path": str(ch) + ("/" if is_d else ""),
                        "is_dir": is_d,
                        "size": 0 if is_d else int(st.st_size),
                        "mtime": round(float(st.st_mtime), 2),
                    }
                )
            except OSError:
                continue
        return {
            "cwd": str(d) + ("" if str(d).endswith("/") else "/"),
            "parent": str(d.parent) + ("" if str(d.parent).endswith("/") else "/"),
            "home": str(home) + "/",
            "entries": entries,
        }

    def _fs_read_chunk_local(
        self, raw_path: str, offset: int = 0, length: int = 262144
    ) -> dict[str, Any]:
        p = Path((raw_path or "").strip()).expanduser().resolve()
        if not p.is_file():
            raise RpcFail(ERR_NOT_FOUND, f"文件不存在: {p}", "notfound")
        total = int(p.stat().st_size)
        if total > 256 * 1024 * 1024:
            raise RpcFail(
                ERR_USAGE,
                f"文件 {p.name} ({total} B) 超过 256 MB 网页上传单文件上限",
                "usage",
            )
        off = max(0, int(offset))
        n = max(4096, min(524288, int(length)))
        with p.open("rb") as fp:
            fp.seek(off)
            buf = fp.read(n)
        eof = (off + len(buf)) >= total
        return {
            "name": p.name,
            "path": str(p),
            "size": total,
            "offset": off,
            "read": len(buf),
            "eof": eof,
            "data_b64": base64.b64encode(buf).decode("ascii"),
        }

    def _build_cookie_header_for_url(
        self, target_url: str, cookies: list[dict[str, Any]]
    ) -> str:
        parsed = urlparse(target_url)
        host = (parsed.hostname or "").lower()
        path = parsed.path or "/"
        is_https = parsed.scheme.lower() == "https"
        if not host or not cookies:
            return ""
        pairs: list[str] = []
        seen: set[str] = set()
        now = time.time()
        for ck in cookies:
            if not isinstance(ck, dict):
                continue
            name = str(ck.get("name") or "").strip()
            val = str(ck.get("value") or "")
            if not name or name in seen:
                continue
            exp = float(ck.get("expires") or 0.0)
            if 0.0 < exp <= now:
                continue
            if ck.get("secure") and not is_https and host not in ("127.0.0.1", "localhost"):
                continue
            cdom = str(ck.get("domain") or "")
            if cdom and not self._cookie_matches_domain(cdom, host):
                continue
            cpath = str(ck.get("path") or "/")
            if not path.startswith(cpath):
                continue
            seen.add(name)
            pairs.append(f"{name}={val}")
        return "; ".join(pairs)

    async def _start_direct_download(
        self,
        *,
        download_id: str,
        url: str,
        dest_dir: str | None = None,
        filename: str | None = None,
        cookies: list[dict[str, Any]] | None = None,
        referer: str = "",
        user_agent: str = "",
    ) -> dict[str, Any]:
        if not url.startswith(("http://", "https://")):
            raise RpcFail(ERR_USAGE, f"仅支持 http/https 下载链接: {url}", "usage")
        ddir = (
            Path(dest_dir).expanduser().resolve()
            if (dest_dir and str(dest_dir).strip())
            else (Path.home() / "Downloads").resolve()
        )
        ddir.mkdir(parents=True, exist_ok=True)
        parsed = urlparse(url)
        guess_name = (filename or "").strip() or os.path.basename(unquote(parsed.path or "")) or "download.bin"
        guess_name = re.sub(r"[/\\:\x00]+", "_", guess_name).strip() or "download.bin"
        cancel_ev = asyncio.Event()
        rec: dict[str, Any] = {
            "id": download_id,
            "url": url,
            "filename": guess_name,
            "path": str(ddir / guess_name),
            "dest_dir": str(ddir),
            "state": "started",
            "received": 0,
            "total": -1,
            "error": "",
            "cancel_ev": cancel_ev,
        }
        self._active_downloads[download_id] = rec
        loop = asyncio.get_running_loop()
        ck_hdr = self._build_cookie_header_for_url(url, cookies or [])

        def _emit(st: str, rcv: int, tot: int, fname: str, fpath: str, err: str = "") -> None:
            payload = {
                "id": download_id,
                "url": url,
                "filename": fname,
                "path": fpath,
                "state": st,
                "received": rcv,
                "total": tot,
                "error": err,
            }
            self.publish_event("download.updated", payload)

        _emit("started", 0, -1, guess_name, str(ddir / guess_name))

        def _worker() -> None:
            fname = guess_name
            part_path: Path | None = None
            rcv = 0
            tot = -1
            try:
                req = urllib.request.Request(url)
                req.add_header(
                    "User-Agent",
                    user_agent
                    or "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/605.1.15 (KHTML, like Gecko) egfx-browser/1.0",
                )
                if ck_hdr:
                    req.add_header("Cookie", ck_hdr)
                if referer:
                    req.add_header("Referer", referer)
                with urllib.request.urlopen(req, timeout=30.0) as resp:
                    cd = resp.headers.get("Content-Disposition") or ""
                    m_utf = re.search(r"filename\*=UTF-8''([^;\s]+)", cd, re.I)
                    m_std = re.search(r'filename="?([^";\r\n]+)"?', cd, re.I)
                    if not (filename and filename.strip()):
                        if m_utf:
                            fname = unquote(m_utf.group(1)).strip()
                        elif m_std:
                            fname = m_std.group(1).strip()
                    fname = re.sub(r"[/\\:\x00]+", "_", fname).strip() or "download.bin"
                    cl = resp.headers.get("Content-Length")
                    if cl and cl.isdigit():
                        tot = int(cl)
                    final_path = ddir / fname
                    if final_path.exists():
                        stem, sfx = final_path.stem, final_path.suffix
                        idx = 1
                        while (ddir / f"{stem} ({idx}){sfx}").exists():
                            idx += 1
                        final_path = ddir / f"{stem} ({idx}){sfx}"
                        fname = final_path.name
                    part_path = ddir / f".{fname}.{os.getpid()}.part"
                    last_emit = time.monotonic()
                    loop.call_soon_threadsafe(
                        _emit, "progress", 0, tot, fname, str(final_path), ""
                    )
                    with part_path.open("wb") as fp:
                        while True:
                            if cancel_ev.is_set():
                                raise InterruptedError("Download canceled")
                            chunk = resp.read(65536)
                            if not chunk:
                                break
                            fp.write(chunk)
                            rcv += len(chunk)
                            now_m = time.monotonic()
                            if now_m - last_emit >= 0.20:
                                last_emit = now_m
                                loop.call_soon_threadsafe(
                                    _emit, "progress", rcv, tot, fname, str(final_path), ""
                                )
                    if cancel_ev.is_set():
                        raise InterruptedError("Download canceled")
                    os.replace(str(part_path), str(final_path))
                    part_path = None
                    loop.call_soon_threadsafe(
                        _emit, "completed", rcv, tot if tot > 0 else rcv, fname, str(final_path), ""
                    )
            except InterruptedError:
                if part_path and part_path.exists():
                    try:
                        part_path.unlink()
                    except OSError:
                        pass
                loop.call_soon_threadsafe(
                    _emit, "canceled", rcv, tot, fname, str(ddir / fname), ""
                )
            except Exception as exc:
                if part_path and part_path.exists():
                    try:
                        part_path.unlink()
                    except OSError:
                        pass
                loop.call_soon_threadsafe(
                    _emit, "failed", rcv, tot, fname, str(ddir / fname), str(exc)
                )
            finally:
                loop.call_soon_threadsafe(self._active_downloads.pop, download_id, None)

        rec["task"] = asyncio.create_task(to_thread_compat(_worker))
        return {
            "id": download_id,
            "url": url,
            "filename": guess_name,
            "dest_dir": str(ddir),
            "path": str(ddir / guess_name),
            "state": "started",
        }

    def _resolve_remote_gateway(self, target: str | None) -> ManagedRemoteGateway:
        if not self._remote_gateways:
            raise RpcFail(
                ERR_NOT_FOUND,
                "当前没有活动的远端浏览器连接",
                "notfound",
                hint="先执行 M-x egfx-browser-remote-connect 或 egfx-browser-ctl remote <host>",
            )
        t = (target or "").strip()
        if not t:
            return next(iter(self._remote_gateways.values()))
        cand_slug = sanitize_remote_slug(t)
        for slug, gw in self._remote_gateways.items():
            if t in (slug, cand_slug, gw.host, gw.session_id, gw.profile):
                return gw
        raise RpcFail(ERR_NOT_FOUND, f"找不到活动远端连接 {t!r}", "notfound")

    def _profile_worker_store(self, prof: str) -> Path:
        prof_dir = (
            self.store.store_dir
            if prof == "default"
            else (self.store.store_dir.parent / "profiles" / prof)
        )
        ws = prof_dir / "worker-store"
        ws.mkdir(parents=True, exist_ok=True)
        return ws

    def _effective_remote_entry(
        self, session_id: str | None, profile: str | None
    ) -> dict[str, Any] | None:
        if not session_id and not profile:
            return None
        for gw in self._remote_gateways.values():
            if profile and gw.profile == profile:
                return gw.to_entry()
            if session_id and gw.session_id == session_id:
                return gw.to_entry()
        for item in load_live_remotes(self.runtime_dir).values():
            if profile and item.get("profile") == profile:
                return item
            if session_id and item.get("session_id") == session_id:
                return item
        return None

    def _effective_proxy(
        self, explicit_proxy: Any, session_id: str | None, profile: str | None
    ) -> str:
        if isinstance(explicit_proxy, str) and explicit_proxy.strip():
            return explicit_proxy.strip()
        return (
            effective_proxy_for(
                self.runtime_dir, session_id=session_id, profile=profile
            )
            or ""
        )

    async def _pipe_streams(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        try:
            while True:
                data = await reader.read(65536)
                if not data:
                    try:
                        if writer.can_write_eof():
                            writer.write_eof()
                    except Exception:
                        pass
                    break
                writer.write(data)
                await writer.drain()
        except Exception:
            pass

    async def _handle_loopback_forward_conn(
        self,
        socks_port: int,
        remote_port: int,
        client_r: asyncio.StreamReader,
        client_w: asyncio.StreamWriter,
    ) -> None:
        up_r: asyncio.StreamReader | None = None
        up_w: asyncio.StreamWriter | None = None
        try:
            up_r, up_w = await asyncio.wait_for(
                asyncio.open_connection("127.0.0.1", socks_port), timeout=5.0
            )
            # SOCKS5 no-auth greeting + CONNECT 127.0.0.1:<remote_port>
            up_w.write(b"\x05\x01\x00")
            await up_w.drain()
            greet = await asyncio.wait_for(up_r.readexactly(2), timeout=4.0)
            if greet != b"\x05\x00":
                return
            req = b"\x05\x01\x00\x01" + socket.inet_aton("127.0.0.1") + struct.pack("!H", remote_port)
            up_w.write(req)
            await up_w.drain()
            hdr = await asyncio.wait_for(up_r.readexactly(4), timeout=6.0)
            if hdr[1] != 0x00:
                return
            atyp = hdr[3]
            if atyp == 1:
                await up_r.readexactly(6)
            elif atyp == 4:
                await up_r.readexactly(18)
            elif atyp == 3:
                dlen = (await up_r.readexactly(1))[0]
                await up_r.readexactly(dlen + 2)
            await asyncio.gather(
                self._pipe_streams(client_r, up_w),
                self._pipe_streams(up_r, client_w),
            )
        except Exception:
            pass
        finally:
            for w in (up_w, client_w):
                if w is not None:
                    try:
                        w.close()
                    except Exception:
                        pass

    async def _ensure_remote_loopback_url(
        self, url: str, session_id: str | None, profile: str | None
    ) -> str:
        """Auto-forward `127.0.0.1:<port>` / `localhost:<port>` for remote tabs."""
        if not url or "://" not in url:
            return url
        rem = self._effective_remote_entry(session_id, profile)
        if not rem:
            return url
        parsed = urlparse(url)
        host = (parsed.hostname or "").lower()
        if host not in ("127.0.0.1", "localhost", "::1"):
            return url
        rport = parsed.port or (443 if parsed.scheme == "https" else 80)
        if rport <= 0 or rport > 65535:
            return url
        slug = str(rem["slug"])
        socks_port = int(rem["socks_port"])
        key = (slug, rport)
        existing = self._loopback_forwards.get(key)
        if existing and all(s.is_serving() for s in existing[1]):
            lport = existing[0]
        else:
            if existing:
                for old_s in existing[1]:
                    old_s.close()

            def _cb(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
                asyncio.create_task(
                    self._handle_loopback_forward_conn(socks_port, rport, r, w)
                )

            servers: list[asyncio.AbstractServer] = []
            try:
                srv4 = await asyncio.start_server(_cb, host="127.0.0.1", port=rport)
                servers.append(srv4)
                try:
                    srv6 = await asyncio.start_server(_cb, host="::1", port=rport)
                    servers.append(srv6)
                except OSError:
                    # If `::1:rport` is occupied on dual-stack macOS, fall back to a shared free port
                    # so `http://localhost:<lport>` (which tries `::1` first) never hits another process!
                    if host == "localhost":
                        srv4.close()
                        servers.clear()
                        raise
                lport = rport
            except OSError:
                srv4 = await asyncio.start_server(_cb, host="127.0.0.1", port=0)
                lport = int(srv4.sockets[0].getsockname()[1])
                servers.append(srv4)
                try:
                    srv6 = await asyncio.start_server(_cb, host="::1", port=lport)
                    servers.append(srv6)
                except OSError:
                    pass
            self._loopback_forwards[key] = (lport, servers)

        if lport == rport and host in ("127.0.0.1", "localhost"):
            return url
        auth = ""
        if parsed.username:
            auth = parsed.username
            if parsed.password:
                auth += f":{parsed.password}"
            auth += "@"
        out_host = "localhost" if host == "localhost" else "127.0.0.1"
        netloc = f"{auth}{out_host}:{lport}"
        return urlunparse(parsed._replace(netloc=netloc))

    async def _close_loopback_forwards(self, slug: str | None = None) -> None:
        for key in list(self._loopback_forwards.keys()):
            if slug is None or key[0] == slug:
                _lp, srvs = self._loopback_forwards.pop(key)
                for srv in srvs:
                    srv.close()
                    try:
                        await asyncio.wait_for(srv.wait_closed(), timeout=0.5)
                    except Exception:
                        pass

    def _import_remote_tabs_into_session(
        self,
        sid: str,
        profile: str,
        remote_tabs: list[dict[str, Any]],
        *,
        authoritative: bool = True,
    ) -> tuple[list[dict[str, Any]], dict[str, Any] | None]:
        self.store.ensure_session(sid, label=sid, scope="remote")
        if authoritative:
            mapped_tabs: list[dict[str, Any]] = []
            active_tid = ""
            for rt in remote_tabs:
                if not isinstance(rt, dict):
                    continue
                rurl = str(rt.get("url") or "").strip()
                if not rurl or rurl == "about:blank":
                    continue
                tid = str(rt.get("tab_id") or "").strip() or gen_id("tab")
                is_act = bool(rt.get("active"))
                if is_act:
                    active_tid = tid
                mapped_tabs.append(
                    {
                        **rt,
                        "tab_id": tid,
                        "session_id": sid,
                        "url": rurl,
                        "title": str(rt.get("title") or ""),
                        "profile": profile,
                        "pinned": bool(rt.get("pinned")),
                        "zoom": float(rt.get("zoom") or 1.0),
                        "muted": bool(rt.get("muted")),
                        "scroll_x": int(rt.get("scroll_x") or 0),
                        "scroll_y": int(rt.get("scroll_y") or 0),
                        "scroll_ratio": float(rt.get("scroll_ratio") or 0.0),
                        "host_mode": "embedded",
                        "owner_client": "",
                        "active": is_act,
                    }
                )
            imported = self.store.mirror_session_tabs(
                sid,
                mapped_tabs,
                active_tab_id=active_tid,
                preserve_worker_tabs=False,
            )
            active_remote = next(
                (t for t in imported if t.get("active")),
                (imported[-1] if imported else None),
            )
            return imported, active_remote

        imported = []
        active_remote = None
        for rt in remote_tabs:
            if not isinstance(rt, dict):
                continue
            rurl = str(rt.get("url") or "").strip()
            if not rurl or rurl == "about:blank":
                continue
            is_act = bool(rt.get("active"))
            local_tab = self.store.open_or_append_tab(
                sid,
                rurl,
                tab_id=str(rt.get("tab_id") or "") or None,
                title=str(rt.get("title") or ""),
                profile=profile,
                pinned=bool(rt.get("pinned")),
                active=is_act,
                host_mode="embedded",
                owner_client="",
            )
            local_tab = (
                self.store.update_tab(
                    local_tab["tab_id"],
                    title=str(rt.get("title") or local_tab.get("title") or ""),
                    zoom=float(rt.get("zoom") or 1.0),
                    muted=bool(rt.get("muted")),
                    scroll_x=int(rt.get("scroll_x") or 0),
                    scroll_y=int(rt.get("scroll_y") or 0),
                    scroll_ratio=float(rt.get("scroll_ratio") or 0.0),
                )
                or local_tab
            )
            imported.append(local_tab)
            if is_act or active_remote is None:
                active_remote = local_tab
        return imported, active_remote

    # ------------------------------------------------------------------
    # Event publication & Worker async event routing
    # ------------------------------------------------------------------

    def publish_event(
        self,
        topic: str,
        data: dict[str, Any],
        *,
        exclude_client: str | None = None,
    ) -> dict[str, Any]:
        ev = self.events.publish(topic, data)
        frame = {"jsonrpc": "2.0", "method": "event", "params": ev}
        for cid, conn in list(self.clients.items()):
            if cid == exclude_client or not conn.subscribed:
                continue
            if conn.topics and topic not in conn.topics:
                continue
            conn.send_nowait(frame)
        return ev

    def _on_worker_event(self, msg: dict[str, Any]) -> None:
        ev = msg.get("event")
        tid = msg.get("tab_id")
        if ev == "worker_exited":
            for dead_tid in msg.get("tab_ids") or []:
                updated = self.store.update_tab(
                    dead_tid, host_mode="embedded", owner_client=""
                )
                if updated:
                    self.publish_event("tab.updated", {"tab": updated})
            return
        if not isinstance(tid, str) or not tid:
            return
        if ev == "nav_changed":
            fields: dict[str, Any] = {}
            u = msg.get("url")
            loading = bool(msg.get("loading", False))
            if isinstance(u, str) and u and u != "about:blank":
                fields["url"] = u
                self._tab_load_errors.pop(tid, None)
            updated = self.store.update_tab(tid, **fields) if fields else self.store.get_tab(tid)
            if updated and fields:
                self.publish_event("tab.updated", {"tab": updated})
            if not loading and isinstance(u, str) and u and u != "about:blank":
                lev = self._tab_load_events.get(tid)
                if lev is not None:
                    lev.set()
                self.publish_event(
                    "tab.loaded",
                    {
                        "tab_id": tid,
                        "url": u,
                        "session_id": updated["session_id"] if updated else "default",
                        "title": updated["title"] if updated else "",
                    },
                )
        elif ev == "load_error":
            cur_t = self.store.get_tab(tid)
            err_u = str(msg.get("url") or (cur_t["url"] if cur_t else "") or "")
            self._tab_load_errors[tid] = {
                "url": err_u,
                "code": int(msg.get("code") or -1),
                "message": str(msg.get("message") or "Navigation failed"),
                "tls": bool(msg.get("tls", False)),
                "crash": bool(msg.get("crash", False)),
            }
            lev = self._tab_load_events.get(tid)
            if lev is not None:
                lev.set()
        elif ev == "new_window":
            nw_u = str(msg.get("url") or "").strip()
            if nw_u:
                asyncio.create_task(
                    self._spawn_headless_child_tab(tid, nw_u, background=False)
                )
        elif ev == "web_message":
            raw_wm = str(msg.get("message") or "")
            if raw_wm.startswith("egfx:open-bg:"):
                bg_u = raw_wm[13:].strip()
                if bg_u:
                    asyncio.create_task(
                        self._spawn_headless_child_tab(tid, bg_u, background=True)
                    )
            elif raw_wm.startswith("egfx:open-fg:"):
                fg_u = raw_wm[13:].strip()
                if fg_u:
                    asyncio.create_task(
                        self._spawn_headless_child_tab(tid, fg_u, background=False)
                    )
        elif ev == "title_changed":
            updated = self.store.update_tab(tid, title=str(msg.get("title") or ""))
            if updated:
                self.publish_event("tab.updated", {"tab": updated})
        elif ev == "audio_changed":
            updated = self.store.update_tab(tid, muted=bool(msg.get("muted")))
            if updated:
                self.publish_event(
                    "tab.audio",
                    {
                        "tab_id": tid,
                        "playing": bool(msg.get("playing")),
                        "muted": bool(msg.get("muted")),
                    },
                )
        elif ev == "scroll_changed":
            updated = self.store.update_tab(
                tid,
                scroll_x=int(msg.get("sx") or 0),
                scroll_y=int(msg.get("sy") or 0),
                scroll_ratio=float(msg.get("ratio") or 0.0),
            )
            if updated:
                self.publish_event("tab.updated", {"tab": updated})
        elif ev == "window_closed":
            ckpt = msg.get("checkpoint") or {}
            updated = self.store.update_tab(
                tid,
                host_mode="embedded",
                owner_client="",
                scroll_x=int(ckpt.get("sx") or 0) if isinstance(ckpt, dict) else None,
                scroll_y=int(ckpt.get("sy") or 0) if isinstance(ckpt, dict) else None,
                scroll_ratio=(
                    float(ckpt.get("ratio") or 0.0) if isinstance(ckpt, dict) else None
                ),
            )
            if updated:
                self.publish_event("tab.updated", {"tab": updated})
        elif ev == "blocked_event":
            kind = str(msg.get("kind") or "dialog")
            detail = str(msg.get("message") or f"Blocked on {kind}")
            updated = self.store.update_tab(
                tid,
                act_state="blocked",
                act_kind=kind,
                act_msg=detail,
                need_human=True,
            )
            if updated:
                self.publish_event("activity.changed", {"tab": updated})

    # ------------------------------------------------------------------
    # Client selection & reverse RPC (`broker -> Emacs GUI client`)
    # ------------------------------------------------------------------

    def _app_clients(self, session_id: str | None = None) -> list[ClientConn]:
        apps = [
            c
            for c in self.clients.values()
            if c.authenticated and c.kind == "emacs-gui" and not c.writer.is_closing()
        ]
        if session_id:
            scoped = [c for c in apps if c.session_id == session_id]
            if scoped:
                return scoped
        return apps

    def _resolve_gui_client(
        self,
        target_client: str | None = None,
        session_id: str | None = None,
        owner_client: str | None = None,
    ) -> ClientConn:
        if target_client and target_client != "auto":
            for c in self.clients.values():
                if c.authenticated and (
                    c.client_id == target_client or c.label == target_client
                ):
                    return c
            raise RpcFail(
                ERR_NOT_FOUND,
                f"找不到客户端 {target_client!r}",
                "notfound",
                hint="执行 egfx-browser-ctl check 查看在线客户端 label",
            )
        if owner_client and owner_client in self.clients:
            oc = self.clients[owner_client]
            if oc.authenticated and not oc.writer.is_closing():
                return oc
        apps = self._app_clients(session_id)
        if not apps:
            raise RpcFail(
                ERR_NOT_FOUND,
                "当前没有连接中的图形 Emacs 客户端",
                "notfound",
                hint="打开 GUI Emacs 并加载 egfx-browser，或使用 --headless 在无头宿主打开页面",
            )
        if len(apps) > 1:
            labels = ", ".join(c.label or c.client_id for c in apps)
            raise RpcFail(
                ERR_CONFLICT,
                f"有 {len(apps)} 个 Emacs 客户端在线 ({labels})，请指定目标",
                "conflict",
                hint="附加 --client <label> 或 --tab <tab_id> 指定目标客户端",
            )
        return apps[0]

    async def _call_client(
        self,
        conn: ClientConn,
        action: str,
        tab_id: str | None,
        args: dict[str, Any],
        timeout: float = 15.0,
        require_remote_control: bool = True,
    ) -> Any:
        if require_remote_control and not conn.remote_control:
            raise RpcFail(
                ERR_BLOCKED,
                f"Emacs 客户端 {conn.label or conn.client_id} 未开启 Remote Control，活页操作被拒绝",
                "blocked",
                need="human",
                hint="在 Emacs 中执行 M-x egfx-browser-remote-control-toggle 或设置 (setq egfx-browser-remote-control t)",
                extra={"client": conn.label or conn.client_id},
            )
        conn._rev_seq += 1
        call_id = f"srv_{conn._rev_seq}"
        fut: asyncio.Future[dict[str, Any]] = (
            asyncio.get_running_loop().create_future()
        )
        conn.pending_calls[call_id] = fut
        await conn.send(
            {
                "jsonrpc": "2.0",
                "id": call_id,
                "method": "perform",
                "params": {"tab_id": tab_id or "", "action": action, "args": args},
            }
        )
        try:
            resp = await asyncio.wait_for(fut, timeout=timeout)
        except asyncio.TimeoutError as exc:
            conn.pending_calls.pop(call_id, None)
            raise RpcFail(
                ERR_TIMEOUT, f"客户端动作 {action} 超时 ({timeout}s)", "timeout"
            ) from exc
        if "error" in resp and resp["error"]:
            err = resp["error"]
            data = err.get("data") if isinstance(err, dict) else {}
            data = data if isinstance(data, dict) else {}
            raise RpcFail(
                int(err.get("code", ERR_INTERNAL)),
                str(err.get("message", "client perform error")),
                str(data.get("error", "external")),
                hint=data.get("hint"),
                need=data.get("need"),
            )
        return resp.get("result")

    # ------------------------------------------------------------------
    # Peer UID check & connection lifecycle
    # ------------------------------------------------------------------

    def _verify_peer_uid(self, writer: asyncio.StreamWriter) -> bool:
        if sys.platform == "win32":
            return True
        sock: socket.socket | None = writer.get_extra_info("socket")
        if sock is None:
            return True
        my_uid = os.getuid()
        # Python 3.12+ macOS/BSD socket operations or SO_PEERCRED on Linux
        try:
            if hasattr(socket, "SO_PEERCRED"):
                import struct

                creds = sock.getsockopt(
                    socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")
                )
                _pid, uid, _gid = struct.unpack("3i", creds)
                return uid == my_uid
            if hasattr(socket, "LOCAL_PEERCRED"):
                import struct

                # xucred on macOS: cr_version (u32), cr_uid (u32), ...
                raw = sock.getsockopt(0, socket.LOCAL_PEERCRED, 76)
                _ver, uid = struct.unpack("II", raw[:8])
                return uid == my_uid
        except Exception:
            pass
        return True

    async def handle_connection(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        if not self._verify_peer_uid(writer):
            writer.close()
            return
        conn = ClientConn(reader, writer)
        self._all_conns.add(conn)
        try:
            # First frame within 2.5s must be `client.hello`
            first_raw = await asyncio.wait_for(reader.readline(), timeout=2.5)
            if not first_raw:
                return
            first_msg = decode_frame(first_raw)
            await self._process_frame(conn, first_msg, must_be_hello=True)
            if not conn.authenticated:
                return
            pending_tasks: set[asyncio.Task[None]] = set()
            try:
                while not self._stop_event.is_set():
                    line = await reader.readline()
                    if not line:
                        break
                    if not line.strip():
                        continue
                    msg = decode_frame(line)
                    # Handle reverse-RPC responses inline immediately; spawn tasks for
                    # incoming RPC requests so reader never stalls on reverse calls.
                    if "method" not in msg and "id" in msg:
                        await self._process_frame(conn, msg, must_be_hello=False)
                    else:
                        t = asyncio.create_task(
                            self._process_frame(conn, msg, must_be_hello=False)
                        )
                        pending_tasks.add(t)
                        t.add_done_callback(pending_tasks.discard)
            finally:
                for t in list(pending_tasks):
                    t.cancel()
        except (asyncio.TimeoutError, ConnectionError, json.JSONDecodeError, ValueError):
            pass
        finally:
            self._all_conns.discard(conn)
            if conn.client_id and self.clients.get(conn.client_id) is conn:
                self.clients.pop(conn.client_id, None)
                if conn.kind in ("emacs-gui", "emacs-tty"):
                    self.store.remove_lease(conn.client_id)
                    self.publish_event(
                        "client.disconnected", {"client_id": conn.client_id}
                    )
                    self._sync_remote_peer_presence()
            for fut in conn.pending_calls.values():
                if not fut.done():
                    fut.set_exception(
                        RpcFail(ERR_INTERNAL, "客户端连接已断开", "notfound")
                    )
            conn.pending_calls.clear()
            try:
                writer.close()
                await writer.wait_closed()
            except Exception:
                pass

    async def _process_frame(
        self, conn: ClientConn, msg: dict[str, Any], *, must_be_hello: bool
    ) -> None:
        conn.last_seen = time.time()
        # Reverse RPC response from Emacs client (`id` starts with `srv_`)
        if "method" not in msg and "id" in msg:
            cid = str(msg["id"])
            fut = conn.pending_calls.pop(cid, None)
            if fut and not fut.done():
                fut.set_result(msg)
            return

        req_id = msg.get("id")
        method = str(msg.get("method") or "")
        params = msg.get("params") or {}
        if not isinstance(params, dict):
            params = {}

        if must_be_hello and method != "client.hello":
            await conn.send(
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": RpcFail(
                        ERR_AUTH, "首帧必须为 client.hello", "auth"
                    ).to_rpc_error(),
                }
            )
            return

        try:
            result = await self._dispatch(conn, method, params)
            if req_id is not None:
                await conn.send({"jsonrpc": "2.0", "id": req_id, "result": result})
        except RpcFail as exc:
            if req_id is not None:
                await conn.send(
                    {"jsonrpc": "2.0", "id": req_id, "error": exc.to_rpc_error()}
                )
        except Exception as exc:
            if req_id is not None:
                err = RpcFail(ERR_INTERNAL, str(exc), "internal")
                await conn.send(
                    {"jsonrpc": "2.0", "id": req_id, "error": err.to_rpc_error()}
                )

    # ------------------------------------------------------------------
    # RPC Method Dispatcher
    # ------------------------------------------------------------------

    async def _dispatch(
        self, conn: ClientConn, method: str, p: dict[str, Any]
    ) -> Any:
        if method == "client.hello":
            tok = str(p.get("token") or "")
            if not hmac.compare_digest(tok, self.token):
                raise RpcFail(ERR_AUTH, "无效的 broker 认证令牌", "auth")
            store_dir = p.get("store_dir")
            if isinstance(store_dir, str) and store_dir.strip():
                cand_dir = Path(store_dir).expanduser().resolve()
                if cand_dir != self.store.store_dir:
                    incoming_cid = str(p.get("client_id") or "")
                    active_apps = [
                        c
                        for c in self.clients.values()
                        if c.authenticated
                        and c.kind in ("emacs-gui", "emacs-tty")
                        and not c.writer.is_closing()
                        and c.client_id != incoming_cid
                    ]
                    if not active_apps:
                        self.store.switch_dir(cand_dir)
                        self.store.reset_orphaned_worker_tabs()
                        if self.address_str:
                            self._write_runtime_info()
            conn.authenticated = True
            conn.client_id = str(p.get("client_id") or gen_id("cli"))
            conn.label = str(p.get("label") or conn.client_id)
            conn.kind = str(p.get("kind") or "cli")
            conn.pid = int(p.get("pid") or 0)
            conn.session_id = str(p.get("session_id") or "default")
            conn.remote_control = _as_bool(p.get("remote_control"), False)
            self.clients[conn.client_id] = conn
            self.store.ensure_session(conn.session_id)
            if conn.kind in ("emacs-gui", "emacs-tty"):
                self.store.upsert_lease(
                    conn.client_id,
                    conn.label,
                    conn.kind,
                    conn.host,
                    conn.pid,
                    conn.session_id,
                    conn.remote_control,
                )
                self.publish_event(
                    "client.connected",
                    conn.info_dict(),
                    exclude_client=conn.client_id,
                )
                self._sync_remote_peer_presence()
            worker_avail = self.worker.binary_path() is not None
            return {
                "server_version": SERVER_VERSION,
                "engine": FALLBACK_ENGINE,
                "protocol_rev": BROKER_PROTOCOL_REV,
                "capabilities": fallback_capabilities(worker_avail),
                "worker_available": worker_avail,
                "code_fingerprint": self.code_fingerprint,
                "pid": os.getpid(),
                "session_id": conn.session_id,
                "store_dir": str(self.store.store_dir),
                "latest_seq": self.events.seq,
            }

        if not conn.authenticated:
            raise RpcFail(ERR_AUTH, "未通过认证", "auth")

        if method == "server.ping":
            return {"pong": True, "seq": self.events.seq, "ts": time.time()}

        if method == "server.status":
            live_map = load_live_remotes(self.runtime_dir)
            for slug, gw in self._remote_gateways.items():
                live_map[slug] = gw.to_entry()
            remotes = [public_remote_view(v) for v in live_map.values()]
            worker_avail = self.worker.binary_path() is not None
            return {
                "server_version": SERVER_VERSION,
                "engine": FALLBACK_ENGINE,
                "protocol_rev": BROKER_PROTOCOL_REV,
                "capabilities": fallback_capabilities(worker_avail),
                "code_fingerprint": self.code_fingerprint,
                "pid": os.getpid(),
                "uptime_sec": round(time.time() - self.started_at, 2),
                "address": self.address_str,
                "runtime_dir": str(self.runtime_dir),
                "store_dir": str(self.store.store_dir),
                "memory_docs": 0,
                "memory_urls": 0,
                "latest_seq": self.events.seq,
                "worker_running": self.worker.running(),
                "worker_available": worker_avail,
                "worker_tabs": sorted(self.worker.active_tabs),
                "remotes": remotes,
                "clients": [
                    c.info_dict() for c in self.clients.values() if c.authenticated
                ],
                "sessions": self.store.list_sessions(),
            }

        if method == "server.shutdown":
            self._stop_event.set()
            return {"stopping": True}

        if method == "client.heartbeat":
            if "remote_control" in p:
                conn.remote_control = _as_bool(p["remote_control"], False)
            if "session_id" in p and p["session_id"]:
                conn.session_id = str(p["session_id"])
            if conn.kind in ("emacs-gui", "emacs-tty"):
                self.store.upsert_lease(
                    conn.client_id,
                    conn.label,
                    conn.kind,
                    conn.host,
                    conn.pid,
                    conn.session_id,
                    conn.remote_control,
                )
                self._sync_remote_peer_presence()
            return {"ok": True, "remote_control": conn.remote_control}

        if method == "client.list":
            return {
                "clients": [
                    c.info_dict() for c in self.clients.values() if c.authenticated
                ]
            }

        if method == "events.subscribe":
            since_seq = int(p.get("since_seq") or 0)
            topics = p.get("topics")
            conn.topics = set(topics) if isinstance(topics, list) and topics else None
            conn.subscribed = True
            gap, missed = self.events.replay_since(since_seq)
            return {
                "subscribed": True,
                "latest_seq": self.events.seq,
                "resync_required": gap,
                "replayed": missed,
            }

        if method == "session.list":
            sessions = self.store.list_sessions()
            for s in sessions:
                s["clients"] = [
                    c.label or c.client_id
                    for c in self.clients.values()
                    if c.authenticated
                    and c.kind in ("emacs-gui", "emacs-tty")
                    and c.session_id == s["session_id"]
                ]
            return {"sessions": sessions}

        if method == "session.get":
            sid = str(p.get("session_id") or conn.session_id or "default")
            return self.store.get_session(sid)

        if method == "session.create":
            sid = str(p.get("session_id") or p.get("label") or "default").strip()
            meta = self.store.ensure_session(
                sid,
                label=str(p.get("label") or sid),
                scope=str(p.get("scope") or ("global" if sid == "default" else "named")),
                project_root=str(p.get("project_root") or ""),
            )
            self.publish_event("session.created", meta)
            return meta

        if method == "session.fork":
            src = str(p.get("source_session_id") or conn.session_id or "default")
            dst = str(p.get("new_session_id") or p.get("new_label") or f"{src}-fork")
            res = self.store.fork_session(src, dst, str(p.get("new_label") or dst))
            self.publish_event("session.forked", {"source": src, "session": res})
            return res

        if method == "session.delete":
            sid = str(p.get("session_id") or "").strip()
            if not sid:
                raise RpcFail(ERR_USAGE, "缺少 session_id", "usage")
            for t in self.store.list_tabs(sid):
                if t.get("owner_client") == "worker":
                    await self.worker.destroy_tab(t["tab_id"])
            self.store.delete_session(sid)
            self.publish_event("session.deleted", {"session_id": sid})
            return {"deleted": sid}

        if method == "session.notify_flushed":
            sid = str(p.get("session_id") or conn.session_id or "default")
            conn.session_id = sid
            snap = self.store.get_session(sid)
            self.publish_event(
                "session.synced",
                {"session_id": sid, "source_client": conn.client_id, "tabs": snap["tabs"]},
                exclude_client=conn.client_id,
            )
            self._schedule_remote_mirror_for_session(sid)
            return {"ok": True, "tab_count": len(snap["tabs"])}

        if method == "session.mirror_tabs":
            sid = str(p.get("session_id") or conn.session_id or "default")
            tabs_in = p.get("tabs") if isinstance(p.get("tabs"), list) else []
            act_tid = str(p.get("active_tab_id") or "")
            if self.worker.running():
                incoming_ids = {
                    str(t.get("tab_id") or "").strip()
                    for t in tabs_in
                    if isinstance(t, dict) and str(t.get("tab_id") or "").strip()
                }
                for old_t in self.store.list_tabs(sid):
                    otid = old_t["tab_id"]
                    if otid not in incoming_ids and otid in self.worker.active_tabs:
                        await self.worker.destroy_tab(otid)
            synced = self.store.mirror_session_tabs(
                sid,
                tabs_in,
                active_tab_id=act_tid,
                owner_client=conn.client_id if conn.kind == "emacs-gui" else "",
                preserve_worker_tabs=False,
            )
            self.publish_event(
                "session.synced",
                {"session_id": sid, "source_client": conn.client_id, "tabs": synced},
                exclude_client=conn.client_id,
            )
            return {"ok": True, "tab_count": len(synced), "tabs": synced}

        if method == "cookies.sync":
            sid = str(p.get("session_id") or conn.session_id or "default")
            direction = str(p.get("direction") or "push")
            if direction == "pull":
                cks = self._load_cookie_vault(sid)
                return {"ok": True, "session_id": sid, "count": len(cks), "cookies": cks}
            incoming = p.get("cookies") if isinstance(p.get("cookies"), list) else []
            act_doms = (
                [str(d) for d in p["active_domains"] if d]
                if isinstance(p.get("active_domains"), list)
                else None
            )
            merged = self._merge_cookie_vault(sid, incoming, active_domains=act_doms)
            self.publish_event(
                "cookies.updated",
                {
                    "session_id": sid,
                    "source_client": conn.client_id,
                    "count": len(merged),
                },
                exclude_client=conn.client_id,
            )
            return {"ok": True, "session_id": sid, "count": len(merged)}

        if method == "storage.sync":
            sid = str(p.get("session_id") or conn.session_id or "default")
            direction = str(p.get("direction") or "push")
            if direction == "pull":
                origins = self._load_storage_vault(sid)
                return {
                    "ok": True,
                    "session_id": sid,
                    "count": len(origins),
                    "origins": origins,
                }
            incoming_origins = (
                p.get("origins") if isinstance(p.get("origins"), dict) else {}
            )
            allow_e = _as_bool(p.get("allow_empty"), False)
            merged_st = self._merge_storage_vault(
                sid, incoming_origins, allow_empty=allow_e
            )
            self.publish_event(
                "storage.updated",
                {
                    "session_id": sid,
                    "source_client": conn.client_id,
                    "count": len(merged_st),
                },
                exclude_client=conn.client_id,
            )
            return {"ok": True, "session_id": sid, "count": len(merged_st)}

        if method == "tab.list":
            sid = p.get("session_id")
            tabs = self.store.list_tabs(str(sid) if sid else None)
            return {"tabs": tabs}

        if method == "tab.open":
            sid = str(p.get("session_id") or conn.session_id or "default")
            url = str(p.get("url") or "").strip()
            if not url:
                raise RpcFail(ERR_USAGE, "tab.open 缺少 url", "usage")
            local_cand = self._extract_local_fs_candidate(
                url, force_file=_as_bool(p.get("local_file"), False)
            )
            if local_cand is not None:
                has_peer = any(
                    c.client_id.startswith("rpeer_") for c in self.clients.values()
                )
                if (
                    _as_bool(p.get("serve_http"), False)
                    or has_peer
                    or not has_local_desktop_gui(APP_ROOT)
                ):
                    mounted = await self._mount_local_static_path(local_cand)
                    url = mounted["url"]
                else:
                    url = local_cand.resolve().as_uri()
            elif "://" not in url and not url.startswith("about:"):
                url = "https://" + url
            bg = bool(p.get("background", False))
            pin = bool(p.get("pin", False))
            prof = str(p.get("profile") or "default")
            hmode = str(p.get("host_mode") or "embedded")
            activate = bool(p.get("activate", False))
            eff_proxy = self._effective_proxy(p.get("proxy"), sid, prof)
            url = await self._ensure_remote_loopback_url(url, sid, prof)

            if hmode in ("headless", "floating"):
                tid = str(p.get("tab_id") or "").strip() or gen_id("tab")
                worker_store = self._profile_worker_store(prof)
                await self.worker.spawn_tab(
                    {
                        "tab_id": tid,
                        "mode": hmode,
                        "url": url,
                        "profile_dir": str(worker_store),
                        "proxy": eff_proxy,
                        "activate": activate and (hmode == "floating") and (not bg),
                        "cookies": p.get("cookies") or [],
                        "checkpoint": p.get("checkpoint") or {},
                        "width": int(p.get("width") or 1280),
                        "height": int(p.get("height") or 800),
                    }
                )
                tab = self.store.open_or_append_tab(
                    sid,
                    url,
                    tab_id=tid,
                    profile=prof,
                    pinned=pin,
                    active=not bg,
                    host_mode=hmode,
                    owner_client="worker",
                )
                self.publish_event("tab.opened", {"tab": tab})
                self._schedule_remote_mirror_for_session(sid)
                return tab

            gui_clients = self._app_clients(sid)
            req_tid = str(p.get("tab_id") or "").strip() or None
            tab = self.store.open_or_append_tab(
                sid,
                url,
                tab_id=req_tid,
                profile=prof,
                pinned=pin,
                active=not bg,
                host_mode="embedded",
                owner_client=gui_clients[0].client_id if (gui_clients and not bg) else "",
            )
            if not gui_clients:
                self.store.enqueue_pending(
                    sid,
                    "tab.open",
                    {
                        "tab_id": tab["tab_id"],
                        "url": url,
                        "pin": pin,
                        "profile": prof,
                        "background": bg,
                    },
                )
            self.publish_event("tab.opened", {"tab": tab, "background": bg})
            self._schedule_remote_mirror_for_session(sid)
            return tab

        if method == "tab.close":
            tid = self._resolve_tab_id(p)
            cur = self.store.get_tab(tid)
            if not cur:
                raise RpcFail(ERR_NOT_FOUND, f"标签 {tid} 不存在", "notfound")
            if cur.get("owner_client") == "worker" or (
                self.worker.running() and tid in self.worker.active_tabs
            ):
                await self.worker.destroy_tab(tid)
            self._tab_load_events.pop(tid, None)
            self._tab_boot_locks.pop(tid, None)
            closed = self.store.close_tab(tid)
            self.publish_event("tab.closed", {"tab_id": tid, "session_id": cur["session_id"]})
            self._schedule_remote_mirror_for_session(cur["session_id"])
            return {"closed": tid, "tab": closed}

        if method == "tab.claim":
            tid = self._resolve_tab_id(p)
            cur = self.store.get_tab(tid)
            if not cur:
                raise RpcFail(ERR_NOT_FOUND, f"标签 {tid} 不存在", "notfound")
            prev_owner = cur.get("owner_client") or ""
            handoff: dict[str, Any] = {}
            if prev_owner == "worker":
                handoff = await self._export_from_worker(tid, cur["url"], destroy=True)
            elif (
                prev_owner
                and prev_owner != conn.client_id
                and prev_owner in self.clients
            ):
                prev_conn = self.clients[prev_owner]
                try:
                    res = await self._call_client(
                        prev_conn,
                        "tab.yield",
                        tid,
                        {},
                        timeout=5.0,
                        require_remote_control=False,
                    )
                    if isinstance(res, dict):
                        handoff = res
                except Exception:
                    pass
            ckpt = handoff.get("checkpoint") if isinstance(handoff, dict) else None
            fields: dict[str, Any] = {
                "host_mode": "embedded",
                "owner_client": conn.client_id,
                "active": True,
            }
            if isinstance(ckpt, dict):
                fields["scroll_x"] = int(ckpt.get("sx") or cur.get("scroll_x") or 0)
                fields["scroll_y"] = int(ckpt.get("sy") or cur.get("scroll_y") or 0)
                fields["scroll_ratio"] = float(
                    ckpt.get("ratio") or cur.get("scroll_ratio") or 0.0
                )
                fields["media_time"] = float(ckpt.get("mediaTime") or 0.0)
                if "drafts" in ckpt:
                    fields["drafts_json"] = json.dumps(
                        ckpt["drafts"], ensure_ascii=False
                    )
                if "anchor" in ckpt:
                    fields["anchor_json"] = json.dumps(
                        ckpt["anchor"], ensure_ascii=False
                    )
            if isinstance(handoff.get("url"), str) and handoff["url"]:
                fields["url"] = handoff["url"]
            updated = self.store.update_tab(tid, **fields)
            self.publish_event(
                "tab.claimed",
                {"tab": updated, "new_owner": conn.client_id, "prev_owner": prev_owner},
            )
            return {"tab": updated, "handoff": handoff}

        if method == "activity.list":
            only_blocked = bool(p.get("only_blocked", False))
            tabs = self.store.list_tabs(p.get("session_id"))
            items = [
                t
                for t in tabs
                if (t["need_human"] if only_blocked else t["act_state"] != "idle")
            ]
            return {"activities": items}

        if method == "activity.set":
            tid = self._resolve_tab_id(p)
            state = str(p.get("state") or "working")
            if state not in ("idle", "working", "blocked", "done", "error"):
                raise RpcFail(ERR_USAGE, f"非法状态 {state!r}", "usage")
            need_human = _as_bool(p.get("need_human"), state == "blocked")
            updated = self.store.update_tab(
                tid,
                act_state=state,
                act_kind=str(p.get("kind") or ""),
                act_msg=str(p.get("msg") or ""),
                need_human=need_human,
            )
            if not updated:
                raise RpcFail(ERR_NOT_FOUND, f"标签 {tid} 不存在", "notfound")
            self.publish_event("activity.changed", {"tab": updated})
            return {"tab": updated}

        if method == "activity.resolve":
            tid = self._resolve_tab_id(p)
            updated = self.store.update_tab(
                tid,
                act_state="idle",
                act_kind="",
                act_msg="",
                need_human=False,
            )
            if not updated:
                raise RpcFail(ERR_NOT_FOUND, f"标签 {tid} 不存在", "notfound")
            payload = {
                "tab_id": tid,
                "resolved": True,
                "url": updated["url"],
                "title": updated["title"],
                "result": p.get("result"),
            }
            self.publish_event("activity.resolved", payload)
            return payload

        if method == "prompt.request":
            apps = [c for c in self._app_clients() if c.remote_control]
            if not apps:
                raise RpcFail(
                    ERR_BLOCKED,
                    "没有已开启 Remote Control 的 Emacs 客户端可响应交互弹窗",
                    "blocked",
                    need="human",
                )
            pid = gen_id("prm")
            fut: asyncio.Future[dict[str, Any]] = (
                asyncio.get_running_loop().create_future()
            )
            self.prompts[pid] = fut
            self.publish_event(
                "prompt.requested",
                {
                    "prompt_id": pid,
                    "title": str(p.get("title") or "Browser Prompt"),
                    "choices": p.get("choices") or [],
                },
            )
            timeout = float(p.get("timeout") or 120.0)
            try:
                ans = await asyncio.wait_for(fut, timeout=timeout)
                self.publish_event("prompt.dismissed", {"prompt_id": pid})
                return ans
            finally:
                self.prompts.pop(pid, None)

        if method == "prompt.reply":
            pid = str(p.get("prompt_id") or "")
            fut = self.prompts.get(pid)
            if fut and not fut.done():
                fut.set_result(
                    {"ok": True, "value": p.get("value"), "client": conn.label}
                )
            return {"ok": True}

        if method == "remote.status":
            live_map = load_live_remotes(self.runtime_dir)
            for slug, gw in self._remote_gateways.items():
                entry = gw.to_entry()
                if slug in self._remote_links:
                    entry["peer_federated"] = self._remote_links[slug].connected
                live_map[slug] = entry
            remotes = [public_remote_view(v) for v in live_map.values()]
            return {"count": len(remotes), "remotes": remotes}

        if method == "remote.connect":
            host = str(p.get("host") or "").strip()
            if not host:
                raise RpcFail(ERR_USAGE, "remote.connect 缺少 host", "usage")
            ssh_port = int(p["ssh_port"]) if p.get("ssh_port") else None
            local_sid = str(p.get("session_id") or "").strip() or None
            remote_sid = str(p.get("remote_session") or "default").strip() or "default"
            egress_mode = str(p.get("egress_mode") or "split").strip() or "split"
            transport_pref = str(p.get("transport") or "auto").strip() or "auto"
            force_rec = _as_bool(p.get("reconnect"), False)
            allow_offline = _as_bool(p.get("allow_offline"), False)
            slug = sanitize_remote_slug(host, ssh_port)
            fetch_ok = False
            remote_storage_raw: dict[str, Any] = {}

            if (
                slug in self._remote_gateways
                and not force_rec
                and self._remote_gateways[slug].remote_session_id == remote_sid
                and (not local_sid or self._remote_gateways[slug].session_id == local_sid)
            ):
                gw = self._remote_gateways[slug]
                if p.get("egress_mode") in ("split", "full"):
                    gw.set_egress_mode(egress_mode)
                if slug in self._remote_links:
                    await self._remote_links[slug].flush_pending(timeout=4.0)
                entry = gw.to_entry()
                reused = True
                rtabs, cks_by_tab = [], {}
                if entry.get("has_remote_broker") and gw.link_state == "connected":
                    try:
                        rtabs, cks_by_tab = await to_thread_compat(
                            fetch_remote_tabs_and_cookies_via_tunnel, entry
                        )
                        fetch_ok = True
                    except Exception:
                        fetch_ok = False
                    if fetch_ok and gw.rpc_port:
                        try:
                            sres = await to_thread_compat(
                                call_forwarded_remote_broker,
                                gw.rpc_port,
                                gw.remote_token,
                                remote_sid,
                                "storage.sync",
                                {"session_id": remote_sid, "direction": "pull"},
                                3.0,
                            )
                            if isinstance(sres, dict) and isinstance(sres.get("origins"), dict):
                                remote_storage_raw = sres["origins"]
                        except Exception:
                            pass
            else:
                if slug in self._remote_links:
                    await self._remote_links.pop(slug).stop()
                if slug in self._remote_gateways:
                    await self._remote_gateways.pop(slug).stop()
                await self._close_loopback_forwards(slug)
                gw = ManagedRemoteGateway(
                    self.runtime_dir,
                    host,
                    ssh_port=ssh_port,
                    local_session_id=local_sid,
                    remote_session=remote_sid,
                    remote_dir=p.get("remote_dir"),
                    remote_runtime_dir=p.get("remote_runtime_dir"),
                    remote_store_dir=p.get("remote_store_dir"),
                    egress_mode=egress_mode,
                    transport_pref=transport_pref,
                    on_state_change=self._on_gateway_state_change,
                    on_ports_change=self._on_gateway_ports_change,
                )
                entry, rtabs, cks_by_tab = await gw.start(allow_offline=allow_offline)
                self._remote_gateways[slug] = gw
                reused = False
                fetch_ok = bool(gw.link_state == "connected" and gw.has_remote_broker)
                if gw.initial_probe_fetched and gw.initial_storage_vault:
                    remote_storage_raw = gw.initial_storage_vault
                elif fetch_ok and gw.rpc_port and gw.remote_token:
                    try:
                        sres = await to_thread_compat(
                            call_forwarded_remote_broker,
                            gw.rpc_port,
                            gw.remote_token,
                            remote_sid,
                            "storage.sync",
                            {"session_id": remote_sid, "direction": "pull"},
                            3.0,
                        )
                        if isinstance(sres, dict) and isinstance(sres.get("origins"), dict):
                            remote_storage_raw = sres["origins"]
                    except Exception:
                        pass
                if (gw.has_remote_broker and gw.rpc_port > 0 and gw.remote_token) or (
                    allow_offline and gw.link_state == "offline"
                ):
                    self._remote_links[slug] = RemotePeerSessionLink(
                        self,
                        gw,
                        needs_initial_reconcile=(gw.link_state != "connected"),
                    )

            sid = entry["session_id"]
            prof = entry["profile"]
            proxy_url = entry["proxy"]
            offline_cached = not fetch_ok and (
                gw.link_state != "connected" or bool(gw.has_remote_broker)
            )
            if fetch_ok or (gw.link_state == "connected" and not gw.has_remote_broker):
                # Rewrite any remote loopback tab URLs BEFORE importing into local Shadow WAL
                norm_rtabs: list[dict[str, Any]] = []
                for rt in rtabs:
                    if isinstance(rt, dict):
                        rcopy = dict(rt)
                        if rcopy.get("url"):
                            rcopy["url"] = await self._ensure_remote_loopback_url(
                                str(rcopy["url"]), sid, prof
                            )
                        if rcopy.get("history_json"):
                            rcopy["history_json"] = await self._remap_remote_history_json(
                                rcopy["history_json"], sid, prof
                            )
                        norm_rtabs.append(rcopy)
                imported, active_tab = self._import_remote_tabs_into_session(
                    sid,
                    prof,
                    norm_rtabs,
                    authoritative=bool(fetch_ok and gw.has_remote_broker),
                )
            else:
                # Offline or transient fetch failure: preserve cached local Shadow WAL tabs!
                self.store.ensure_session(sid, label=sid, scope="remote")
                imported = self.store.list_tabs(sid)
                for ct in imported:
                    cu = str(ct.get("url") or "")
                    if cu:
                        nu = await self._ensure_remote_loopback_url(cu, sid, prof)
                        if nu != cu:
                            self.store.update_tab(ct["tab_id"], url=nu)
                imported = self.store.list_tabs(sid)
                active_tab = next(
                    (t for t in imported if t.get("active")),
                    (imported[-1] if imported else None),
                )

            # Merge pulled remote cookies + vault cookies + origin localStorage/sessionStorage vault
            vault_cks: list[Any] = []
            if (
                fetch_ok
                and not reused
                and not gw.initial_probe_fetched
                and gw.rpc_port
                and gw.remote_token
            ):
                try:
                    vres = await to_thread_compat(
                        call_forwarded_remote_broker,
                        gw.rpc_port,
                        gw.remote_token,
                        remote_sid,
                        "cookies.sync",
                        {"session_id": remote_sid, "direction": "pull"},
                        3.0,
                    )
                    if isinstance(vres, dict) and isinstance(vres.get("cookies"), list):
                        vault_cks = vres["cookies"]
                except Exception:
                    pass
            pulled_cks: list[Any] = list(vault_cks)
            for tab_cks in cks_by_tab.values():
                if isinstance(tab_cks, list):
                    pulled_cks.extend(tab_cks)
            all_initial_cks = (
                self._merge_cookie_vault(sid, pulled_cks)
                if pulled_cks
                else self._load_cookie_vault(sid)
            )
            mapped_storage = (
                await self._map_remote_storage_origins(remote_storage_raw, sid, prof)
                if remote_storage_raw
                else {}
            )
            all_initial_storage = (
                self._merge_storage_vault(sid, mapped_storage)
                if mapped_storage
                else self._load_storage_vault(sid)
            )

            open_url = str(p.get("url") or "").strip()
            if open_url and "://" not in open_url and not open_url.startswith("about:"):
                open_url = "https://" + open_url
            open_mode = str(p.get("open_mode") or "auto")
            opened_tab: dict[str, Any] | None = None

            target_url = open_url or (active_tab["url"] if active_tab else "")
            if target_url:
                target_url = await self._ensure_remote_loopback_url(
                    target_url, sid, prof
                )
            target_tid = (
                gen_id("tab")
                if open_url
                else (active_tab["tab_id"] if active_tab else gen_id("tab"))
            )
            target_cks = all_initial_cks
            target_ckpt = (
                {
                    "sx": int(active_tab.get("scroll_x") or 0),
                    "sy": int(active_tab.get("scroll_y") or 0),
                    "ratio": float(active_tab.get("scroll_ratio") or 0.0),
                }
                if (not open_url and active_tab)
                else {}
            )

            if open_mode != "none" and target_url:
                gui_apps = self._app_clients()
                if open_mode == "auto":
                    if conn.kind == "emacs-gui" or gui_apps:
                        eff_mode = "embedded"
                    elif has_local_desktop_gui(APP_ROOT):
                        eff_mode = "floating"
                    else:
                        eff_mode = "headless"
                else:
                    eff_mode = open_mode

                if eff_mode in ("floating", "headless"):
                    worker_store = self._profile_worker_store(prof)
                    await self.worker.spawn_tab(
                        {
                            "tab_id": target_tid,
                            "mode": eff_mode,
                            "url": target_url,
                            "title": (
                                active_tab.get("title") or target_url
                                if (not open_url and active_tab)
                                else target_url
                            ),
                            "profile_dir": str(worker_store),
                            "proxy": proxy_url,
                            "activate": (eff_mode == "floating")
                            and _as_bool(p.get("activate"), True),
                            "cookies": target_cks,
                            "checkpoint": target_ckpt,
                        }
                    )
                    if open_url or not active_tab:
                        opened_tab = self.store.open_or_append_tab(
                            sid,
                            target_url,
                            tab_id=target_tid,
                            profile=prof,
                            active=True,
                            host_mode=eff_mode,
                            owner_client="worker",
                        )
                    else:
                        opened_tab = (
                            self.store.update_tab(
                                active_tab["tab_id"],
                                host_mode=eff_mode,
                                owner_client="worker",
                                active=True,
                            )
                            or active_tab
                        )
                    self.publish_event("tab.opened", {"tab": opened_tab})
                else:
                    target_gui = conn if conn.kind == "emacs-gui" else (gui_apps[0] if gui_apps else None)
                    if open_url:
                        opened_tab = self.store.open_or_append_tab(
                            sid,
                            target_url,
                            tab_id=target_tid,
                            profile=prof,
                            active=True,
                            host_mode="embedded",
                            owner_client=target_gui.client_id if target_gui else "",
                        )
                    elif active_tab:
                        opened_tab = (
                            self.store.update_tab(
                                active_tab["tab_id"],
                                host_mode="embedded",
                                owner_client=target_gui.client_id if target_gui else "",
                                active=True,
                            )
                            or active_tab
                        )
                    if opened_tab and target_gui and target_gui.client_id != conn.client_id:
                        try:
                            await self._call_client(
                                target_gui,
                                "tab.receive_attach",
                                opened_tab["tab_id"],
                                {
                                    "tab": opened_tab,
                                    "handoff": {
                                        "url": target_url,
                                        "cookies": target_cks,
                                        "storage": all_initial_storage,
                                        "checkpoint": target_ckpt,
                                    },
                                },
                                timeout=10.0,
                                require_remote_control=False,
                            )
                        except Exception:
                            pass
                        self.publish_event("tab.opened", {"tab": opened_tab})
                    elif opened_tab and open_url:
                        self.publish_event("tab.opened", {"tab": opened_tab})
                if open_url:
                    self._schedule_remote_mirror_for_session(sid)

            final_tabs = self.store.list_tabs(sid)
            entry = gw.to_entry()
            if slug in self._remote_links:
                entry["peer_federated"] = self._remote_links[slug].connected
            pub = public_remote_view(entry)
            self.publish_event(
                "remote.connected",
                {
                    "remote": pub,
                    "offline_cached": offline_cached,
                    "synced_tabs": len(final_tabs),
                    "opened_tab": opened_tab,
                    "handoff_cookies": all_initial_cks,
                    "handoff_storage": all_initial_storage,
                    "handoff_checkpoint": target_ckpt if opened_tab else {},
                },
            )
            self.publish_event("remote.health", {"remote": pub})
            return {
                "remote": pub,
                "reused": reused,
                "offline_cached": offline_cached,
                "synced_tabs": len(final_tabs),
                "tabs": final_tabs,
                "opened_tab": opened_tab,
                "handoff_cookies": all_initial_cks,
                "handoff_storage": all_initial_storage,
                "handoff_checkpoint": target_ckpt if opened_tab else {},
            }

        if method == "remote.sync":
            gw = self._resolve_remote_gateway(p.get("host"))
            if gw.slug in self._remote_links:
                await self._remote_links[gw.slug].flush_pending(timeout=4.0)
            entry_sel = gw.to_entry()
            rtabs, cks_by_tab = await to_thread_compat(
                fetch_remote_tabs_and_cookies_via_tunnel, entry_sel
            )
            norm_rtabs = []
            for rt in rtabs:
                if isinstance(rt, dict):
                    rcopy = dict(rt)
                    if rcopy.get("url"):
                        rcopy["url"] = await self._ensure_remote_loopback_url(
                            str(rcopy["url"]), gw.session_id, gw.profile
                        )
                    if rcopy.get("history_json"):
                        rcopy["history_json"] = await self._remap_remote_history_json(
                            rcopy["history_json"], gw.session_id, gw.profile
                        )
                    norm_rtabs.append(rcopy)
            imported, _act = self._import_remote_tabs_into_session(
                gw.session_id,
                gw.profile,
                norm_rtabs,
                authoritative=bool(gw.has_remote_broker),
            )
            merged_cks: list[Any] = []
            if gw.has_remote_broker and gw.rpc_port:
                try:
                    vres = await to_thread_compat(
                        call_forwarded_remote_broker,
                        gw.rpc_port,
                        gw.remote_token,
                        gw.remote_session_id,
                        "cookies.sync",
                        {"session_id": gw.remote_session_id, "direction": "pull"},
                        3.0,
                    )
                    if isinstance(vres, dict) and isinstance(vres.get("cookies"), list):
                        merged_cks.extend(vres["cookies"])
                except Exception:
                    pass
                try:
                    sres = await to_thread_compat(
                        call_forwarded_remote_broker,
                        gw.rpc_port,
                        gw.remote_token,
                        gw.remote_session_id,
                        "storage.sync",
                        {"session_id": gw.remote_session_id, "direction": "pull"},
                        3.0,
                    )
                    if isinstance(sres, dict) and isinstance(sres.get("origins"), dict) and sres["origins"]:
                        mapped_st = await self._map_remote_storage_origins(
                            sres["origins"], gw.session_id, gw.profile
                        )
                        self._merge_storage_vault(gw.session_id, mapped_st)
                        self.publish_event(
                            "remote.storage",
                            {
                                "session_id": gw.session_id,
                                "profile": gw.profile,
                                "origins": mapped_st,
                            },
                        )
                except Exception:
                    pass
            for ckl in cks_by_tab.values():
                if isinstance(ckl, list):
                    merged_cks.extend(ckl)
            if merged_cks:
                all_cks = self._merge_cookie_vault(gw.session_id, merged_cks)
                self.publish_event(
                    "remote.cookies",
                    {"session_id": gw.session_id, "profile": gw.profile, "cookies": all_cks},
                )
            snap = self.store.get_session(gw.session_id)
            self.publish_event(
                "session.synced",
                {
                    "session_id": gw.session_id,
                    "source_client": "remote-bridge",
                    "tabs": snap["tabs"],
                },
            )
            return {
                "remote": public_remote_view(gw.to_entry()),
                "synced_tabs": len(imported),
                "tabs": imported,
            }

        if method == "remote.egress":
            gw = self._resolve_remote_gateway(p.get("host"))
            req_mode = str(p.get("mode") or "toggle").strip().lower()
            if req_mode == "toggle":
                req_mode = "full" if gw.egress_mode == "split" else "split"
            updated_entry = gw.set_egress_mode(req_mode)
            return {"ok": True, "egress_mode": gw.egress_mode, "remote": public_remote_view(updated_entry)}

        if method == "remote.ports":
            gw = self._resolve_remote_gateway(p.get("host"))
            ports = await gw.refresh_ports()
            opened_url = ""
            if p.get("open_port"):
                op = int(p["open_port"])
                opened_url = await self._ensure_remote_loopback_url(
                    f"http://localhost:{op}", gw.session_id, gw.profile
                )
            return {
                "host": gw.host,
                "slug": gw.slug,
                "session_id": gw.session_id,
                "profile": gw.profile,
                "ports": ports,
                "opened_url": opened_url,
            }

        if method == "remote.push_cookies":
            sid = str(p.get("session_id") or "")
            prof = str(p.get("profile") or "")
            cks = p.get("cookies") if isinstance(p.get("cookies"), list) else []
            act_doms = (
                [str(d) for d in p["active_domains"] if d]
                if isinstance(p.get("active_domains"), list)
                else None
            )
            pushed = False
            for slug, gw in self._remote_gateways.items():
                if (sid and gw.session_id == sid) or (prof and gw.profile == prof):
                    self._merge_cookie_vault(
                        gw.session_id, cks, active_domains=act_doms
                    )
                    if slug in self._remote_links:
                        self._remote_links[slug].enqueue_cookies(cks, act_doms)
                        pushed = True
            return {"ok": True, "queued": pushed, "count": len(cks)}

        if method == "remote.push_storage":
            sid = str(p.get("session_id") or "")
            prof = str(p.get("profile") or "")
            orig = str(p.get("origin") or "").strip()
            items = p.get("items") if isinstance(p.get("items"), dict) else {}
            allow_e = _as_bool(p.get("allow_empty"), False)
            clean_items = {
                str(k): str(v)
                for k, v in list(items.items())[:128]
                if isinstance(k, str) and isinstance(v, str) and len(v) <= 32768
            }
            pushed = False
            for slug, gw in self._remote_gateways.items():
                if (sid and gw.session_id == sid) or (prof and gw.profile == prof):
                    canon_orig = self._canonicalize_remote_url(slug, orig).rstrip("/")
                    if canon_orig.startswith(("http://", "https://")):
                        self._merge_storage_vault(
                            gw.session_id,
                            {canon_orig: clean_items},
                            allow_empty=allow_e,
                        )
                        if slug in self._remote_links:
                            self._remote_links[slug].enqueue_storage(
                                canon_orig, clean_items, allow_empty=allow_e
                            )
                            pushed = True
            return {"ok": True, "queued": pushed, "count": len(clean_items)}

        if method == "remote.rebind_p2p":
            gw = self._resolve_remote_gateway(p.get("host"))
            if not gw.mux or gw.mux.closed:
                raise RpcFail(ERR_CONFLICT, "当前远端连接未处于 P2P UDP 模式", "conflict")
            new_port = await gw.mux.rebind_local_socket()
            await asyncio.sleep(0.06)
            return {
                "ok": True,
                "new_local_udp_port": new_port,
                "transport": gw.transport_mode,
                "rtt_ms": round(gw.mux.srtt_ms, 2),
                "roam_count": gw.mux.roam_count,
            }

        if method == "remote.forward_url":
            raw_u = str(p.get("url") or "").strip()
            resolved = await self._ensure_remote_loopback_url(
                raw_u,
                str(p.get("session_id") or "") or None,
                str(p.get("profile") or "") or None,
            )
            return {"url": resolved}

        if method == "remote.disconnect":
            target = str(p.get("host") or "").strip() or None
            close_tabs = _as_bool(p.get("close_tabs"), False)
            stopped: list[dict[str, Any]] = []
            if not target or target == "all":
                slugs = list(self._remote_gateways.keys())
            else:
                cand_slug = sanitize_remote_slug(target)
                slugs = [
                    s
                    for s, gw in self._remote_gateways.items()
                    if target in (s, cand_slug, gw.host, gw.session_id, gw.profile)
                ]
            for s in slugs:
                if s in self._remote_links:
                    await self._remote_links.pop(s).stop()
                if s in self._remote_gateways:
                    stopped.append(await self._remote_gateways.pop(s).stop())
            # Clean any leftover external entries in remotes.json as well
            try:
                ext_stopped = disconnect_remote_tunnels(self.runtime_dir, target if not stopped else None)
                if not stopped:
                    stopped.extend(ext_stopped)
            except RpcFail:
                if not stopped:
                    raise
            for st_entry in stopped:
                await self._close_loopback_forwards(str(st_entry.get("slug") or ""))
            if close_tabs:
                for st_entry in stopped:
                    rprof = st_entry.get("profile")
                    rsid = st_entry.get("session_id")
                    for t in self.store.list_tabs(rsid):
                        if t.get("profile") == rprof and t.get("owner_client") == "worker":
                            await self.worker.destroy_tab(t["tab_id"])
                            self.store.close_tab(t["tab_id"])
            self.publish_event("remote.disconnected", {"stopped": stopped})
            return {"count": len(stopped), "stopped": stopped}

        if method == "server.dev_ports":
            return {"ports": scan_listening_dev_ports(exclude_ports=self._internal_ports())}

        if method == "static.mount":
            raw_p = str(p.get("path") or "").strip()
            if not raw_p:
                raise RpcFail(ERR_USAGE, "static.mount 缺少 path", "usage")
            return await self._mount_local_static_path(raw_p)

        if method == "fs.list":
            return self._fs_list_local(str(p.get("path") or ""))

        if method == "fs.read_chunk":
            raw_p = str(p.get("path") or "").strip()
            if not raw_p:
                raise RpcFail(ERR_USAGE, "fs.read_chunk 缺少 path", "usage")
            return await to_thread_compat(
                self._fs_read_chunk_local,
                raw_p,
                int(p.get("offset") or 0),
                int(p.get("length") or 262144),
            )

        if method == "download.start":
            dl_id = str(p.get("download_id") or "").strip() or gen_id("rdl")
            u = str(p.get("url") or "").strip()
            if not u:
                raise RpcFail(ERR_USAGE, "download.start 缺少 url", "usage")
            cks = p.get("cookies") if isinstance(p.get("cookies"), list) else None
            if cks is None:
                cks = self._load_cookie_vault(str(p.get("session_id") or conn.session_id or "default"))
            return await self._start_direct_download(
                download_id=dl_id,
                url=u,
                dest_dir=str(p.get("dest_dir") or "") or None,
                filename=str(p.get("filename") or "") or None,
                cookies=cks,
                referer=str(p.get("referer") or ""),
                user_agent=str(p.get("user_agent") or ""),
            )

        if method == "download.cancel":
            dl_id = str(p.get("download_id") or "").strip()
            rec = self._active_downloads.get(dl_id)
            if not rec:
                return {"ok": False, "download_id": dl_id}
            rec["cancel_ev"].set()
            return {"ok": True, "download_id": dl_id}

        if method == "remote.fs_list":
            gw = self._resolve_remote_gateway(p.get("host"))
            return await self._call_remote_gateway_rpc(
                gw, "fs.list", {"path": str(p.get("path") or "")}, timeout=8.0
            )

        if method == "remote.stage_upload":
            gw = self._resolve_remote_gateway(p.get("host"))
            rpath = str(p.get("remote_path") or "").strip()
            if not rpath:
                raise RpcFail(ERR_USAGE, "remote.stage_upload 缺少 remote_path", "usage")
            stage_root = self.runtime_dir / "upload-stage"
            stage_root.mkdir(parents=True, exist_ok=True)
            try:
                os.chmod(stage_root, 0o700)
            except OSError:
                pass
            now_s = time.time()
            for old in list(stage_root.iterdir()):
                try:
                    if now_s - old.stat().st_mtime > 7200:
                        if old.is_dir():
                            for ch in old.iterdir():
                                ch.unlink(missing_ok=True)
                            old.rmdir()
                        else:
                            old.unlink(missing_ok=True)
                except OSError:
                    pass
            slot_dir = stage_root / gen_id("up")
            slot_dir.mkdir(parents=True, exist_ok=True)
            offset = 0
            local_file: Path | None = None
            total_size = 0
            fname = os.path.basename(rpath.rstrip("/")) or "upload.bin"
            try:
                while True:
                    chunk_res = await self._call_remote_gateway_rpc(
                        gw,
                        "fs.read_chunk",
                        {"path": rpath, "offset": offset, "length": 262144},
                        timeout=20.0,
                    )
                    if local_file is None:
                        fname = re.sub(
                            r"[/\\:\x00]+",
                            "_",
                            str(chunk_res.get("name") or fname),
                        ).strip() or "upload.bin"
                        total_size = int(chunk_res.get("size") or 0)
                        local_file = slot_dir / fname
                        fd = os.open(
                            str(local_file), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600
                        )
                        os.close(fd)
                    raw_b = base64.b64decode(str(chunk_res.get("data_b64") or ""))
                    if raw_b:
                        with local_file.open("ab") as fp:
                            fp.write(raw_b)
                        offset += len(raw_b)
                    if chunk_res.get("eof") or not raw_b:
                        break
            except Exception:
                if local_file and local_file.exists():
                    local_file.unlink(missing_ok=True)
                try:
                    slot_dir.rmdir()
                except OSError:
                    pass
                raise
            return {
                "ok": True,
                "host": gw.host,
                "remote_path": rpath,
                "local_path": str(local_file),
                "name": fname,
                "size": total_size,
            }

        if method == "remote.open_file":
            gw = self._resolve_remote_gateway(p.get("host") or p.get("node"))
            rpath = str(p.get("remote_path") or p.get("path") or "").strip()
            if not rpath:
                raise RpcFail(ERR_USAGE, "remote.open_file 缺少 remote_path", "usage")
            bg = _as_bool(p.get("background"), False)
            open_tab = _as_bool(p.get("open_tab"), True)
            mres = await self._call_remote_gateway_rpc(
                gw, "static.mount", {"path": rpath}, timeout=8.0
            )
            raw_u = str(mres.get("url") or "")
            if not raw_u:
                raise RpcFail(ERR_INTERNAL, "远端静态文件挂载未返回 URL", "internal")
            mapped_u = await self._ensure_remote_loopback_url(
                raw_u, gw.session_id, gw.profile
            )
            resolved_p = str(mres.get("path") or rpath)
            canon_u = (
                f"mesh://{gw.host}{resolved_p}"
                if resolved_p.startswith("/")
                else f"mesh://{gw.host}/{resolved_p}"
            )
            m_pfx = ""
            s_idx = mapped_u.find("/s/")
            if s_idx >= 0:
                sl = mapped_u.find("/", s_idx + 3)
                if sl >= 0:
                    m_pfx = mapped_u[: sl + 1]
            root_d = str(mres.get("root_dir") or "").rstrip("/")
            if not root_d and "/" in resolved_p and not mres.get("is_dir"):
                root_d = resolved_p.rsplit("/", 1)[0]
            d_pfx = (
                (f"mesh://{gw.host}{root_d}/" if root_d.startswith("/") else f"mesh://{gw.host}/{root_d}/")
                if root_d
                else ""
            )
            title = str(mres.get("name") or "")
            tab = None
            if open_tab:
                tab = self.store.open_or_append_tab(
                    gw.session_id,
                    mapped_u,
                    title=title,
                    profile=gw.profile,
                    active=not bg,
                    host_mode="embedded",
                    owner_client="",
                )
                self.publish_event(
                    "tab.opened",
                    {"tab": tab, "background": bg, "canonical_url": canon_u},
                )
                self._schedule_remote_mirror_for_session(gw.session_id)
            return {
                "ok": True,
                "host": gw.host,
                "session_id": gw.session_id,
                "profile": gw.profile,
                "remote_path": resolved_p,
                "canonical_url": canon_u,
                "mount_prefix": m_pfx,
                "mesh_dir_prefix": d_pfx,
                "title": title,
                "url": mapped_u,
                "tab": tab,
            }

        if method == "remote.download_start":
            gw = self._resolve_remote_gateway(p.get("host"))
            raw_u = str(p.get("url") or "").strip()
            if not raw_u:
                raise RpcFail(ERR_USAGE, "remote.download_start 缺少 url", "usage")
            canon_u = self._canonicalize_remote_url(gw.slug, raw_u)
            passed_cks = p.get("cookies") if isinstance(p.get("cookies"), list) else []
            vault_cks = self._load_cookie_vault(gw.session_id)
            merged_cks = list(passed_cks) + list(vault_cks)
            dl_id = str(p.get("download_id") or "").strip() or gen_id("rdl")
            res = await self._call_remote_gateway_rpc(
                gw,
                "download.start",
                {
                    "download_id": dl_id,
                    "session_id": gw.remote_session_id,
                    "url": canon_u,
                    "dest_dir": str(p.get("dest_dir") or ""),
                    "filename": str(p.get("filename") or ""),
                    "cookies": merged_cks,
                    "referer": self._canonicalize_remote_url(
                        gw.slug, str(p.get("referer") or "")
                    ),
                    "user_agent": str(p.get("user_agent") or ""),
                },
                timeout=12.0,
            )
            out = dict(res)
            out["host"] = gw.host
            out["slug"] = gw.slug
            out["session_id"] = gw.session_id
            out["profile"] = gw.profile
            return out

        if method == "remote.download_cancel":
            gw = self._resolve_remote_gateway(p.get("host"))
            dl_id = str(p.get("download_id") or "").strip()
            return await self._call_remote_gateway_rpc(
                gw, "download.cancel", {"download_id": dl_id}, timeout=6.0
            )

        if method == "client.perform":
            return await self._handle_client_perform(p)

        if method.startswith(RUST_KERNEL_ONLY_RPC_PREFIXES):
            raise RpcFail(
                ERR_METHOD_NOT_FOUND,
                f"RPC method `{method}` requires the native Rust kernel (`egfx-meshd`); "
                f"currently running `{FALLBACK_ENGINE}`.",
                "unsupported",
                need="rust-kernel",
                hint=RUST_KERNEL_INSTALL_HINT,
            )

        raise RpcFail(ERR_USAGE, f"未知 RPC 方法: {method}", "usage")

    def _resolve_tab_id(self, p: dict[str, Any]) -> str:
        tid = str(p.get("tab_id") or "").strip()
        if tid:
            if self.store.get_tab(tid):
                return tid
            # Allow suffix matching like `rex`
            matches = [
                t["tab_id"]
                for t in self.store.list_tabs(p.get("session_id"))
                if t["tab_id"].endswith(tid)
            ]
            if len(matches) == 1:
                return matches[0]
            if len(matches) > 1:
                raise RpcFail(ERR_CONFLICT, f"标签后缀 {tid!r} 匹配到多个标签", "conflict")
            raise RpcFail(ERR_NOT_FOUND, f"找不到标签 {tid!r}", "notfound")
        sid = str(p.get("session_id") or "default")
        sess = self.store.get_session(sid)
        if sess.get("active_tab_id"):
            return str(sess["active_tab_id"])
        if sess["tabs"]:
            return str(sess["tabs"][-1]["tab_id"])
        raise RpcFail(
            ERR_NOT_FOUND,
            f"会话 {sid!r} 中当前没有打开的标签",
            "notfound",
            hint="先用 egfx-browser-ctl open <URL> 打开一个页面",
        )

    async def _ensure_headless_tab_live(
        self, tab_id: str, *, wait_initial_load: bool = True
    ) -> dict[str, Any]:
        tab = self.store.get_tab(tab_id)
        if not tab:
            raise RpcFail(ERR_NOT_FOUND, f"标签 {tab_id} 不存在", "notfound")
        if self.worker.running() and tab_id in self.worker.active_tabs:
            return tab
        lock = self._tab_boot_locks.setdefault(tab_id, asyncio.Lock())
        async with lock:
            tab = self.store.get_tab(tab_id)
            if not tab:
                raise RpcFail(ERR_NOT_FOUND, f"标签 {tab_id} 不存在", "notfound")
            if self.worker.running() and tab_id in self.worker.active_tabs:
                return tab
            lev = asyncio.Event()
            self._tab_load_events[tab_id] = lev
            prof = str(tab.get("profile") or "default")
            sid = str(tab.get("session_id") or "default")
            worker_store = self._profile_worker_store(prof)
            eff_proxy = self._effective_proxy(None, sid, prof)
            cks = self._load_cookie_vault(sid)
            ckpt = {
                "sx": int(tab.get("scroll_x") or 0),
                "sy": int(tab.get("scroll_y") or 0),
                "ratio": float(tab.get("scroll_ratio") or 0.0),
            }
            url = str(tab.get("url") or "about:blank")
            await self.worker.spawn_tab(
                {
                    "tab_id": tab_id,
                    "mode": "headless",
                    "url": url,
                    "title": str(tab.get("title") or ""),
                    "zoom": float(tab.get("zoom") or 1.0),
                    "muted": bool(tab.get("muted")),
                    "profile_dir": str(worker_store),
                    "proxy": eff_proxy,
                    "cookies": cks,
                    "checkpoint": ckpt,
                }
            )
            tab = (
                self.store.update_tab(
                    tab_id, host_mode="headless", owner_client="worker"
                )
                or tab
            )
            if wait_initial_load and url and url != "about:blank":
                try:
                    await asyncio.wait_for(lev.wait(), timeout=6.5)
                    await asyncio.sleep(0.06)
                except asyncio.TimeoutError:
                    pass
            return tab

    async def _spawn_headless_child_tab(
        self, parent_tid: str, url: str, *, background: bool = True
    ) -> None:
        parent = self.store.get_tab(parent_tid)
        sid = parent["session_id"] if parent else "default"
        prof = parent["profile"] if parent else "default"
        tid = gen_id("tab")
        self._tab_load_errors.pop(tid, None)
        await self.worker.spawn_tab(
            {
                "tab_id": tid,
                "mode": "headless",
                "url": url,
                "profile_dir": str(self._profile_worker_store(prof)),
                "proxy": self._effective_proxy(None, sid, prof),
                "cookies": self._load_cookie_vault(sid),
            }
        )
        tab = self.store.open_or_append_tab(
            sid,
            url,
            tab_id=tid,
            profile=prof,
            active=not background,
            host_mode="headless",
            owner_client="worker",
        )
        self.publish_event("tab.opened", {"tab": tab, "background": background})

    async def _export_from_worker(
        self, tab_id: str, url: str, *, destroy: bool
    ) -> dict[str, Any]:
        if not self.worker.running() or tab_id not in self.worker.active_tabs:
            return {}
        cookies: list[Any] = []
        ckpt: dict[str, Any] = {}
        live_url = url
        live_title = ""
        try:
            st = await self.worker.call("tab_info", {"tab_id": tab_id}, timeout=5.0)
            live_url = str(st.get("url") or url)
            live_title = str(st.get("title") or "")
        except Exception:
            pass
        try:
            ck_res = await self.worker.call(
                "export_cookies", {"tab_id": tab_id, "url": live_url}, timeout=6.0
            )
            raw_ck = ck_res.get("cookies")
            if isinstance(raw_ck, str):
                cookies = json.loads(raw_ck)
            elif isinstance(raw_ck, list):
                cookies = raw_ck
        except Exception:
            pass
        try:
            js_res = await self.worker.call(
                "eval_js",
                {
                    "tab_id": tab_id,
                    "script": "window.__egfxBridge&&window.__egfxBridge.captureCheckpoint(true);",
                },
                timeout=5.0,
            )
            raw_cp = str(js_res.get("value") or "")
            if raw_cp:
                ckpt = json.loads(raw_cp)
        except Exception:
            pass
        if destroy:
            await self.worker.destroy_tab(tab_id)
        return {
            "url": live_url,
            "title": live_title,
            "cookies": cookies,
            "checkpoint": ckpt,
        }

    async def _handle_client_perform(self, p: dict[str, Any]) -> Any:
        action = str(p.get("action") or "")
        args = p.get("args") or {}
        if not isinstance(args, dict):
            args = {}
        timeout = float(p.get("timeout") or 20.0)
        target_client = p.get("target_client")

        # UI-level client actions (`ui.*`) target a GUI client directly without requiring a tab
        if action.startswith("ui."):
            gui = self._resolve_gui_client(target_client, p.get("session_id"))
            return await self._call_client(gui, action, p.get("tab_id"), args, timeout=timeout)

        tid = self._resolve_tab_id(p)
        tab = self.store.get_tab(tid)
        if not tab:
            raise RpcFail(ERR_NOT_FOUND, f"标签 {tid} 不存在", "notfound")

        # Route directly to standalone native worker if tab is live in worker
        if tab.get("owner_client") == "worker" or tab.get("host_mode") in (
            "floating",
            "headless",
        ):
            if self.worker.running() and tid in self.worker.active_tabs:
                return await self._perform_on_worker(tid, tab, action, args, timeout)
            # Heal stale worker metadata left over if worker exited earlier
            healed = self.store.update_tab(tid, host_mode="embedded", owner_client="")
            if healed:
                tab = healed
                self.publish_event("tab.updated", {"tab": healed})
            if not self._app_clients(tab["session_id"]):
                raise RpcFail(
                    ERR_NOT_FOUND,
                    f"独立宿主中的标签 {tid} 已离线",
                    "notfound",
                    hint="重新执行 egfx-browser-ctl open <URL> --headless 或打开 GUI Emacs",
                )

        # If no local GUI Emacs is connected for this session and worker binary exists,
        # auto-boot the tab in the headless worker so CLI extract/eval/shot/pdf work 24/7.
        if (
            not self._app_clients(tab["session_id"])
            and action in ("page.extract", "page.eval", "page.screenshot", "page.pdf", "page.frame")
            and self.worker.binary_path()
        ):
            await self._ensure_headless_tab_live(tid, wait_initial_load=True)
            return await self._perform_on_worker(tid, tab, action, args, timeout)

        gui = self._resolve_gui_client(
            target_client, tab["session_id"], tab.get("owner_client")
        )
        return await self._call_client(gui, action, tid, args, timeout=timeout)

    async def _perform_on_worker(
        self,
        tid: str,
        tab: dict[str, Any],
        action: str,
        args: dict[str, Any],
        timeout: float,
    ) -> Any:
        if action == "page.extract":
            return await self.worker.extract_page(
                tid,
                fmt=str(args.get("format") or "md"),
                full_page=bool(args.get("full_page", True)),
                timeout=timeout,
            )
        if action == "page.eval":
            res = await self.worker.call(
                "eval_js",
                {"tab_id": tid, "script": str(args.get("script") or "")},
                timeout=timeout,
            )
            return {"ok": True, "value": res.get("value")}
        if action == "page.navigate":
            url = await self._ensure_remote_loopback_url(
                str(args.get("url") or ""), tab.get("session_id"), tab.get("profile")
            )
            await self.worker.call(
                "load_url", {"tab_id": tid, "url": url}, timeout=timeout
            )
            self.store.update_tab(tid, url=url)
            return {"ok": True, "url": url}
        if action in ("page.reload", "page.back", "page.forward"):
            cmd = {
                "page.reload": "reload",
                "page.back": "go_back",
                "page.forward": "go_forward",
            }[action]
            await self.worker.call(cmd, {"tab_id": tid}, timeout=timeout)
            return {"ok": True}
        if action == "page.mute":
            muted = bool(args.get("muted", True))
            await self.worker.call(
                "set_muted", {"tab_id": tid, "muted": muted}, timeout=timeout
            )
            self.store.update_tab(tid, muted=muted)
            return {"ok": True, "muted": muted}
        if action == "page.zoom":
            z = float(args.get("zoom") or 1.0)
            await self.worker.call(
                "set_zoom", {"tab_id": tid, "zoom": z}, timeout=timeout
            )
            self.store.update_tab(tid, zoom=z)
            return {"ok": True, "zoom": z}
        if action == "page.resize":
            w = int(args.get("width") or 1280)
            h = int(args.get("height") or 800)
            res = await self.worker.call(
                "resize", {"tab_id": tid, "width": w, "height": h}, timeout=timeout
            )
            return {
                "ok": True,
                "width": int(res.get("width") or w),
                "height": int(res.get("height") or h),
            }
        if action == "page.scroll":
            await self.worker.call(
                "scroll_wheel",
                {
                    "tab_id": tid,
                    "dx": float(args.get("dx") or 0.0),
                    "dy": float(args.get("dy") or 0.0),
                    "page": bool(args.get("page", False)),
                    "x": float(args.get("x") or 640.0),
                    "y": float(args.get("y") or 400.0),
                },
                timeout=timeout,
            )
            return {"ok": True}
        if action == "page.info":
            res = await self.worker.call("tab_info", {"tab_id": tid}, timeout=timeout)
            return {
                "ok": True,
                "url": str(res.get("url") or tab.get("url") or ""),
                "title": str(res.get("title") or tab.get("title") or ""),
                "width": int(res.get("width") or 1280),
                "height": int(res.get("height") or 800),
            }
        if action == "page.frame":
            res = await self.worker.call(
                "capture_frame",
                {
                    "tab_id": tid,
                    "format": str(args.get("format") or "jpeg"),
                    "quality": int(args.get("quality") or 82),
                    "max_width": int(args.get("max_width") or 0),
                    "prev_hash": str(args.get("prev_hash") or ""),
                    "shm_name": str(args.get("shm_name") or ""),
                },
                timeout=timeout,
            )
            out: dict[str, Any] = {
                "ok": True,
                "format": str(res.get("format") or "jpeg"),
                "width": int(res.get("width") or 0),
                "height": int(res.get("height") or 0),
                "hash": str(res.get("hash") or ""),
                "unchanged": bool(res.get("unchanged", False)),
                "size": int(res.get("size") or 0),
            }
            if res.get("b64"):
                out["b64"] = str(res["b64"])
            if res.get("shm_name"):
                out["shm_name"] = str(res["shm_name"])
            return out
        if action == "page.screenshot":
            path = str(args.get("path") or "")
            full_p = bool(args.get("full_page", False))
            res = await self.worker.call(
                "screenshot",
                {"tab_id": tid, "path": path, "full_page": full_p},
                timeout=timeout,
            )
            return {"ok": True, "path": res.get("path") or path}
        if action == "page.pdf":
            path = str(args.get("path") or "")
            paginated = bool(args.get("paginated", True))
            res = await self.worker.call(
                "export_pdf",
                {"tab_id": tid, "path": path, "paginated": paginated},
                timeout=timeout,
            )
            return {"ok": True, "path": res.get("path") or path}
        if action in ("page.cookies.get", "page.cookies.export"):
            cmd = (
                "export_cookies"
                if action == "page.cookies.export"
                else "get_cookies"
            )
            raw_dom = str(args.get("domain") or "").strip()
            if raw_dom.lower() in ("all", "*"):
                target_url = ""
            elif raw_dom:
                target_url = raw_dom
            else:
                target_url = str(args.get("url") or tab["url"])
            res = await self.worker.call(
                cmd,
                {"tab_id": tid, "url": target_url},
                timeout=timeout,
            )
            raw = res.get("cookies")
            cks = json.loads(raw) if isinstance(raw, str) else (raw or [])
            out: dict[str, Any] = {"ok": True, "cookies": cks}
            if action == "page.cookies.export" and args.get("include_storage"):
                origins: list[dict[str, Any]] = []
                try:
                    js_res = await self.worker.call(
                        "eval_js",
                        {
                            "tab_id": tid,
                            "script": (
                                "(function(){try{if(!location||!/^https?:$/i.test(location.protocol))"
                                "return '';var out=[];for(var i=0;i<localStorage.length;i++){"
                                "var k=localStorage.key(i);if(k!==null)"
                                "out.push({name:k,value:String(localStorage.getItem(k)||'')});}"
                                "return JSON.stringify({origin:location.origin,localStorage:out});}"
                                "catch(e){return '';}})()"
                            ),
                        },
                        timeout=min(timeout, 5.0),
                    )
                    sval = js_res.get("value")
                    if isinstance(sval, str) and sval.startswith("{"):
                        parsed_s = json.loads(sval)
                        if parsed_s.get("origin") and parsed_s.get("localStorage"):
                            origins.append(parsed_s)
                except Exception:
                    pass
                out["origins"] = origins
            return out
        if action == "worker.focus":
            await self.worker.call("focus_window", {"tab_id": tid}, timeout=5.0)
            return {"ok": True}
        raise RpcFail(ERR_USAGE, f"独立宿主不支持动作: {action}", "usage")

    # ------------------------------------------------------------------
    # Server startup & teardown
    # ------------------------------------------------------------------

    def _write_runtime_info(self) -> None:
        worker_avail = self.worker.binary_path() is not None
        write_broker_info(
            self.runtime_dir,
            {
                "version": 1,
                "server_version": SERVER_VERSION,
                "engine": FALLBACK_ENGINE,
                "protocol_rev": BROKER_PROTOCOL_REV,
                "capabilities": fallback_capabilities(worker_avail),
                "worker_available": worker_avail,
                "code_fingerprint": self.code_fingerprint,
                "pid": os.getpid(),
                "transport": self.transport,
                "address": self.address_str,
                "token": self.token,
                "store_dir": str(self.store.store_dir),
                "started_at": self.started_at,
            },
        )

    def _terminate_prior_broker(self) -> None:
        """Stop any prior broker still owning `broker.json` in `self.runtime_dir`."""
        existing = read_broker_info(self.runtime_dir)
        if not existing:
            return
        old_pid = existing.get("pid")
        if not isinstance(old_pid, int) or old_pid <= 0 or old_pid == os.getpid():
            return
        if sys.platform == "win32":
            import subprocess

            subprocess.run(
                ["taskkill", "/PID", str(old_pid), "/T", "/F"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            return
        try:
            os.kill(old_pid, signal.SIGTERM)
        except OSError:
            return
        deadline = time.time() + 1.2
        while time.time() < deadline and pid_alive(old_pid):
            time.sleep(0.04)
        if pid_alive(old_pid):
            try:
                os.kill(old_pid, signal.SIGKILL)
            except OSError:
                pass

    def _owns_runtime_files(self) -> bool:
        """Return True while `broker.json` (and Unix `broker.sock`) still belong to us."""
        info_file = self.runtime_dir / "broker.json"
        if not info_file.is_file():
            return False
        try:
            data = json.loads(info_file.read_text(encoding="utf-8"))
            if data.get("pid") != os.getpid():
                return False
        except Exception:
            return False
        if self.sock_path is not None and self._sock_ino is not None:
            try:
                if os.stat(self.sock_path).st_ino != self._sock_ino:
                    return False
            except OSError:
                return False
        return True

    async def _watchdog_loop(self) -> None:
        """Self-terminate cleanly if `runtime_dir` is deleted or superseded."""
        interval = float(os.environ.get("EGFX_BROWSER_WATCHDOG_SEC") or 5.0)
        while not self._stop_event.is_set():
            await asyncio.sleep(max(0.2, interval))
            if not self._owns_runtime_files():
                self._stop_event.set()
                return

    async def serve(self) -> None:
        self._terminate_prior_broker()
        if sys.platform == "win32":
            self._server = await asyncio.start_server(
                self.handle_connection,
                host="127.0.0.1",
                port=0,
                limit=64 * 1024 * 1024,
            )
            addr = self._server.sockets[0].getsockname()
            self.address_str = f"127.0.0.1:{addr[1]}"
            self.transport = "tcp"
        else:
            self.sock_path = self.runtime_dir / "broker.sock"
            if self.sock_path.exists():
                try:
                    self.sock_path.unlink()
                except OSError:
                    pass
            old_umask = os.umask(0o077)
            try:
                self._server = await asyncio.start_unix_server(
                    self.handle_connection,
                    path=str(self.sock_path),
                    limit=64 * 1024 * 1024,
                )
            finally:
                os.umask(old_umask)
            try:
                os.chmod(self.sock_path, 0o600)
            except OSError:
                pass
            try:
                self._sock_ino = os.stat(self.sock_path).st_ino
            except OSError:
                self._sock_ino = None
            self.address_str = str(self.sock_path)
            self.transport = "unix"

        self._write_runtime_info()
        self._watchdog_task = asyncio.create_task(self._watchdog_loop())
        try:
            await self._stop_event.wait()
        finally:
            await self.shutdown()

    async def shutdown(self) -> None:
        if self._watchdog_task and not self._watchdog_task.done():
            self._watchdog_task.cancel()
        for link in list(self._remote_links.values()):
            try:
                await link.stop()
            except Exception:
                pass
        self._remote_links.clear()
        for gw in list(self._remote_gateways.values()):
            try:
                await gw.stop()
            except Exception:
                pass
        self._remote_gateways.clear()
        for dl_rec in list(self._active_downloads.values()):
            ev = dl_rec.get("cancel_ev")
            if ev is not None:
                ev.set()
        self._active_downloads.clear()
        if self._static_server is not None:
            self._static_server.close()
            try:
                await asyncio.wait_for(self._static_server.wait_closed(), timeout=0.4)
            except Exception:
                pass
            self._static_server = None
            self._static_port = 0
        await self._close_loopback_forwards(None)
        if self._server:
            self._server.close()
        for conn in list(self._all_conns):
            try:
                conn.writer.close()
            except Exception:
                pass
        if self._server:
            try:
                await asyncio.wait_for(self._server.wait_closed(), timeout=0.5)
            except Exception:
                for conn in list(self._all_conns):
                    try:
                        conn.writer.transport.abort()
                    except Exception:
                        pass
        await self.worker.stop()
        self.store.close()
        if self.sock_path and self.sock_path.exists():
            try:
                if (
                    self._sock_ino is None
                    or os.stat(self.sock_path).st_ino == self._sock_ino
                ):
                    self.sock_path.unlink()
            except OSError:
                pass
        info_file = self.runtime_dir / "broker.json"
        if info_file.exists():
            try:
                data = json.loads(info_file.read_text(encoding="utf-8"))
                if data.get("pid") == os.getpid():
                    info_file.unlink()
            except Exception:
                pass


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="egfx-browser session & control broker")
    ap.add_argument("--runtime-dir", default=None)
    ap.add_argument("--store-dir", default=None)
    args = ap.parse_args(argv)

    rdir = resolve_runtime_dir(args.runtime_dir)
    sdir = resolve_default_store_dir(args.store_dir)

    # Create and set the event loop BEFORE instantiating BrowserBroker so
    # Python 3.9 (macOS `/usr/bin/python3`) binds asyncio.Event/Lock to this loop.
    loop = asyncio.new_event_loop()
    asyncio.set_event_loop(loop)
    broker = BrowserBroker(rdir, sdir)
    for sig_name in ("SIGINT", "SIGTERM"):
        sig = getattr(signal, sig_name, None)
        if sig is not None:
            try:
                loop.add_signal_handler(sig, broker._stop_event.set)
            except NotImplementedError:
                pass
    try:
        loop.run_until_complete(broker.serve())
    finally:
        loop.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
