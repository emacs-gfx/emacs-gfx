"""Unit & integration tests for `egfx_browserd` L3 broker and `egfx-browser-ctl`."""

from __future__ import annotations

import asyncio
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.request
from pathlib import Path

APP_ROOT = Path(__file__).resolve().parent.parent.parent
if str(APP_ROOT) not in sys.path:
    sys.path.insert(0, str(APP_ROOT))

from server.protocol import (  # noqa: E402
    EventRingBuffer,
    decode_frame,
    encode_frame,
    read_broker_info,
)

CTL_BIN = APP_ROOT / "bin" / "egfx-browser-ctl"


def _connect_broker_socket(info: dict, timeout: float | None = 8.0):
    import socket as sock_mod

    addr = str(info["address"])
    if info.get("transport") == "tcp" or not hasattr(sock_mod, "AF_UNIX"):
        host_s, port_s = addr.rsplit(":", 1)
        s = sock_mod.create_connection((host_s, int(port_s)), timeout=timeout)
        if timeout is None:
            s.settimeout(None)
        return s
    s = sock_mod.socket(sock_mod.AF_UNIX, sock_mod.SOCK_STREAM)
    if timeout is not None:
        s.settimeout(timeout)
    s.connect(addr)
    return s


class TestEventRingBuffer(unittest.TestCase):
    def test_ring_replay_and_gap(self) -> None:
        rb = EventRingBuffer(capacity=16)
        for i in range(20):
            rb.publish("tab.updated", {"n": i})
        gap, items = rb.replay_since(1)
        self.assertTrue(gap)
        self.assertEqual(len(items), 16)
        gap2, items2 = rb.replay_since(18)
        self.assertFalse(gap2)
        self.assertEqual([e["seq"] for e in items2], [19, 20])


class TestBrokerAndCliIntegration(unittest.TestCase):
    def setUp(self) -> None:
        # Short /tmp path keeps Unix domain socket well under macOS 104-byte sun_path limit.
        self._tmp = tempfile.TemporaryDirectory(prefix="egfx_brk_")
        self.root = Path(self._tmp.name)
        self.rdir = self.root / "rt"
        self.sdir = self.root / "store"
        self.rdir.mkdir()
        self.sdir.mkdir()

    def tearDown(self) -> None:
        self.run_ctl("stop")
        time.sleep(0.1)
        try:
            self._tmp.cleanup()
        except OSError:
            import shutil

            shutil.rmtree(self.root, ignore_errors=True)

    def run_ctl(self, *args: str) -> tuple[int, dict]:
        cmd = [
            sys.executable,
            str(CTL_BIN),
            "--runtime-dir",
            str(self.rdir),
            "--store-dir",
            str(self.sdir),
            "--json",
            *args,
        ]
        proc = subprocess.run(
            cmd, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=15
        )
        out = proc.stdout.strip()
        data = json.loads(out) if out else {}
        return proc.returncode, data

    def test_autostart_sessions_tabs_fork_and_offline_queue(self) -> None:
        code, st = self.run_ctl("check")
        self.assertEqual(code, 0, st)
        self.assertTrue(st["ok"])
        self.assertEqual(st["remote_control"], "no-app")

        code, op1 = self.run_ctl("open", "https://emacs-china.org/", "--pin")
        self.assertEqual(code, 0, op1)
        t1 = op1["tab_id"]

        code, op2 = self.run_ctl("open", "https://github.com/emacs-gfx/egfx-browser", "--bg")
        self.assertEqual(code, 0, op2)

        code, tabs = self.run_ctl("tabs")
        self.assertEqual(code, 0)
        self.assertEqual(tabs["count"], 2)

        # Fork default session into `research`
        code, fk = self.run_ctl("session", "fork", "default", "research")
        self.assertEqual(code, 0, fk)
        self.assertEqual(fk["tab_count"], 2)

        # Close tab in default leaves research intact
        code, _ = self.run_ctl("close", t1)
        self.assertEqual(code, 0)
        self.assertEqual(self.run_ctl("tabs")[1]["count"], 1)
        self.assertEqual(self.run_ctl("tabs", "--session", "research")[1]["count"], 2)

    def test_dual_channel_remote_control_gate_and_human_handoff(self) -> None:
        self.run_ctl("check")
        info = read_broker_info(self.rdir)
        assert info is not None
        code, op = self.run_ctl("open", "https://internal.example/login")
        self.assertEqual(code, 0)
        tid = op["tab_id"]

        # Simulate a connected Emacs GUI client via raw socket
        ready_ev = threading.Event()
        stop_ev = threading.Event()
        rc_flag = {"on": False}

        def fake_emacs_gui() -> None:
            import select

            s = _connect_broker_socket(info, timeout=None)
            buf = b""
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "client.hello",
                        "params": {
                            "token": info["token"],
                            "client_id": "cli_test_gui",
                            "label": "main",
                            "kind": "emacs-gui",
                            "pid": os.getpid(),
                            "session_id": "default",
                            "remote_control": False,
                            "store_dir": str(self.sdir),
                        },
                    }
                )
            )
            while b"\n" not in buf:
                buf += s.recv(4096)
            _, buf = buf.split(b"\n", 1)
            ready_ev.set()
            while not stop_ev.is_set():
                if rc_flag["on"]:
                    rc_flag["on"] = False
                    s.sendall(
                        encode_frame(
                            {
                                "jsonrpc": "2.0",
                                "id": 2,
                                "method": "client.heartbeat",
                                "params": {"remote_control": True},
                            }
                        )
                    )
                rlist, _, _ = select.select([s], [], [], 0.05)
                if not rlist:
                    continue
                chunk = s.recv(4096)
                if not chunk:
                    break
                buf += chunk
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    if not line.strip():
                        continue
                    msg = decode_frame(line)
                    if msg.get("method") == "perform":
                        act = msg["params"]["action"]
                        if act == "page.extract":
                            res = {"ok": True, "title": "Internal", "markdown": "# Clean Doc"}
                        elif act == "page.eval":
                            res = {"ok": True, "value": "42"}
                        else:
                            res = {"ok": True}
                        s.sendall(
                            encode_frame(
                                {"jsonrpc": "2.0", "id": msg["id"], "result": res}
                            )
                        )
            s.close()

        th = threading.Thread(target=fake_emacs_gui, daemon=True)
        th.start()
        ready_ev.wait(timeout=3.0)
        try:
            # 1. With Remote Control OFF, live DOM actions MUST be blocked with need=human
            code, blocked = self.run_ctl("extract", tid)
            self.assertEqual(code, 1)
            self.assertFalse(blocked["ok"])
            self.assertEqual(blocked["error"], "blocked")
            self.assertEqual(blocked["need"], "human")

            # 2. Server-plane commands still work while Remote Control is OFF
            code, st_set = self.run_ctl(
                "status",
                "set",
                "--tab",
                tid,
                "--state",
                "blocked",
                "--kind",
                "auth",
                "--need-human",
                "--msg",
                "Scan QR",
            )
            self.assertEqual(code, 0, st_set)
            self.assertTrue(st_set["need_human"])

            # 3. `--wait-resolved` blocks until `status resolve` fires
            wait_res: dict = {}

            def run_waiter() -> None:
                c, d = self.run_ctl("events", "--wait-resolved", tid, "--timeout", "5")
                wait_res["code"] = c
                wait_res["data"] = d

            wth = threading.Thread(target=run_waiter)
            wth.start()
            time.sleep(0.25)
            self.run_ctl("status", "resolve", "--tab", tid)
            wth.join(timeout=3.0)
            self.assertEqual(wait_res.get("code"), 0, wait_res)
            self.assertTrue(wait_res["data"]["resolved"])

            # 4. Turn Remote Control ON -> `extract` and `eval` succeed!
            rc_flag["on"] = True
            time.sleep(0.25)
            code, ext = self.run_ctl("extract", tid)
            self.assertEqual(code, 0, ext)
            self.assertEqual(ext["markdown"], "# Clean Doc")

            code, ev = self.run_ctl("eval", "6*7", tid)
            self.assertEqual(code, 0, ev)
            self.assertEqual(ev["value"], "42")
        finally:
            stop_ev.set()
            th.join(timeout=2.0)


class TestStandaloneNativeWorkerIntegration(unittest.TestCase):
    """End-to-end headless WebView host tests when `native/egfx-browser-host` is built."""

    def setUp(self) -> None:
        host_exe = (
            "egfx-browser-host.exe"
            if sys.platform == "win32"
            else "egfx-browser-host"
        )
        self.host_bin = APP_ROOT / "native" / host_exe
        if not (self.host_bin.is_file() and os.access(str(self.host_bin), os.X_OK)):
            self.skipTest("native/egfx-browser-host binary not built")
        import shutil

        if (
            sys.platform.startswith("linux")
            and not os.environ.get("DISPLAY")
            and not os.environ.get("WAYLAND_DISPLAY")
            and not shutil.which("xvfb-run")
        ):
            self.skipTest("No GUI display server or xvfb-run on Linux")

        self._tmp = tempfile.TemporaryDirectory(prefix="egfx_wrk_")
        self.root = Path(self._tmp.name)
        self.rdir = self.root / "rt"
        self.sdir = self.root / "store"
        self.rdir.mkdir()
        self.sdir.mkdir()

        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:
                pass

            def do_GET(self) -> None:
                if self.path.startswith("/login"):
                    body = (
                        "<!doctype html><html><head><title>Auth Demo</title></head>"
                        "<body><h1>Signed In</h1><article><p>Persistent headless article text "
                        "for Defuddle extraction check.</p></article>"
                        "<script>window.__ticks=0;setInterval(function(){window.__ticks++;},50);</script>"
                        "</body></html>"
                    ).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header(
                        "Set-Cookie",
                        "EGFX_SID=secret_httponly_token_99; Path=/; HttpOnly",
                    )
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                elif self.path.startswith("/spa"):
                    body = (
                        "<!doctype html><html><head><title>Live SPA Host</title>"
                        "<style>.card{color:rgb(12,34,56);}</style></head>"
                        "<body><div class='card'>"
                        "<span id='count-val'>0</span>"
                        "<button id='inc-btn' type='button'>Open &amp; Count</button>"
                        "<div id='modal-box' hidden>Modal Active</div>"
                        "<button id='svg-btn' type='button'><svg id='svg-icon'><path d='M0 0'/></svg></button>"
                        "<a id='heavy-link' href='/heavy'><span id='heavy-span'>Go Heavy</span></a>"
                        "<input id='draft-in' type='text' value=''>"
                        "<em id='mirror-out'></em>"
                        "</div>"
                        "<script>"
                        "window.__spaCount=10;"
                        "document.getElementById('count-val').textContent='10';"
                        "document.getElementById('inc-btn').addEventListener('click',function(){"
                        "  window.__spaCount+=1;"
                        "  document.getElementById('count-val').textContent=String(window.__spaCount);"
                        "  document.getElementById('modal-box').removeAttribute('hidden');"
                        "});"
                        "document.getElementById('svg-btn').addEventListener('click',function(){"
                        "  window.__spaCount+=10;"
                        "  document.getElementById('count-val').textContent=String(window.__spaCount);"
                        "});"
                        "document.getElementById('draft-in').addEventListener('input',function(e){"
                        "  document.getElementById('mirror-out').textContent=e.target.value;"
                        "});"
                        "</script></body></html>"
                    ).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                elif self.path.startswith("/heavy"):
                    filler = "<p>" + ("DiscourseTopicRow_" * 60) + "</p>"
                    body = (
                        "<!doctype html><html><head><title>Heavy 180KB Page</title></head>"
                        "<body><h1 id='heavy-h1'>Heavy Loaded</h1>"
                        + (filler * 170)
                        + "</body></html>"
                    ).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404)
                    self.end_headers()

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_address[1]
        self.http_thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.http_thread.start()

    def tearDown(self) -> None:
        self.run_ctl("stop")
        self.httpd.shutdown()
        self.httpd.server_close()
        time.sleep(0.15)
        try:
            self._tmp.cleanup()
        except OSError:
            import shutil

            shutil.rmtree(self.root, ignore_errors=True)

    def run_ctl(self, *args: str, extra_env: dict[str, str] | None = None) -> tuple[int, dict]:
        env = os.environ.copy()
        env["EGFX_BROWSER_WORKER_IDLE_SEC"] = "1.2"
        if extra_env:
            env.update(extra_env)
        cmd = [
            sys.executable,
            str(CTL_BIN),
            "--runtime-dir",
            str(self.rdir),
            "--store-dir",
            str(self.sdir),
            "--json",
            *args,
        ]
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            env=env,
            timeout=25,
        )
        out = proc.stdout.strip()
        data = json.loads(out) if out else {}
        return proc.returncode, data

    def test_headless_open_eval_extract_httponly_cookies_and_idle_exit(self) -> None:
        url = f"http://127.0.0.1:{self.port}/login"
        code, opened = self.run_ctl("open", url, "--headless")
        self.assertEqual(code, 0, opened)
        tid = opened["tab_id"]
        self.assertEqual(opened["host_mode"], "headless")

        # Wait for page load & counter ticks
        deadline = time.time() + 8.0
        ticks = 0
        while time.time() < deadline:
            c, ev = self.run_ctl("eval", "String(window.__ticks||0)", tid)
            if c == 0 and str(ev.get("value", "0")).isdigit():
                ticks = int(ev["value"])
                if ticks >= 3:
                    break
            time.sleep(0.15)
        self.assertGreaterEqual(ticks, 3)

        # Extract Markdown via Defuddle + egfx-clip-engine.js inside headless worker
        code, ext = self.run_ctl("extract", tid, "--format", "md")
        self.assertEqual(code, 0, ext)
        md = str(ext.get("markdown") or ext.get("text") or "")
        self.assertIn("Persistent headless article text", md)

        # Export cookies including HttpOnly token (raw + formatted storageState / netscape)
        code, cks = self.run_ctl("cookies", tid, "--export")
        self.assertEqual(code, 0, cks)
        by_name = {c["name"]: c for c in cks.get("cookies", [])}
        self.assertIn("EGFX_SID", by_name)
        self.assertEqual(by_name["EGFX_SID"]["value"], "secret_httponly_token_99")
        self.assertTrue(by_name["EGFX_SID"]["httpOnly"])

        ss_out = self.rdir / "exported-state.json"
        code, ss_res = self.run_ctl(
            "cookies", tid, "--export", "--format", "storage-state", "--out", str(ss_out)
        )
        self.assertEqual(code, 0, ss_res)
        self.assertTrue(ss_out.is_file())
        if os.name == "posix":
            self.assertEqual(ss_out.stat().st_mode & 0o777, 0o600)
        ss_data = json.loads(ss_out.read_text(encoding="utf-8"))
        self.assertIn("cookies", ss_data)
        self.assertIn("origins", ss_data)
        pw_sid = next(c for c in ss_data["cookies"] if c["name"] == "EGFX_SID")
        self.assertEqual(pw_sid["value"], "secret_httponly_token_99")
        self.assertTrue(pw_sid["httpOnly"])
        self.assertIn(pw_sid["sameSite"], ("Strict", "Lax", "None"))

        code, ns_res = self.run_ctl("cookies", tid, "--export", "--format", "netscape")
        self.assertEqual(code, 0, ns_res)
        self.assertIn("#HttpOnly_", str(ns_res.get("text") or ""))
        self.assertIn("secret_httponly_token_99", str(ns_res.get("text") or ""))

        # Close tab and verify worker auto-exits after 1.2s idle window
        code, _ = self.run_ctl("close", tid)
        self.assertEqual(code, 0)
        code, st1 = self.run_ctl("check")
        self.assertEqual(code, 0)
        time.sleep(1.8)
        code, st2 = self.run_ctl("check")
        self.assertEqual(code, 0)
        self.assertFalse(st2["worker_running"])

    def test_stale_broker_auto_upgrades_on_next_connect(self) -> None:
        code, st1 = self.run_ctl("check")
        self.assertEqual(code, 0, st1)
        old_pid = st1["server_pid"]
        self.assertGreaterEqual(st1.get("protocol_rev", 0), 2)

        # Simulate an older broker.json left over from a prior release
        info_path = self.rdir / "broker.json"
        info = json.loads(info_path.read_text(encoding="utf-8"))
        info["protocol_rev"] = 1
        info["code_fingerprint"] = "deadbeef00000000"
        info_path.write_text(json.dumps(info), encoding="utf-8")

        code, st2 = self.run_ctl("check")
        self.assertEqual(code, 0, st2)
        self.assertNotEqual(st2["server_pid"], old_pid)
        self.assertGreaterEqual(st2.get("protocol_rev", 0), 3)

    def test_authoritative_mirror_tab_deletion_and_offline_cache_fallback(self) -> None:
        import asyncio
        import socket as sock_mod
        from unittest import mock

        self.run_ctl("check")
        info = read_broker_info(self.rdir)
        assert info is not None

        # 1. Seed a legacy `owner_client="worker"` / `host_mode="headless"` tab in SQLite
        #    and verify `session.mirror_tabs` authoritatively deletes it (zero resurrection!)
        #    while preserving fine-grained `history_json`, `drafts_json`, and `scroll_y`.
        from server.store import BrowserStore

        direct_store = BrowserStore(self.sdir)
        try:
            direct_store.open_or_append_tab(
                "default",
                "http://127.0.0.1:8088/old-openwebui",
                tab_id="tab_legacy_wrk",
                title="Old Open WebUI",
                host_mode="headless",
                owner_client="worker",
            )
        finally:
            direct_store.close()

        s = _connect_broker_socket(info, timeout=8.0)
        rf = s.makefile("rb")
        try:
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "client.hello",
                        "params": {
                            "token": info["token"],
                            "client_id": "cli_route_a",
                            "kind": "emacs-gui",
                            "pid": os.getpid(),
                            "session_id": "default",
                        },
                    }
                )
            )
            self.assertIn("result", decode_frame(rf.readline()))

            hist_payload = json.dumps(
                [
                    {"url": "https://bilibili.com/video/BV1", "title": "Video"},
                    {"url": "https://bilibili.com/", "title": "Home"},
                ]
            )
            drafts_payload = json.dumps({"#comment": "hello", "#speed": "__sel__:2.0:3"})
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 2,
                        "method": "session.mirror_tabs",
                        "params": {
                            "session_id": "default",
                            "active_tab_id": "tab_bili_01",
                            "tabs": [
                                {
                                    "tab_id": "tab_bili_01",
                                    "url": "https://bilibili.com/video/BV1",
                                    "title": "Video",
                                    "scroll_y": 960,
                                    "scroll_ratio": 0.42,
                                    "history_json": hist_payload,
                                    "drafts_json": drafts_payload,
                                    "active": True,
                                }
                            ],
                        },
                    }
                )
            )
            mres = decode_frame(rf.readline())["result"]
            self.assertEqual(mres["tab_count"], 1)
            self.assertEqual(mres["tabs"][0]["tab_id"], "tab_bili_01")
            self.assertEqual(mres["tabs"][0]["scroll_y"], 960)
            self.assertEqual(mres["tabs"][0]["history_json"], hist_payload)
            self.assertEqual(mres["tabs"][0]["drafts_json"], drafts_payload)

            # 2. Offline-capable `remote.connect` (`allow_offline=True`):
            #    Pre-seed cached local `remote:offlinebox` tabs & cookie vault, simulate an
            #    unreachable SSH host, and verify `remote.connect` succeeds in `offline` mode
            #    without wiping cached tabs!
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 3,
                        "method": "session.mirror_tabs",
                        "params": {
                            "session_id": "remote:offlinebox",
                            "active_tab_id": "tab_cached_1",
                            "tabs": [
                                {
                                    "tab_id": "tab_cached_1",
                                    "url": "https://emacs-china.org/",
                                    "title": "Emacs China Cached",
                                    "profile": "remote-offlinebox",
                                    "scroll_y": 540,
                                    "active": True,
                                }
                            ],
                        },
                    }
                )
            )
            self.assertEqual(decode_frame(rf.readline())["result"]["tab_count"], 1)
        finally:
            rf.close()
            s.close()

        # Exercise `ManagedRemoteGateway(allow_offline=True)` directly against unreachable host
        import shutil
        from server.p2p_transport import to_thread_compat
        from server.remote_bridge import (
            ManagedRemoteGateway,
            _socks5_handshake_ok,
            hermetic_ssh_base_args,
        )

        # Verify hermetic_ssh_base_args neutralizes hostile user ~/.ssh/config in OpenSSH
        ssh_bin = shutil.which("ssh")
        if ssh_bin:
            hostile_cfg = self.root / "hostile_ssh_config"
            hostile_cfg.write_text(
                "Host *\n"
                "  ControlMaster auto\n"
                "  ControlPath /tmp/egfx-browser-test-mux-%r@%h-%p\n"
                "  ControlPersist 600\n"
                "  RequestTTY force\n"
                "  ForwardX11 yes\n"
                "  ForwardAgent yes\n"
                "  PermitLocalCommand yes\n"
                "  LocalCommand echo POLLUTED\n"
                "  LocalForward 127.0.0.1:59125 127.0.0.1:80\n"
                "  DynamicForward 127.0.0.1:59126\n",
                encoding="utf-8",
            )
            probe_out = subprocess.run(
                [
                    ssh_bin,
                    "-F",
                    str(hostile_cfg),
                    "-G",
                    *hermetic_ssh_base_args(for_tunnel=False, connect_timeout=4),
                    "example.com",
                ],
                capture_output=True,
                text=True,
            )
            if probe_out.returncode == 0:
                lines = {ln.strip() for ln in probe_out.stdout.splitlines()}
                self.assertTrue({"controlmaster false", "controlmaster no"} & lines)
                self.assertTrue({"requesttty false", "requesttty no"} & lines)
                self.assertTrue({"forwardx11 false", "forwardx11 no"} & lines)
                self.assertTrue({"forwardagent false", "forwardagent no"} & lines)
                self.assertTrue({"permitlocalcommand false", "permitlocalcommand no"} & lines)
                self.assertTrue({"clearallforwardings true", "clearallforwardings yes"} & lines)

        async def _check_offline_gateway() -> None:
            with mock.patch(
                "server.remote_bridge.probe_remote_host",
                side_effect=RuntimeError("network unreachable"),
            ):
                gw = ManagedRemoteGateway(
                    self.rdir, "offlinebox", transport_pref="ssh"
                )
                entry, tabs, cks = await gw.start(allow_offline=True)
                try:
                    self.assertEqual(entry["link_state"], "offline")
                    self.assertEqual(entry["transport"], "offline")
                    self.assertEqual(tabs, [])
                    self.assertEqual(cks, {})
                    self.assertTrue(
                        await to_thread_compat(
                            _socks5_handshake_ok, entry["socks_port"], 0.5
                        )
                    )
                finally:
                    await gw.stop()

        asyncio.run(_check_offline_gateway())

    def test_static_mount_fs_browse_and_cookie_authenticated_download(self) -> None:
        import base64
        import http.server
        import socket as sock_mod
        import socketserver
        import urllib.request

        site_dir = self.root / "remote-static-site"
        site_dir.mkdir(parents=True, exist_ok=True)
        (site_dir / "index.html").write_text(
            '<!doctype html><link rel="stylesheet" href="style.css"><h1>Remote Static</h1>',
            encoding="utf-8",
        )
        (site_dir / "style.css").write_text("body { background: #101820; }", encoding="utf-8")
        (site_dir / "notes.md").write_text("# 远端静态 Markdown 预览\n内容正文", encoding="utf-8")
        sample_bytes = b"remote-upload-payload-0123456789\n" * 64
        sample_file = site_dir / "artifact.bin"
        sample_file.write_bytes(sample_bytes)
        dl_dest = self.root / "remote-downloads"
        dl_payload = b"WEIGHTS_BINARY_STREAM_" * 128

        class AuthDlHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args: object) -> None:
                pass

            def do_GET(self) -> None:
                ck = self.headers.get("Cookie") or ""
                if "dl_auth=grant_99" not in ck:
                    self.send_response(403)
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header(
                    "Content-Disposition", 'attachment; filename="model-v2.bin"'
                )
                self.send_header("Content-Length", str(len(dl_payload)))
                self.end_headers()
                self.wfile.write(dl_payload)

        httpd = socketserver.TCPServer(("127.0.0.1", 0), AuthDlHandler)
        dl_port = httpd.server_address[1]
        dl_thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        dl_thread.start()

        code, _st = self.run_ctl("check")
        self.assertEqual(code, 0)
        info = read_broker_info(self.rdir)
        assert info is not None
        if info.get("transport") == "tcp":
            host_s, port_s = str(info["address"]).rsplit(":", 1)
            s = sock_mod.create_connection((host_s, int(port_s)), timeout=8.0)
        else:
            s = sock_mod.socket(sock_mod.AF_UNIX, sock_mod.SOCK_STREAM)
            s.settimeout(8.0)
            s.connect(info["address"])
        rf = s.makefile("rb")
        try:
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "client.hello",
                        "params": {
                            "token": info["token"],
                            "client_id": "cli_wf_test",
                            "kind": "emacs-gui",
                            "pid": os.getpid(),
                            "session_id": "default",
                        },
                    }
                )
            )
            self.assertIn("result", decode_frame(rf.readline()))

            # 1. `static.mount` serves HTML, relative CSS, Markdown preview, Range 206, and blocks `..`
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 10,
                        "method": "static.mount",
                        "params": {"path": str(site_dir / "index.html")},
                    }
                )
            )
            mres = decode_frame(rf.readline())["result"]
            murl = mres["url"]
            self.assertIn("/s/", murl)
            with urllib.request.urlopen(murl, timeout=3.0) as resp:
                self.assertIn("Remote Static", resp.read().decode("utf-8"))
            css_url = murl.rsplit("/", 1)[0] + "/style.css"
            with urllib.request.urlopen(css_url, timeout=3.0) as resp:
                self.assertIn("#101820", resp.read().decode("utf-8"))
            md_url = murl.rsplit("/", 1)[0] + "/notes.md"
            with urllib.request.urlopen(md_url, timeout=3.0) as resp:
                md_html = resp.read().decode("utf-8")
                self.assertIn("LXGW WenKai", md_html)
                self.assertIn("远端静态 Markdown 预览", md_html)
            with urllib.request.urlopen(md_url + "?raw=1", timeout=3.0) as resp:
                self.assertTrue(resp.read().decode("utf-8").startswith("# 远端静态"))
            req_rng = urllib.request.Request(
                murl.rsplit("/", 1)[0] + "/artifact.bin",
                headers={"Range": "bytes=0-12"},
            )
            with urllib.request.urlopen(req_rng, timeout=3.0) as resp:
                self.assertEqual(resp.status, 206)
                self.assertEqual(resp.read(), sample_bytes[:13])

            from urllib.parse import urlparse

            up = urlparse(murl)
            tok_seg = [x for x in up.path.split("/") if x][1]
            with sock_mod.create_connection(("127.0.0.1", up.port), timeout=2.0) as rs:
                rs.sendall(
                    f"GET /s/{tok_seg}/..%2f..%2fetc%2fpasswd HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".encode(
                        "ascii"
                    )
                )
                first_ln = rs.recv(256).splitlines()[0].decode("latin-1")
                self.assertIn("403", first_ln)

            # 2. `fs.list` & `fs.read_chunk` round-trip
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 11,
                        "method": "fs.list",
                        "params": {"path": str(site_dir)},
                    }
                )
            )
            fres = decode_frame(rf.readline())["result"]
            names = [e["name"] for e in fres["entries"]]
            self.assertIn("artifact.bin", names)
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 12,
                        "method": "fs.read_chunk",
                        "params": {
                            "path": str(sample_file),
                            "offset": 0,
                            "length": 65536,
                        },
                    }
                )
            )
            cres = decode_frame(rf.readline())["result"]
            self.assertTrue(cres["eof"])
            self.assertEqual(base64.b64decode(cres["data_b64"]), sample_bytes)

            # 3. `download.start` forwards `HttpOnly` cookies and emits `completed`
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 13,
                        "method": "events.subscribe",
                        "params": {"since_seq": 0},
                    }
                )
            )
            decode_frame(rf.readline())
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 14,
                        "method": "download.start",
                        "params": {
                            "download_id": "rdl_test_01",
                            "url": f"http://127.0.0.1:{dl_port}/protected-weights",
                            "dest_dir": str(dl_dest),
                            "cookies": [
                                {
                                    "name": "dl_auth",
                                    "value": "grant_99",
                                    "domain": "127.0.0.1",
                                    "path": "/",
                                    "httpOnly": True,
                                }
                            ],
                        },
                    }
                )
            )
            completed_ev = None
            deadline = time.time() + 5.0
            while time.time() < deadline:
                msg = decode_frame(rf.readline())
                if (
                    msg.get("method") == "event"
                    and msg.get("params", {}).get("topic") == "download.updated"
                    and msg["params"]["data"].get("state") == "completed"
                ):
                    completed_ev = msg["params"]["data"]
                    break
            self.assertIsNotNone(completed_ev)
            assert completed_ev is not None
            saved_file = Path(completed_ev["path"])
            self.assertEqual(saved_file.name, "model-v2.bin")
            self.assertEqual(saved_file.read_bytes(), dl_payload)

            # 4. Zero-space `$BROWSER` wrapper `bin/egfx-browser-open` mounts local file via HTTP
            open_bin = APP_ROOT / "bin" / "egfx-browser-open"
            env = dict(os.environ)
            env["EGFX_BROWSER_RUNTIME_DIR"] = str(self.rdir)
            env["EGFX_BROWSER_STORE_DIR"] = str(self.sdir)
            env["SSH_CONNECTION"] = "10.0.0.2 51111 10.0.0.1 22"
            env.pop("DISPLAY", None)
            env.pop("WAYLAND_DISPLAY", None)
            cp = subprocess.run(
                [sys.executable, str(open_bin), "--new-tab", "notes.md"],
                cwd=str(site_dir),
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=8.0,
            )
            self.assertEqual(cp.returncode, 0, cp.stderr)
            self.assertIn("http://127.0.0.1:", cp.stdout)
        finally:
            httpd.shutdown()
            httpd.server_close()
            rf.close()
            s.close()

    def test_remote_bridge_proxy_isolation_and_local_desktop_detection(self) -> None:
        from server.protocol import has_local_desktop_gui
        from server.remote_bridge import (
            _write_remotes_atomic,
            effective_proxy_for,
            load_live_remotes,
            sanitize_remote_slug,
        )

        self.assertEqual(sanitize_remote_slug("user@10.19.32.136", 2222), "user-10-19-32-136-2222")
        self.assertEqual(sanitize_remote_slug("lightos"), "lightos")
        self.assertFalse(has_local_desktop_gui(APP_ROOT, {"SSH_CONNECTION": "1.2.3.4 5555 1.2.3.5 22"}))

        # Spin up a tiny in-process SOCKS5 greeting listener + live PID to verify
        # `remotes.json` liveness, pruning, and per-profile proxy routing.
        import socket as sock_mod

        srv = sock_mod.socket(sock_mod.AF_INET, sock_mod.SOCK_STREAM)
        srv.bind(("127.0.0.1", 0))
        srv.listen(4)
        sport = srv.getsockname()[1]
        stop_flag = {"done": False}

        def mini_socks() -> None:
            srv.settimeout(0.2)
            while not stop_flag["done"]:
                try:
                    conn, _ = srv.accept()
                except OSError:
                    continue
                try:
                    data = conn.recv(16)
                    if data.startswith(b"\x05"):
                        conn.sendall(b"\x05\x00")
                finally:
                    conn.close()

        sth = threading.Thread(target=mini_socks, daemon=True)
        sth.start()
        try:
            _write_remotes_atomic(
                self.rdir,
                {
                    "lightos": {
                        "host": "lightos",
                        "slug": "lightos",
                        "ssh_pid": os.getpid(),
                        "socks_port": sport,
                        "proxy": f"socks5h://127.0.0.1:{sport}",
                        "session_id": "remote:lightos",
                        "profile": "remote-lightos",
                        "has_remote_broker": False,
                    },
                    "deadhost": {
                        "host": "deadhost",
                        "slug": "deadhost",
                        "ssh_pid": 99999991,
                        "socks_port": 1,
                        "proxy": "socks5h://127.0.0.1:1",
                        "session_id": "remote:deadhost",
                        "profile": "remote-deadhost",
                        "has_remote_broker": False,
                    },
                },
            )
            live = load_live_remotes(self.rdir)
            self.assertIn("lightos", live)
            self.assertNotIn("deadhost", live)
            self.assertEqual(
                effective_proxy_for(self.rdir, profile="remote-lightos"),
                f"socks5h://127.0.0.1:{sport}",
            )
            self.assertIsNone(effective_proxy_for(self.rdir, profile="default"))

            code, rst = self.run_ctl("remote", "status")
            self.assertEqual(code, 0, rst)
            self.assertEqual(rst["count"], 1)
            self.assertEqual(rst["remotes"][0]["host"], "lightos")
        finally:
            stop_flag["done"] = True
            srv.close()
            sth.join(timeout=1.5)

    def test_watchdog_self_reap_orphaned_worker_reset_and_store_hijack_guard(self) -> None:
        from server.protocol import pid_alive
        from server.store import BrowserStore

        # 1. Seed a stale `worker`-owned / `headless` row as if a prior broker died
        st = BrowserStore(self.sdir)
        st.open_or_append_tab(
            "default",
            "https://stale-worker.example/",
            tab_id="tab_deadworker01",
            host_mode="headless",
            owner_client="worker",
        )
        st.close()

        # Starting a fresh broker MUST reset orphaned worker tabs to `embedded`
        code, chk = self.run_ctl(
            "check", extra_env={"EGFX_BROWSER_WATCHDOG_SEC": "0.25"}
        )
        self.assertEqual(code, 0, chk)
        bpid = chk["server_pid"]
        code, tabs = self.run_ctl("tabs")
        self.assertEqual(code, 0, tabs)
        by_id = {t["tab_id"]: t for t in tabs["tabs"]}
        self.assertEqual(by_id["tab_deadworker01"]["host_mode"], "embedded")
        self.assertEqual(by_id["tab_deadworker01"]["owner_client"], "")

        # 2. Active `emacs-gui` client prevents another client from hijacking `store_dir`
        info = read_broker_info(self.rdir)
        assert info is not None
        import socket as sock_mod

        gui_sock = _connect_broker_socket(info, timeout=8.0)
        grf = gui_sock.makefile("rb")
        try:
            gui_sock.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "client.hello",
                        "params": {
                            "token": info["token"],
                            "client_id": "cli_guard_gui",
                            "label": "main-gui",
                            "kind": "emacs-gui",
                            "pid": os.getpid(),
                            "session_id": "default",
                            "store_dir": str(self.sdir),
                        },
                    }
                )
            )
            grf.readline()

            hijack_dir = self.root / "hijack_store"
            hijack_dir.mkdir()
            other_sock = _connect_broker_socket(info, timeout=8.0)
            orf = other_sock.makefile("rb")
            try:
                other_sock.sendall(
                    encode_frame(
                        {
                            "jsonrpc": "2.0",
                            "id": 1,
                            "method": "client.hello",
                            "params": {
                                "token": info["token"],
                                "client_id": "cli_other",
                                "label": "scratch",
                                "kind": "emacs-gui",
                                "pid": os.getpid(),
                                "session_id": "default",
                                "store_dir": str(hijack_dir),
                            },
                        }
                    )
                )
                hresp = decode_frame(orf.readline())["result"]
                self.assertEqual(
                    Path(hresp["store_dir"]).resolve(), self.sdir.resolve()
                )
            finally:
                other_sock.close()
        finally:
            gui_sock.close()

        # 3. Deleting `broker.json` triggers watchdog self-reap (zero leaked daemons)
        (self.rdir / "broker.json").unlink()
        deadline = time.time() + 2.5
        while time.time() < deadline and pid_alive(bpid):
            time.sleep(0.08)
        self.assertFalse(pid_alive(bpid))

    def test_p2p_udp_cipher_stun_mux_roaming_and_smart_split_tunneling(self) -> None:
        import asyncio
        import secrets
        import socket as sock_mod
        import struct

        from server.p2p_transport import (
            PacketCipher,
            UdpMuxSession,
            build_stun_binding_request,
            create_bound_udp_socket,
            parse_stun_binding_response,
            should_route_via_remote,
        )

        # 1. AEAD cipher + anti-replay window + tamper rejection
        psk = secrets.token_hex(32)
        c_cli = PacketCipher(psk, 0x12345678, is_client=True)
        c_srv = PacketCipher(psk, 0x12345678, is_client=False)
        pkt1 = c_cli.seal(b"hello-p2p-mux")
        opened1 = c_srv.open(pkt1)
        self.assertIsNotNone(opened1)
        assert opened1 is not None
        self.assertEqual(opened1[1], b"hello-p2p-mux")
        # Replay of exact same packet MUST be rejected
        self.assertIsNone(c_srv.open(pkt1))
        # Bit-flip tamper MUST be rejected
        tampered = bytearray(c_cli.seal(b"secret"))
        tampered[-3] ^= 0xFF
        self.assertIsNone(c_srv.open(bytes(tampered)))

        # 2. RFC 5389 STUN Binding Request + XOR-MAPPED-ADDRESS response parser
        tx_id = b"0123456789ab"
        req = build_stun_binding_request(tx_id)
        self.assertEqual(len(req), 20)
        xport = 54321 ^ (0x2112A442 >> 16)
        xip = struct.unpack("!I", sock_mod.inet_aton("203.0.113.42"))[0] ^ 0x2112A442
        attr = struct.pack("!HHBBHI", 0x0020, 8, 0, 0x01, xport, xip)
        stun_resp = struct.pack("!HHI12s", 0x0101, len(attr), 0x2112A442, tx_id) + attr
        self.assertEqual(parse_stun_binding_response(stun_resp, tx_id), ("203.0.113.42", 54321))

        # 3. Smart Split-Tunneling rule engine (`split` vs `full`)
        custom = {"api.staging.corp-demo.org"}
        self.assertTrue(should_route_via_remote("localhost", egress_mode="split"))
        self.assertTrue(should_route_via_remote("127.0.0.1", egress_mode="split"))
        self.assertTrue(should_route_via_remote("192.168.31.222", egress_mode="split"))
        self.assertTrue(should_route_via_remote("100.88.1.9", egress_mode="split"))  # Tailnet
        self.assertTrue(should_route_via_remote("lightos", egress_mode="split"))
        self.assertTrue(should_route_via_remote("app.internal", egress_mode="split"))
        self.assertTrue(
            should_route_via_remote("api.staging.corp-demo.org", egress_mode="split", custom_hosts=custom)
        )
        self.assertFalse(should_route_via_remote("devhub.mgr", egress_mode="split", custom_hosts=custom))
        self.assertFalse(should_route_via_remote("cdn.jsdelivr.net", egress_mode="split", custom_hosts=custom))
        self.assertTrue(should_route_via_remote("cdn.jsdelivr.net", egress_mode="full", custom_hosts=custom))

        # 4. Live async `UdpMuxSession` hole-punch, multi-stream HTTP fetch, and live UDP port roaming!
        async def _exercise_udp_mux_and_roam() -> None:
            loop = asyncio.get_running_loop()
            s_srv = create_bound_udp_socket("127.0.0.1", 0)
            s_cli = create_bound_udp_socket("127.0.0.1", 0)
            srv_port = s_srv.getsockname()[1]
            old_cli_port = s_cli.getsockname()[1]

            mux_srv = UdpMuxSession(
                loop, s_srv, PacketCipher(psk, 777, is_client=False), is_client=False
            )
            mux_cli = UdpMuxSession(
                loop, s_cli, PacketCipher(psk, 777, is_client=True), is_client=True
            )
            await mux_srv.start()
            await mux_cli.start()
            try:
                punched = await mux_cli.hole_punch(
                    [{"ip": "127.0.0.1", "port": srv_port, "kind": "lan-p2p"}],
                    timeout=1.2,
                )
                self.assertIsNotNone(punched)
                assert punched is not None
                self.assertEqual(punched[0], "lan-p2p")

                # Concurrent multiplexed HTTP requests over UDP (verifies SACK + ordered EOF)
                async def _fetch_once() -> bytes:
                    st = await mux_cli.open_tcp_stream("127.0.0.1", self.port)
                    req_b = f"GET /login HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\nConnection: close\r\n\r\n".encode()
                    await st.write(req_b)
                    st.send_fin()
                    chunks = []
                    while True:
                        c = await st.read()
                        if not c:
                            break
                        chunks.append(c)
                    return b"".join(chunks)

                bodies = await asyncio.gather(*[_fetch_once() for _ in range(6)])
                for b in bodies:
                    self.assertIn(b"Persistent headless article text", b)

                # Roam client onto a brand-new UDP port mid-session without dropping mux!
                new_cli_port = await mux_cli.rebind_local_socket("127.0.0.1")
                self.assertNotEqual(new_cli_port, old_cli_port)
                await asyncio.sleep(0.05)
                self.assertGreaterEqual(mux_srv.roam_count, 1)
                self.assertEqual(mux_srv.peer_addr, ("127.0.0.1", new_cli_port))

                post_roam_body = await _fetch_once()
                self.assertIn(b"Signed In", post_roam_body)
            finally:
                mux_cli.close()
                mux_srv.close()

        asyncio.run(_exercise_udp_mux_and_roam())

    def test_session_mirror_tabs_and_cookie_vault_sync(self) -> None:
        code, chk = self.run_ctl("check")
        self.assertEqual(code, 0, chk)
        info = read_broker_info(self.rdir)
        assert info is not None
        from server.remote_bridge import call_forwarded_remote_broker
        import socket as sock_mod

        # Exercise `session.mirror_tabs` & `cookies.sync` directly over broker socket
        s = _connect_broker_socket(info, timeout=8.0)
        rf = s.makefile("rb")
        try:
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "client.hello",
                        "params": {
                            "token": info["token"],
                            "client_id": "cli_fed_peer",
                            "label": "emacs@MacBook",
                            "kind": "emacs-gui",
                            "pid": os.getpid(),
                            "session_id": "default",
                        },
                    }
                )
            )
            rf.readline()
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 2,
                        "method": "session.mirror_tabs",
                        "params": {
                            "session_id": "default",
                            "active_tab_id": "tab_mir02",
                            "tabs": [
                                {"tab_id": "tab_mir01", "url": "https://one.example/", "title": "One"},
                                {"tab_id": "tab_mir02", "url": "https://two.example/", "title": "Two", "scroll_y": 420},
                            ],
                        },
                    }
                )
            )
            mres = decode_frame(rf.readline())["result"]
            self.assertEqual(mres["tab_count"], 2)

            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 3,
                        "method": "cookies.sync",
                        "params": {
                            "session_id": "default",
                            "direction": "push",
                            "cookies": [
                                {"domain": ".example.com", "path": "/", "name": "SID", "value": "tok_abc", "httpOnly": True}
                            ],
                        },
                    }
                )
            )
            cres = decode_frame(rf.readline())["result"]
            self.assertEqual(cres["count"], 1)

            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 4,
                        "method": "cookies.sync",
                        "params": {"session_id": "default", "direction": "pull"},
                    }
                )
            )
            pres = decode_frame(rf.readline())["result"]
            self.assertEqual(len(pres["cookies"]), 1)
            self.assertEqual(pres["cookies"][0]["value"], "tok_abc")

            # 2. `active_domains` logout pruning removes deleted domain cookies
            #    while preserving untouched domains and `sessionOnly` (`expires=0`) cookies.
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 5,
                        "method": "cookies.sync",
                        "params": {
                            "session_id": "default",
                            "direction": "push",
                            "cookies": [
                                {
                                    "domain": ".github.com",
                                    "path": "/",
                                    "name": "user_session",
                                    "value": "gh_sess_01",
                                    "expires": 0.0,
                                    "httpOnly": True,
                                }
                            ],
                        },
                    }
                )
            )
            self.assertEqual(decode_frame(rf.readline())["result"]["count"], 2)

            # Simulate logging out of `example.com`: push empty cookie list for `active_domains=["example.com"]`
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 6,
                        "method": "cookies.sync",
                        "params": {
                            "session_id": "default",
                            "direction": "push",
                            "active_domains": ["example.com"],
                            "cookies": [],
                        },
                    }
                )
            )
            self.assertEqual(decode_frame(rf.readline())["result"]["count"], 1)

            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 7,
                        "method": "cookies.sync",
                        "params": {"session_id": "default", "direction": "pull"},
                    }
                )
            )
            after_logout = decode_frame(rf.readline())["result"]["cookies"]
            self.assertEqual(len(after_logout), 1)
            self.assertEqual(after_logout[0]["domain"], ".github.com")
            self.assertEqual(after_logout[0]["value"], "gh_sess_01")

            # 3. `storage.sync` persists SPA `localStorage` JWT tokens (e.g. Open WebUI)
            #    and honors `allow_empty=True` on explicit logout.
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 8,
                        "method": "storage.sync",
                        "params": {
                            "session_id": "default",
                            "direction": "push",
                            "origins": {
                                "http://127.0.0.1:8088": {"token": "jwt_openwebui_123"}
                            },
                        },
                    }
                )
            )
            self.assertEqual(decode_frame(rf.readline())["result"]["count"], 1)

            # Unhydrated empty push (`allow_empty=False`) must NOT clobber stored JWT
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 9,
                        "method": "storage.sync",
                        "params": {
                            "session_id": "default",
                            "direction": "push",
                            "origins": {"http://127.0.0.1:8088": {}},
                            "allow_empty": False,
                        },
                    }
                )
            )
            self.assertEqual(decode_frame(rf.readline())["result"]["count"], 1)

            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 10,
                        "method": "storage.sync",
                        "params": {"session_id": "default", "direction": "pull"},
                    }
                )
            )
            st_pull = decode_frame(rf.readline())["result"]["origins"]
            self.assertEqual(
                st_pull["http://127.0.0.1:8088"]["token"], "jwt_openwebui_123"
            )

            # Explicit logout (`allow_empty=True`) clears stored origin token
            s.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 11,
                        "method": "storage.sync",
                        "params": {
                            "session_id": "default",
                            "direction": "push",
                            "origins": {"http://127.0.0.1:8088": {}},
                            "allow_empty": True,
                        },
                    }
                )
            )
            self.assertEqual(decode_frame(rf.readline())["result"]["count"], 0)
        finally:
            s.close()

        # 4. Authoritative `_import_remote_tabs_into_session` replaces stale closed
        #    local `remote:<slug>` rows instead of unioning/resurrecting them.
        from server.egfx_browserd import BrowserBroker

        iso_rdir = Path(self._tmp.name) / "auth-rt"
        iso_sdir = Path(self._tmp.name) / "auth-st"
        iso_rdir.mkdir(parents=True, exist_ok=True)
        iso_sdir.mkdir(parents=True, exist_ok=True)
        brk = BrowserBroker(iso_rdir, iso_sdir)
        try:
            brk.store.open_or_append_tab(
                "remote:lightos",
                "https://old-closed-1.example/",
                tab_id="tab_old01",
                profile="remote-lightos",
            )
            brk.store.open_or_append_tab(
                "remote:lightos",
                "https://old-closed-2.example/",
                tab_id="tab_old02",
                profile="remote-lightos",
            )
            imported, act = brk._import_remote_tabs_into_session(
                "remote:lightos",
                "remote-lightos",
                [
                    {
                        "tab_id": "tab_new01",
                        "url": "https://new-kept.example/",
                        "title": "New Kept",
                        "pinned": True,
                        "scroll_y": 320,
                        "active": True,
                    }
                ],
                authoritative=True,
            )
            self.assertEqual(len(imported), 1)
            self.assertEqual(imported[0]["tab_id"], "tab_new01")
            self.assertEqual(imported[0]["title"], "New Kept")
            self.assertTrue(imported[0]["pinned"])
            self.assertEqual(imported[0]["scroll_y"], 320)
            self.assertIsNotNone(act)
            # Closing all remote tabs (`remote_tabs=[]`) leaves 0 tabs (no v3 fallback resurrection)
            empty_imp, empty_act = brk._import_remote_tabs_into_session(
                "remote:lightos", "remote-lightos", [], authoritative=True
            )
            self.assertEqual(empty_imp, [])
            self.assertIsNone(empty_act)
            cur_v3 = brk.store.conn.execute(
                "SELECT COUNT(*) FROM sessions WHERE name = ?", ("remote:lightos",)
            ).fetchone()[0]
            self.assertEqual(cur_v3, 0)
        finally:
            brk.store.close()

    def test_l1_l3_webprocess_memory_watch_and_syscall_cli_e2e(self) -> None:
        """End-to-end live verification of Rust L1-L3 Kernel CLI (`ps`/`bg`/`fg`, `memory`, `watch`, `syscall`)."""
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from urllib.parse import parse_qs, urlparse

        state = {"doc_rev": 1, "clock": 100, "build": "Passing"}

        class KernelE2EHandler(BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:
                pass

            def do_GET(self) -> None:
                parsed = urlparse(self.path)
                if parsed.path == "/doc":
                    rev = state["doc_rev"]
                    body = (
                        f"<!doctype html><html><head><title>Kernel Spec v{rev}</title></head>"
                        f"<body><article><h1>Distributed Web Runtime</h1>"
                        f"<p>Architecture revision {rev} with CJK 分布式网页内核全文检索.</p>"
                        f"</article></body></html>"
                    ).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                elif parsed.path == "/dash":
                    state["clock"] += 1
                    body = (
                        "<!doctype html><html><head><title>CI Monitor</title></head>"
                        f"<body><main><div id='ci-card'>Build Status: {state['build']} | "
                        f"Uptime: {state['clock']}s</div></main></body></html>"
                    ).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                elif parsed.path == "/search-ui":
                    body = (
                        "<!doctype html><html><head><title>Search App</title></head>"
                        "<body><input id='q-in' type='text' value=''>"
                        "<button id='go-btn' type='button'>Run</button>"
                        "<pre id='out'></pre>"
                        "<script>"
                        "document.getElementById('go-btn').addEventListener('click', function(){"
                        "  var q = document.getElementById('q-in').value || 'rust';"
                        "  fetch('/api/search?q=' + encodeURIComponent(q) + '&limit=5')"
                        "    .then(function(r){return r.json();})"
                        "    .then(function(d){document.getElementById('out').textContent = JSON.stringify(d);});"
                        "});"
                        "</script></body></html>"
                    ).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Set-Cookie", "API_AUTH=vault_live_77; Path=/; HttpOnly")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                elif parsed.path == "/api/search":
                    ck = self.headers.get("Cookie") or ""
                    if "API_AUTH=vault_live_77" not in ck:
                        self.send_response(401)
                        self.end_headers()
                        return
                    qs = parse_qs(parsed.query)
                    q = (qs.get("q") or [""])[0]
                    payload = json.dumps({"ok": True, "query": q, "matched": f"hit:{q}"}).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                else:
                    self.send_response(404)
                    self.end_headers()

        srv = ThreadingHTTPServer(("127.0.0.1", 0), KernelE2EHandler)
        port = srv.server_address[1]
        th = threading.Thread(target=srv.serve_forever, daemon=True)
        th.start()
        try:
            # 1. Verify Rust kernel engine & protocol rev 12
            code, chk = self.run_ctl("check")
            self.assertEqual(code, 0, chk)
            self.assertEqual(chk.get("engine"), "rust-kernel")
            self.assertGreaterEqual(chk.get("protocol_rev", 0), 12)

            # 2. L1 WebProcess `bg` -> `ps` -> L3 `memory ingest` -> `search` -> `diff`
            doc_url = f"http://127.0.0.1:{port}/doc"
            code, op = self.run_ctl("open", doc_url, "--headless")
            self.assertEqual(code, 0, op)
            tid = op["tab_id"]

            deadline = time.time() + 6.0
            while time.time() < deadline:
                c, ev = self.run_ctl("eval", "document.title", tid)
                if c == 0 and "Kernel Spec v1" in str(ev.get("value", "")):
                    break
                time.sleep(0.12)

            code, bg_res = self.run_ctl("bg", tid)
            self.assertEqual(code, 0, bg_res)
            code, ps_res = self.run_ctl("ps")
            self.assertEqual(code, 0, ps_res)
            self.assertGreaterEqual(ps_res.get("server_live_count", 0), 1)

            code, ing1 = self.run_ctl("memory", "ingest", tid)
            self.assertEqual(code, 0, ing1)
            self.assertTrue(ing1.get("ingested"))

            code, srch = self.run_ctl("memory", "search", "网页内核")
            self.assertEqual(code, 0, srch)
            self.assertEqual(srch.get("count"), 1)

            state["doc_rev"] = 2
            self.run_ctl("nav", "reload", "--tab", tid)
            deadline = time.time() + 6.0
            while time.time() < deadline:
                c, ev = self.run_ctl("eval", "document.title", tid)
                if c == 0 and "Kernel Spec v2" in str(ev.get("value", "")):
                    break
                time.sleep(0.12)
            code, ing2 = self.run_ctl("memory", "ingest", tid)
            self.assertEqual(code, 0, ing2)
            self.assertTrue(ing2.get("ingested"))

            code, diff = self.run_ctl("memory", "diff", doc_url)
            self.assertEqual(code, 0, diff)
            self.assertGreaterEqual(len(diff.get("changes", [])), 1)

            # 3. L3 2-cycle noise-masked `SemanticWatcher`: 0 false alarms on uptime clock, fires on real status change!
            dash_url = f"http://127.0.0.1:{port}/dash"
            code, w_add = self.run_ctl("watch", "add", dash_url, "--selector", "#ci-card", "--interval", "15")
            self.assertEqual(code, 0, w_add)
            wid = w_add["watcher"]["watch_id"]

            code, wc1 = self.run_ctl("watch", "check", wid)
            self.assertEqual(code, 0, wc1)
            self.assertFalse(wc1["outcome"]["fired"])
            code, wc2 = self.run_ctl("watch", "check", wid)
            self.assertEqual(code, 0, wc2)
            self.assertFalse(wc2["outcome"]["fired"])

            state["build"] = "FAILED"
            code, wc3 = self.run_ctl("watch", "check", wid)
            self.assertEqual(code, 0, wc3)
            self.assertTrue(wc3["outcome"]["fired"])

            # 4. L3 Live Web-to-API Syscall compiler & <50ms Fast-HTTP execution with HttpOnly OriginVault cookie!
            app_url = f"http://127.0.0.1:{port}/search-ui"
            code, app_op = self.run_ctl("open", app_url, "--headless")
            self.assertEqual(code, 0, app_op)
            app_tid = app_op["tab_id"]
            deadline = time.time() + 6.0
            while time.time() < deadline:
                c, ev = self.run_ctl("eval", "document.title", app_tid)
                if c == 0 and "Search App" in str(ev.get("value", "")):
                    break
                time.sleep(0.12)

            code, _ = self.run_ctl("syscall", "start", app_tid)
            self.assertEqual(code, 0)
            self.run_ctl(
                "eval",
                "(function(){var el=document.getElementById('q-in');el.value='kernel';el.dispatchEvent(new Event('input',{bubbles:true}));document.getElementById('go-btn').click();return 'ok';})()",
                app_tid,
            )
            deadline = time.time() + 5.0
            while time.time() < deadline:
                c, ev = self.run_ctl("eval", "document.getElementById('out').textContent", app_tid)
                if c == 0 and "hit:kernel" in str(ev.get("value", "")):
                    break
                time.sleep(0.1)
            # Flush HttpOnly `API_AUTH` cookie from headless WebView into L0 OriginVault via `fg` after `stop`
            code, comp = self.run_ctl("syscall", "stop", "demo-search", "--tab", app_tid)
            self.assertEqual(code, 0, comp)
            self.run_ctl("fg", app_tid)

            code, ran = self.run_ctl("syscall", "run", "demo-search", "q=emacs-os")
            self.assertEqual(code, 0, ran)
            self.assertEqual(ran.get("status"), 200)
            self.assertEqual(ran.get("mode_used"), "fast-http")
            self.assertEqual(ran.get("data", {}).get("matched"), "hit:emacs-os")
        finally:
            srv.shutdown()
            srv.server_close()

    def test_python_fallback_reports_unsupported_and_cached_rust_kernel_upgrades(self) -> None:
        """Issue #33 regression: Python fallback fails fast with `unsupported`/`rust-kernel`,
        while an isolated installed package without `native/egfx-browserd` auto-discovers
        cached `egfx-meshd`, upgrades any running Python broker, and runs `syscall` end-to-end.
        """
        import shutil
        import socket as sock_mod
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from urllib.parse import parse_qs, urlparse

        from server.protocol import server_code_fingerprint

        py_env = dict(os.environ)
        py_env["EGFX_BROWSER_FORCE_PYTHON_CTL"] = "1"
        py_env.pop("EGFX_BROWSER_KERNEL_BIN", None)

        def run_ctl_custom(ctl_path: Path, env: dict[str, str], *args: str) -> tuple[int, dict]:
            proc = subprocess.run(
                [
                    sys.executable,
                    str(ctl_path),
                    "--runtime-dir",
                    str(self.rdir),
                    "--store-dir",
                    str(self.sdir),
                    "--json",
                    *args,
                ],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=15,
                env=env,
            )
            out = proc.stdout.strip()
            return proc.returncode, (json.loads(out) if out else {})

        # 1. Forced Python fallback: CLI `check` advertises `python-fallback` + capabilities
        code, st = run_ctl_custom(CTL_BIN, py_env, "check")
        self.assertEqual(code, 0, st)
        self.assertEqual(st.get("engine"), "python-fallback")
        self.assertIn("sessions", st.get("capabilities") or [])
        self.assertNotIn("syscall", st.get("capabilities") or [])

        # 2. Forced Python fallback: `syscall list` exits 1 with `error=unsupported`, `need=rust-kernel`
        code, sc_err = run_ctl_custom(CTL_BIN, py_env, "syscall", "list")
        self.assertEqual(code, 1, sc_err)
        self.assertFalse(sc_err.get("ok"))
        self.assertEqual(sc_err.get("error"), "unsupported")
        self.assertEqual(sc_err.get("need"), "rust-kernel")
        self.assertIn("egfx-install-native", sc_err.get("hint", ""))

        # 3. Direct RPC `syscall.compile` / `syscall.list` on Python fallback returns -32601 unsupported
        py_info = read_broker_info(self.rdir)
        assert py_info is not None
        self.assertEqual(py_info.get("engine"), "python-fallback")
        if py_info.get("transport") == "tcp":
            host, port_s = str(py_info["address"]).rsplit(":", 1)
            sk = sock_mod.create_connection((host, int(port_s)), timeout=5.0)
        else:
            sk = sock_mod.socket(sock_mod.AF_UNIX, sock_mod.SOCK_STREAM)
            sk.settimeout(5.0)
            sk.connect(str(py_info["address"]))
        try:
            rf = sk.makefile("rb")
            sk.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "client.hello",
                        "params": {
                            "token": py_info["token"],
                            "client_id": "test_py_rpc",
                            "kind": "cli",
                            "pid": os.getpid(),
                        },
                    }
                )
            )
            hello = decode_frame(rf.readline())["result"]
            self.assertEqual(hello.get("engine"), "python-fallback")
            self.assertNotIn("syscall", hello.get("capabilities") or [])
            sk.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 2,
                        "method": "syscall.compile",
                        "params": {"session_id": "default", "name": "demo", "trace": {}},
                    }
                )
            )
            resp = decode_frame(rf.readline())
            err = resp.get("error") or {}
            self.assertEqual(err.get("code"), -32601)
            self.assertEqual((err.get("data") or {}).get("error"), "unsupported")
            self.assertEqual((err.get("data") or {}).get("need"), "rust-kernel")
        finally:
            sk.close()

        # 4. Simulated ELPA install (no `native/egfx-browserd`, no sibling `packages/egfx-mesh`)
        #    with prebuilt `egfx-meshd` in `XDG_CACHE_HOME/emacs-gfx/native/egfx-mesh/1/`.
        sfx = ".exe" if sys.platform == "win32" else ""
        src_kernel = next(
            (
                p
                for p in (
                    APP_ROOT.parent.parent / "packages" / "egfx-mesh" / "native" / f"egfx-meshd{sfx}",
                    APP_ROOT / "native" / f"egfx-browserd{sfx}",
                )
                if p.is_file() and os.access(str(p), os.X_OK)
            ),
            None,
        )
        if src_kernel is None:
            self.skipTest("Rust egfx-meshd kernel binary not built")

        elpa_pkg = self.root / "elpa" / "egfx-browser-0.7.5"
        (elpa_pkg / "bin").mkdir(parents=True)
        shutil.copy2(CTL_BIN, elpa_pkg / "bin" / "egfx-browser-ctl")
        shutil.copytree(APP_ROOT / "server", elpa_pkg / "server", ignore=shutil.ignore_patterns("__pycache__", "tests"))
        shutil.copytree(APP_ROOT / "assets", elpa_pkg / "assets")

        fake_xdg = self.root / "xdg-cache"
        cached_bin = fake_xdg / "emacs-gfx" / "native" / "egfx-mesh" / "1" / f"egfx-meshd{sfx}"
        cached_bin.parent.mkdir(parents=True)
        shutil.copy2(src_kernel, cached_bin)
        os.chmod(cached_bin, 0o755)

        rust_env = dict(os.environ)
        rust_env.pop("EGFX_BROWSER_FORCE_PYTHON_CTL", None)
        rust_env.pop("EGFX_BROWSER_KERNEL_BIN", None)
        rust_env.pop("EGFX_BROWSER_APP_ROOT", None)
        rust_env["XDG_CACHE_HOME"] = str(fake_xdg)

        # Calling isolated `bin/egfx-browser-ctl check` seamlessly upgrades the live Python broker
        # to the cached Rust kernel AND computes the exact matching `code_fingerprint`!
        code, st2 = run_ctl_custom(elpa_pkg / "bin" / "egfx-browser-ctl", rust_env, "check")
        self.assertEqual(code, 0, st2)
        self.assertEqual(st2.get("engine"), "rust-kernel")
        self.assertIn("syscall", st2.get("capabilities") or [])
        self.assertEqual(st2.get("code_fingerprint"), server_code_fingerprint(elpa_pkg))

        code, sl = run_ctl_custom(elpa_pkg / "bin" / "egfx-browser-ctl", rust_env, "syscall", "list")
        self.assertEqual(code, 0, sl)
        self.assertTrue(sl.get("ok"))

        # End-to-end `remote.push_cookies` (HttpOnly) + `syscall.compile` + `syscall run` via fast-http
        class EchoHandler(BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:
                pass

            def do_GET(self) -> None:
                parsed = urlparse(self.path)
                msg = (parse_qs(parsed.query).get("msg") or [""])[0]
                cookie_hdr = self.headers.get("Cookie", "")
                if "EGFX_AUTH=httponly_secret_33" not in cookie_hdr:
                    body = json.dumps({"error": "unauthorized"}).encode("utf-8")
                    self.send_response(401)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                body = json.dumps({"echo": msg, "authed": True}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        srv = ThreadingHTTPServer(("127.0.0.1", 0), EchoHandler)
        port = srv.server_address[1]
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            rust_info = read_broker_info(self.rdir)
            assert rust_info is not None
            self.assertEqual(rust_info.get("engine"), "rust-kernel")
            if rust_info.get("transport") == "tcp":
                host, port_s = str(rust_info["address"]).rsplit(":", 1)
                sk2 = sock_mod.create_connection((host, int(port_s)), timeout=5.0)
            else:
                sk2 = sock_mod.socket(sock_mod.AF_UNIX, sock_mod.SOCK_STREAM)
                sk2.settimeout(5.0)
                sk2.connect(str(rust_info["address"]))
            try:
                rf2 = sk2.makefile("rb")
                sk2.sendall(
                    encode_frame(
                        {
                            "jsonrpc": "2.0",
                            "id": 1,
                            "method": "client.hello",
                            "params": {
                                "token": rust_info["token"],
                                "client_id": "test_rust_rpc",
                                "kind": "cli",
                                "pid": os.getpid(),
                            },
                        }
                    )
                )
                decode_frame(rf2.readline())
                sk2.sendall(
                    encode_frame(
                        {
                            "jsonrpc": "2.0",
                            "id": 2,
                            "method": "remote.push_cookies",
                            "params": {
                                "session_id": "default",
                                "cookies": [
                                    {
                                        "name": "EGFX_AUTH",
                                        "value": "httponly_secret_33",
                                        "domain": "127.0.0.1",
                                        "path": "/",
                                        "httpOnly": True,
                                        "secure": False,
                                    }
                                ],
                            },
                        }
                    )
                )
                ck_resp = decode_frame(rf2.readline())
                self.assertIn("result", ck_resp, ck_resp)
                self.assertTrue(ck_resp["result"]["ok"])

                trace = {
                    "started_at": 1.0,
                    "ended_at": 2.0,
                    "page_url": f"http://127.0.0.1:{port}/",
                    "inputs": [{"epoch": 1, "key": "msg", "value": "hello-world", "ts": 1.5}],
                    "entries": [
                        {
                            "method": "GET",
                            "url": f"http://127.0.0.1:{port}/echo?msg=hello-world",
                            "status": 200,
                            "gesture_epoch": 1,
                            "response_body": "{\"echo\":\"hello-world\",\"authed\":true}",
                        }
                    ],
                }
                sk2.sendall(
                    encode_frame(
                        {
                            "jsonrpc": "2.0",
                            "id": 3,
                            "method": "syscall.compile",
                            "params": {"session_id": "default", "name": "echo-msg", "trace": trace},
                        }
                    )
                )
                comp_resp = decode_frame(rf2.readline())
                self.assertIn("result", comp_resp, comp_resp)
                self.assertTrue(comp_resp["result"]["ok"])
            finally:
                sk2.close()

            code, ran = run_ctl_custom(
                elpa_pkg / "bin" / "egfx-browser-ctl",
                rust_env,
                "syscall",
                "run",
                "echo-msg",
                "msg=fixed-issue-33",
            )
            self.assertEqual(code, 0, ran)
            self.assertEqual(ran.get("status"), 200)
            self.assertEqual(ran.get("mode_used"), "fast-http")
            self.assertEqual((ran.get("data") or {}).get("echo"), "fixed-issue-33")
            self.assertTrue((ran.get("data") or {}).get("authed"))

            # Verify dynamic cached `egfx-browser-host` discovery under `<XDG_CACHE_HOME>/emacs-gfx/native/egfx-browser-host/2/`
            # with NO `native/egfx-browser-host` inside the isolated ELPA package directory.
            rust_env.pop("EGFX_BROWSER_HOST_BIN", None)
            code, st_no_host = run_ctl_custom(elpa_pkg / "bin" / "egfx-browser-ctl", rust_env, "check")
            self.assertEqual(code, 0, st_no_host)
            self.assertFalse(st_no_host.get("worker_available"))
            self.assertNotIn("headless-host", st_no_host.get("capabilities") or [])

            cached_host = fake_xdg / "emacs-gfx" / "native" / "egfx-browser-host" / "2" / f"egfx-browser-host{sfx}"
            cached_host.parent.mkdir(parents=True, exist_ok=True)
            cached_host.write_text("#!/bin/sh\necho egfx-browser-host 0.4.0\n", encoding="utf-8")
            os.chmod(cached_host, 0o755)

            code, st_with_host = run_ctl_custom(elpa_pkg / "bin" / "egfx-browser-ctl", rust_env, "check")
            self.assertEqual(code, 0, st_with_host)
            self.assertTrue(st_with_host.get("worker_available"))
            self.assertIn("headless-host", st_with_host.get("capabilities") or [])
        finally:
            srv.shutdown()
            srv.server_close()

    def test_python_stdlib_peer_agent_static_mount_parity(self) -> None:
        """Verify `peer_agent.py` `static.mount` serves HTML, relative CSS, Markdown, Range 206, and blocks `..`."""
        import shutil

        peer_py = APP_ROOT.parent.parent / "packages" / "egfx-mesh" / "kernel" / "src" / "fabric" / "peer_agent.py"
        self.assertTrue(peer_py.is_file(), f"missing peer_agent.py at {peer_py}")
        fake_home = Path(tempfile.mkdtemp(prefix="egfx-peer-sm-"))
        self.addCleanup(lambda: shutil.rmtree(fake_home, ignore_errors=True))

        site_dir = fake_home / "site"
        site_dir.mkdir(parents=True, exist_ok=True)
        (site_dir / "index.html").write_text(
            "<!doctype html><link rel='stylesheet' href='style.css'><h1>NAS Peer Static</h1>",
            encoding="utf-8",
        )
        (site_dir / "style.css").write_text("body { background: #102030; }", encoding="utf-8")
        (site_dir / "notes.md").write_text("# 群晖节点静态挂载\n\n支持相对资源。\n", encoding="utf-8")
        sample_bytes = b"0123456789abcdefghijklmnopqrstuvwxyz"
        (site_dir / "sample.bin").write_bytes(sample_bytes)

        peer_env = dict(os.environ, HOME=str(fake_home))
        proc = subprocess.run(
            [sys.executable, str(peer_py), "--ensure"],
            env=peer_env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        boot = json.loads(proc.stdout.strip())
        addr = boot["broker_address"]
        tok = boot["broker_token"]
        pid = json.loads((fake_home / ".cache" / "egfx-mesh" / "peer" / "peer_broker.json").read_text())["pid"]
        self.addCleanup(lambda: os.kill(pid, 15) if pid > 1 else None)

        host_s, port_s = addr.rsplit(":", 1)
        with socket.create_connection((host_s, int(port_s)), timeout=3.0) as sk:
            rf = sk.makefile("rb")
            sk.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "client.hello",
                        "params": {"token": tok},
                    }
                )
            )
            self.assertTrue(decode_frame(rf.readline())["result"]["ok"])

            sk.sendall(
                encode_frame(
                    {
                        "jsonrpc": "2.0",
                        "id": 2,
                        "method": "static.mount",
                        "params": {"path": str(site_dir / "index.html")},
                    }
                )
            )
            mres = decode_frame(rf.readline())["result"]
            self.assertTrue(mres["ok"])
            murl = mres["url"]
            self.assertIn("/s/", murl)
            self.assertEqual(mres["entry"], "index.html")

            with urllib.request.urlopen(murl, timeout=3.0) as resp:
                self.assertIn("NAS Peer Static", resp.read().decode("utf-8"))
            css_url = murl.rsplit("/", 1)[0] + "/style.css"
            with urllib.request.urlopen(css_url, timeout=3.0) as resp:
                self.assertIn("#102030", resp.read().decode("utf-8"))
            md_url = murl.rsplit("/", 1)[0] + "/notes.md"
            with urllib.request.urlopen(md_url, timeout=3.0) as resp:
                self.assertIn("群晖节点静态挂载", resp.read().decode("utf-8"))
            with urllib.request.urlopen(md_url + "?raw=1", timeout=3.0) as resp:
                self.assertTrue(resp.read().decode("utf-8").startswith("# 群晖节点"))
            req_rng = urllib.request.Request(
                murl.rsplit("/", 1)[0] + "/sample.bin",
                headers={"Range": "bytes=4-15"},
            )
            with urllib.request.urlopen(req_rng, timeout=3.0) as resp:
                self.assertEqual(resp.status, 206)
                self.assertEqual(resp.read(), sample_bytes[4:16])

            from urllib.parse import urlparse

            up = urlparse(murl)
            tok_seg = [x for x in up.path.split("/") if x][1]
            with socket.create_connection(("127.0.0.1", up.port), timeout=2.0) as rs:
                rs.sendall(
                    f"GET /s/{tok_seg}/..%2f..%2fetc%2fpasswd HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".encode("ascii")
                )
                first_ln = rs.recv(256).splitlines()[0].decode("latin-1")
                self.assertIn("403", first_ln)


if __name__ == "__main__":
    unittest.main()
