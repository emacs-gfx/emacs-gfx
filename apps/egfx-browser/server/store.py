"""Schema v4 SQLite WAL persistence shared between Elisp L0 and egfx-browserd."""

from __future__ import annotations

import json
import socket
import sqlite3
import time
from pathlib import Path
from typing import Any

from .protocol import gen_id, pid_alive

SCHEMA_VERSION = "4"


class BrowserStore:
    """Crash-safe SQLite WAL store over `<store_dir>/browser.sqlite`."""

    def __init__(self, store_dir: Path) -> None:
        self.store_dir = store_dir.expanduser().resolve()
        self.store_dir.mkdir(parents=True, exist_ok=True)
        self.db_path = self.store_dir / "browser.sqlite"
        self.conn = sqlite3.connect(
            str(self.db_path), timeout=5.0, isolation_level=None
        )
        self.conn.row_factory = sqlite3.Row
        self._init_schema()

    def switch_dir(self, new_dir: Path) -> None:
        resolved = new_dir.expanduser().resolve()
        if resolved == self.store_dir:
            return
        try:
            self.conn.close()
        except Exception:
            pass
        self.__init__(resolved)

    def close(self) -> None:
        try:
            self.conn.close()
        except Exception:
            pass

    def reset_orphaned_worker_tabs(self) -> int:
        """Reset stale `worker`-owned / non-embedded tabs left by a dead broker."""
        rows = self.conn.execute(
            "SELECT DISTINCT session_id FROM session_tabs "
            "WHERE owner_client = 'worker' OR host_mode != 'embedded'"
        ).fetchall()
        if not rows:
            return 0
        now = time.time()
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            cur = self.conn.execute(
                "UPDATE session_tabs SET host_mode = 'embedded', owner_client = '', updated_at = ? "
                "WHERE owner_client = 'worker' OR host_mode != 'embedded'",
                (now,),
            )
            count = int(cur.rowcount or 0)
            for r in rows:
                self._mirror_v3_session(str(r["session_id"]))
            self.conn.execute("COMMIT")
        except Exception:
            self.conn.execute("ROLLBACK")
            raise
        return count

    def _init_schema(self) -> None:
        c = self.conn
        c.execute("PRAGMA journal_mode=WAL")
        c.execute("PRAGMA synchronous=NORMAL")
        c.execute("PRAGMA busy_timeout=3000")
        c.executescript(
            """
            CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE IF NOT EXISTS history (
              url TEXT PRIMARY KEY,
              title TEXT NOT NULL DEFAULT '',
              visit_count INTEGER NOT NULL DEFAULT 1,
              typed_count INTEGER NOT NULL DEFAULT 0,
              last_visited REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS bookmarks (
              url TEXT PRIMARY KEY,
              title TEXT NOT NULL DEFAULT '',
              folder TEXT NOT NULL DEFAULT '',
              tags TEXT NOT NULL DEFAULT '',
              notes TEXT NOT NULL DEFAULT '',
              created_at REAL NOT NULL,
              updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS sessions (
              name TEXT NOT NULL,
              position INTEGER NOT NULL,
              url TEXT NOT NULL,
              title TEXT NOT NULL DEFAULT '',
              zoom REAL NOT NULL DEFAULT 1.0,
              pinned INTEGER NOT NULL DEFAULT 0,
              scroll_x INTEGER NOT NULL DEFAULT 0,
              scroll_y INTEGER NOT NULL DEFAULT 0,
              active INTEGER NOT NULL DEFAULT 0,
              profile TEXT NOT NULL DEFAULT 'default',
              saved_at REAL NOT NULL,
              PRIMARY KEY (name, position)
            );
            CREATE TABLE IF NOT EXISTS workspace_sessions (
              session_id TEXT PRIMARY KEY,
              label TEXT NOT NULL,
              scope TEXT NOT NULL DEFAULT 'global',
              project_root TEXT NOT NULL DEFAULT '',
              active_tab_id TEXT NOT NULL DEFAULT '',
              parent_id TEXT NOT NULL DEFAULT '',
              created_at REAL NOT NULL,
              updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS session_tabs (
              tab_id TEXT PRIMARY KEY,
              session_id TEXT NOT NULL,
              position INTEGER NOT NULL,
              url TEXT NOT NULL,
              title TEXT NOT NULL DEFAULT '',
              profile TEXT NOT NULL DEFAULT 'default',
              pinned INTEGER NOT NULL DEFAULT 0,
              zoom REAL NOT NULL DEFAULT 1.0,
              scroll_x INTEGER NOT NULL DEFAULT 0,
              scroll_y INTEGER NOT NULL DEFAULT 0,
              scroll_ratio REAL NOT NULL DEFAULT 0.0,
              muted INTEGER NOT NULL DEFAULT 0,
              host_mode TEXT NOT NULL DEFAULT 'embedded',
              owner_client TEXT NOT NULL DEFAULT '',
              act_state TEXT NOT NULL DEFAULT 'idle',
              act_kind TEXT NOT NULL DEFAULT '',
              act_msg TEXT NOT NULL DEFAULT '',
              need_human INTEGER NOT NULL DEFAULT 0,
              updated_at REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_session_tabs_sid_pos
              ON session_tabs(session_id, position);
            CREATE TABLE IF NOT EXISTS tab_checkpoints (
              tab_id TEXT PRIMARY KEY,
              history_json TEXT NOT NULL DEFAULT '[]',
              drafts_json TEXT NOT NULL DEFAULT '{}',
              media_time REAL NOT NULL DEFAULT 0.0,
              anchor_json TEXT NOT NULL DEFAULT '{}',
              updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS client_leases (
              client_id TEXT PRIMARY KEY,
              label TEXT NOT NULL,
              kind TEXT NOT NULL DEFAULT 'emacs-gui',
              host TEXT NOT NULL,
              pid INTEGER NOT NULL,
              session_id TEXT NOT NULL,
              remote_control INTEGER NOT NULL DEFAULT 0,
              heartbeat_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS pending_queue (
              seq INTEGER PRIMARY KEY AUTOINCREMENT,
              session_id TEXT NOT NULL,
              action TEXT NOT NULL,
              payload_json TEXT NOT NULL,
              created_at REAL NOT NULL
            );
            """
        )
        c.execute(
            "INSERT OR REPLACE INTO meta (key, value) VALUES ('schema_version', ?)",
            (SCHEMA_VERSION,),
        )

    def ensure_session(
        self,
        session_id: str,
        label: str | None = None,
        scope: str | None = None,
        project_root: str = "",
        parent_id: str = "",
    ) -> dict[str, Any]:
        sid = (session_id or "default").strip() or "default"
        row = self.conn.execute(
            "SELECT * FROM workspace_sessions WHERE session_id = ?", (sid,)
        ).fetchone()
        if row:
            return dict(row)
        now = time.time()
        lbl = (label or sid).strip() or sid
        sc = scope or ("global" if sid == "default" else "named")
        self.conn.execute(
            """
            INSERT OR REPLACE INTO workspace_sessions
              (session_id, label, scope, project_root, active_tab_id, parent_id, created_at, updated_at)
            VALUES (?, ?, ?, ?, '', ?, ?, ?)
            """,
            (sid, lbl, sc, project_root, parent_id, now, now),
        )
        return {
            "session_id": sid,
            "label": lbl,
            "scope": sc,
            "project_root": project_root,
            "active_tab_id": "",
            "parent_id": parent_id,
            "created_at": now,
            "updated_at": now,
        }

    def list_sessions(self) -> list[dict[str, Any]]:
        self.ensure_session("default")
        rows = self.conn.execute(
            """
            SELECT s.*,
              (SELECT COUNT(*) FROM session_tabs t WHERE t.session_id = s.session_id) AS tab_count,
              (SELECT COUNT(*) FROM session_tabs t WHERE t.session_id = s.session_id AND t.need_human = 1) AS blocked_count
            FROM workspace_sessions s
            ORDER BY CASE WHEN s.session_id = 'default' THEN 0 ELSE 1 END, s.updated_at DESC
            """
        ).fetchall()
        return [dict(r) for r in rows]

    def _row_to_tab(self, r: sqlite3.Row, active_tab_id: str = "") -> dict[str, Any]:
        d = dict(r)
        d["pinned"] = bool(d.get("pinned"))
        d["muted"] = bool(d.get("muted"))
        d["need_human"] = bool(d.get("need_human"))
        d["active"] = bool(active_tab_id and d["tab_id"] == active_tab_id)
        ckpt = self.conn.execute(
            "SELECT history_json, drafts_json, media_time, anchor_json FROM tab_checkpoints WHERE tab_id = ?",
            (d["tab_id"],),
        ).fetchone()
        if ckpt:
            d["history_json"] = ckpt["history_json"]
            d["drafts_json"] = ckpt["drafts_json"]
            d["media_time"] = ckpt["media_time"]
            d["anchor_json"] = ckpt["anchor_json"]
        else:
            d["history_json"] = "[]"
            d["drafts_json"] = "{}"
            d["media_time"] = 0.0
            d["anchor_json"] = "{}"
        return d

    def get_session(self, session_id: str) -> dict[str, Any]:
        meta = self.ensure_session(session_id)
        act = meta.get("active_tab_id") or ""
        rows = self.conn.execute(
            "SELECT * FROM session_tabs WHERE session_id = ? ORDER BY position ASC",
            (meta["session_id"],),
        ).fetchall()
        tabs = [self._row_to_tab(r, act) for r in rows]
        return {**meta, "tabs": tabs}

    def list_tabs(self, session_id: str | None = None) -> list[dict[str, Any]]:
        if session_id:
            return self.get_session(session_id)["tabs"]
        active_map = {
            r["session_id"]: (r["active_tab_id"] or "")
            for r in self.conn.execute(
                "SELECT session_id, active_tab_id FROM workspace_sessions"
            ).fetchall()
        }
        rows = self.conn.execute(
            "SELECT * FROM session_tabs ORDER BY session_id ASC, position ASC"
        ).fetchall()
        return [self._row_to_tab(r, active_map.get(r["session_id"], "")) for r in rows]

    def get_tab(self, tab_id: str) -> dict[str, Any] | None:
        row = self.conn.execute(
            "SELECT * FROM session_tabs WHERE tab_id = ?", (tab_id,)
        ).fetchone()
        if not row:
            return None
        srow = self.conn.execute(
            "SELECT active_tab_id FROM workspace_sessions WHERE session_id = ?",
            (row["session_id"],),
        ).fetchone()
        act = (srow["active_tab_id"] or "") if srow else ""
        return self._row_to_tab(row, act)

    def _mirror_v3_session(self, sid: str) -> None:
        srow = self.conn.execute(
            "SELECT active_tab_id FROM workspace_sessions WHERE session_id = ?", (sid,)
        ).fetchone()
        act = (srow["active_tab_id"] or "") if srow else ""
        rows = self.conn.execute(
            "SELECT * FROM session_tabs WHERE session_id = ? ORDER BY position ASC",
            (sid,),
        ).fetchall()
        now = time.time()
        self.conn.execute("DELETE FROM sessions WHERE name = ?", (sid,))
        for idx, r in enumerate(rows):
            self.conn.execute(
                """
                INSERT INTO sessions
                  (name, position, url, title, zoom, pinned, scroll_x, scroll_y, active, profile, saved_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    sid,
                    idx,
                    r["url"],
                    r["title"],
                    float(r["zoom"]),
                    int(r["pinned"]),
                    int(r["scroll_x"]),
                    int(r["scroll_y"]),
                    1 if (act and r["tab_id"] == act) else 0,
                    r["profile"],
                    now,
                ),
            )

    def open_or_append_tab(
        self,
        session_id: str,
        url: str,
        *,
        tab_id: str | None = None,
        title: str = "",
        profile: str = "default",
        pinned: bool = False,
        active: bool = True,
        host_mode: str = "embedded",
        owner_client: str = "",
    ) -> dict[str, Any]:
        meta = self.ensure_session(session_id)
        sid = meta["session_id"]
        tid = tab_id or gen_id("tab")
        now = time.time()
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            max_pos_row = self.conn.execute(
                "SELECT COALESCE(MAX(position), -1) FROM session_tabs WHERE session_id = ?",
                (sid,),
            ).fetchone()
            pos = int(max_pos_row[0]) + 1 if max_pos_row else 0
            self.conn.execute(
                """
                INSERT OR REPLACE INTO session_tabs
                  (tab_id, session_id, position, url, title, profile, pinned, zoom,
                   scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
                   act_state, act_kind, act_msg, need_human, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, 1.0, 0, 0, 0.0, 0, ?, ?, 'idle', '', '', 0, ?)
                """,
                (
                    tid,
                    sid,
                    pos,
                    url,
                    title,
                    profile or "default",
                    1 if pinned else 0,
                    host_mode,
                    owner_client,
                    now,
                ),
            )
            if active or not meta.get("active_tab_id"):
                self.conn.execute(
                    "UPDATE workspace_sessions SET active_tab_id = ?, updated_at = ? WHERE session_id = ?",
                    (tid, now, sid),
                )
            else:
                self.conn.execute(
                    "UPDATE workspace_sessions SET updated_at = ? WHERE session_id = ?",
                    (now, sid),
                )
            self._mirror_v3_session(sid)
            self.conn.execute("COMMIT")
        except Exception:
            self.conn.execute("ROLLBACK")
            raise
        return self.get_tab(tid) or {"tab_id": tid, "session_id": sid, "url": url}

    def update_tab(self, tab_id: str, **fields: Any) -> dict[str, Any] | None:
        cur = self.get_tab(tab_id)
        if not cur:
            return None
        allowed = {
            "url",
            "title",
            "profile",
            "pinned",
            "zoom",
            "scroll_x",
            "scroll_y",
            "scroll_ratio",
            "muted",
            "host_mode",
            "owner_client",
            "act_state",
            "act_kind",
            "act_msg",
            "need_human",
        }
        now = time.time()
        sets: list[str] = ["updated_at = ?"]
        vals: list[Any] = [now]
        for k, v in fields.items():
            if k in allowed and v is not None:
                sets.append(f"{k} = ?")
                if k in ("pinned", "muted", "need_human"):
                    vals.append(1 if v else 0)
                else:
                    vals.append(v)
        vals.append(tab_id)
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            self.conn.execute(
                f"UPDATE session_tabs SET {', '.join(sets)} WHERE tab_id = ?", vals
            )
            ckpt_keys = ("history_json", "drafts_json", "media_time", "anchor_json")
            if any(k in fields and fields[k] is not None for k in ckpt_keys):
                self.conn.execute(
                    """
                    INSERT OR REPLACE INTO tab_checkpoints
                      (tab_id, history_json, drafts_json, media_time, anchor_json, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                    (
                        tab_id,
                        fields.get("history_json", cur.get("history_json", "[]")),
                        fields.get("drafts_json", cur.get("drafts_json", "{}")),
                        float(fields.get("media_time", cur.get("media_time", 0.0))),
                        fields.get("anchor_json", cur.get("anchor_json", "{}")),
                        now,
                    ),
                )
            if fields.get("active"):
                self.conn.execute(
                    "UPDATE workspace_sessions SET active_tab_id = ?, updated_at = ? WHERE session_id = ?",
                    (tab_id, now, cur["session_id"]),
                )
            self._mirror_v3_session(cur["session_id"])
            self.conn.execute("COMMIT")
        except Exception:
            self.conn.execute("ROLLBACK")
            raise
        return self.get_tab(tab_id)

    def close_tab(self, tab_id: str) -> dict[str, Any] | None:
        cur = self.get_tab(tab_id)
        if not cur:
            return None
        sid = cur["session_id"]
        now = time.time()
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            self.conn.execute("DELETE FROM session_tabs WHERE tab_id = ?", (tab_id,))
            self.conn.execute("DELETE FROM tab_checkpoints WHERE tab_id = ?", (tab_id,))
            rem = self.conn.execute(
                "SELECT tab_id FROM session_tabs WHERE session_id = ? ORDER BY position ASC",
                (sid,),
            ).fetchall()
            for idx, r in enumerate(rem):
                self.conn.execute(
                    "UPDATE session_tabs SET position = ? WHERE tab_id = ?",
                    (idx, r["tab_id"]),
                )
            new_act = rem[-1]["tab_id"] if rem else ""
            self.conn.execute(
                """
                UPDATE workspace_sessions
                SET active_tab_id = CASE WHEN active_tab_id = ? THEN ? ELSE active_tab_id END,
                    updated_at = ?
                WHERE session_id = ?
                """,
                (tab_id, new_act, now, sid),
            )
            self._mirror_v3_session(sid)
            self.conn.execute("COMMIT")
        except Exception:
            self.conn.execute("ROLLBACK")
            raise
        return cur

    def mirror_session_tabs(
        self,
        session_id: str,
        tabs: list[dict[str, Any]],
        *,
        active_tab_id: str = "",
        owner_client: str = "",
        preserve_worker_tabs: bool = True,
    ) -> list[dict[str, Any]]:
        """Atomically mirror an ordered client tab list into `session_id`."""
        meta = self.ensure_session(session_id)
        sid = meta["session_id"]
        now = time.time()
        incoming_ids = {
            str(t.get("tab_id") or "").strip()
            for t in tabs
            if isinstance(t, dict) and str(t.get("tab_id") or "").strip()
        }
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            existing_rows = self.conn.execute(
                "SELECT * FROM session_tabs WHERE session_id = ? ORDER BY position ASC",
                (sid,),
            ).fetchall()
            kept_worker_rows = [
                dict(r)
                for r in existing_rows
                if preserve_worker_tabs
                and r["owner_client"] == "worker"
                and r["tab_id"] not in incoming_ids
            ]
            for r in existing_rows:
                tid0 = r["tab_id"]
                if tid0 not in incoming_ids and not (
                    preserve_worker_tabs and r["owner_client"] == "worker"
                ):
                    self.conn.execute("DELETE FROM session_tabs WHERE tab_id = ?", (tid0,))
                    self.conn.execute("DELETE FROM tab_checkpoints WHERE tab_id = ?", (tid0,))

            pos = 0
            chosen_active = active_tab_id.strip()
            for item in tabs:
                if not isinstance(item, dict):
                    continue
                url = str(item.get("url") or "").strip()
                if not url or url == "about:blank":
                    continue
                tid = str(item.get("tab_id") or "").strip() or gen_id("tab")
                prev = self.conn.execute(
                    "SELECT owner_client, host_mode, act_state, act_kind, act_msg, need_human FROM session_tabs WHERE tab_id = ?",
                    (tid,),
                ).fetchone()
                if prev and prev["owner_client"] == "worker" and preserve_worker_tabs:
                    hmode = prev["host_mode"]
                    oclient = "worker"
                else:
                    hmode = str(item.get("host_mode") or "embedded")
                    oclient = owner_client or str(item.get("owner_client") or "")
                self.conn.execute(
                    """
                    INSERT OR REPLACE INTO session_tabs
                      (tab_id, session_id, position, url, title, profile, pinned, zoom,
                       scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
                       act_state, act_kind, act_msg, need_human, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        tid,
                        sid,
                        pos,
                        url,
                        str(item.get("title") or ""),
                        str(item.get("profile") or "default"),
                        1 if item.get("pinned") else 0,
                        float(item.get("zoom") or 1.0),
                        int(item.get("scroll_x") or 0),
                        int(item.get("scroll_y") or 0),
                        float(item.get("scroll_ratio") or 0.0),
                        1 if item.get("muted") else 0,
                        hmode,
                        oclient,
                        prev["act_state"] if prev else str(item.get("act_state") or "idle"),
                        prev["act_kind"] if prev else str(item.get("act_kind") or ""),
                        prev["act_msg"] if prev else str(item.get("act_msg") or ""),
                        int(prev["need_human"]) if prev else (1 if item.get("need_human") else 0),
                        now,
                    ),
                )
                self.conn.execute(
                    """
                    INSERT OR REPLACE INTO tab_checkpoints
                      (tab_id, history_json, drafts_json, media_time, anchor_json, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                    (
                        tid,
                        str(item.get("history_json") or "[]"),
                        str(item.get("drafts_json") or "{}"),
                        float(item.get("media_time") or 0.0),
                        str(item.get("anchor_json") or "{}"),
                        now,
                    ),
                )
                if item.get("active") and not chosen_active:
                    chosen_active = tid
                pos += 1

            for wr in kept_worker_rows:
                self.conn.execute(
                    "UPDATE session_tabs SET position = ? WHERE tab_id = ?",
                    (pos, wr["tab_id"]),
                )
                pos += 1

            if not chosen_active:
                last_row = self.conn.execute(
                    "SELECT tab_id FROM session_tabs WHERE session_id = ? ORDER BY position DESC LIMIT 1",
                    (sid,),
                ).fetchone()
                chosen_active = str(last_row["tab_id"]) if last_row else ""

            self.conn.execute(
                "UPDATE workspace_sessions SET active_tab_id = ?, updated_at = ? WHERE session_id = ?",
                (chosen_active, now, sid),
            )
            self._mirror_v3_session(sid)
            self.conn.execute("COMMIT")
        except Exception:
            self.conn.execute("ROLLBACK")
            raise
        return self.list_tabs(sid)

    def fork_session(
        self, source_id: str, new_id: str, label: str | None = None
    ) -> dict[str, Any]:
        src = self.get_session(source_id)
        dst_id = new_id.strip()
        lbl = (label or dst_id).strip() or dst_id
        now = time.time()
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            self.conn.execute(
                "DELETE FROM session_tabs WHERE session_id = ?", (dst_id,)
            )
            new_act = ""
            for idx, t in enumerate(src["tabs"]):
                ntid = gen_id("tab")
                if t.get("active") or not new_act:
                    new_act = ntid
                self.conn.execute(
                    """
                    INSERT INTO session_tabs
                      (tab_id, session_id, position, url, title, profile, pinned, zoom,
                       scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
                       act_state, act_kind, act_msg, need_human, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'embedded', '', 'idle', '', '', 0, ?)
                    """,
                    (
                        ntid,
                        dst_id,
                        idx,
                        t["url"],
                        t["title"],
                        t["profile"],
                        1 if t["pinned"] else 0,
                        float(t["zoom"]),
                        int(t["scroll_x"]),
                        int(t["scroll_y"]),
                        float(t["scroll_ratio"]),
                        1 if t["muted"] else 0,
                        now,
                    ),
                )
                self.conn.execute(
                    """
                    INSERT OR REPLACE INTO tab_checkpoints
                      (tab_id, history_json, drafts_json, media_time, anchor_json, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                    (
                        ntid,
                        t.get("history_json", "[]"),
                        t.get("drafts_json", "{}"),
                        float(t.get("media_time", 0.0)),
                        t.get("anchor_json", "{}"),
                        now,
                    ),
                )
            self.conn.execute(
                """
                INSERT OR REPLACE INTO workspace_sessions
                  (session_id, label, scope, project_root, active_tab_id, parent_id, created_at, updated_at)
                VALUES (?, ?, 'named', '', ?, ?, ?, ?)
                """,
                (dst_id, lbl, new_act, src["session_id"], now, now),
            )
            self._mirror_v3_session(dst_id)
            self.conn.execute("COMMIT")
        except Exception:
            self.conn.execute("ROLLBACK")
            raise
        return self.get_session(dst_id)

    def delete_session(self, session_id: str) -> bool:
        sid = session_id.strip()
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            self.conn.execute(
                "DELETE FROM tab_checkpoints WHERE tab_id IN (SELECT tab_id FROM session_tabs WHERE session_id = ?)",
                (sid,),
            )
            self.conn.execute("DELETE FROM session_tabs WHERE session_id = ?", (sid,))
            self.conn.execute(
                "DELETE FROM workspace_sessions WHERE session_id = ?", (sid,)
            )
            self.conn.execute("DELETE FROM pending_queue WHERE session_id = ?", (sid,))
            self.conn.execute("DELETE FROM sessions WHERE name = ?", (sid,))
            self.conn.execute("COMMIT")
        except Exception:
            self.conn.execute("ROLLBACK")
            raise
        return True

    def enqueue_pending(
        self, session_id: str, action: str, payload: dict[str, Any]
    ) -> int:
        now = time.time()
        cur = self.conn.execute(
            "INSERT INTO pending_queue (session_id, action, payload_json, created_at) VALUES (?, ?, ?, ?)",
            (session_id, action, json.dumps(payload, ensure_ascii=False), now),
        )
        return int(cur.lastrowid or 0)

    def upsert_lease(
        self,
        client_id: str,
        label: str,
        kind: str,
        host: str,
        pid: int,
        session_id: str,
        remote_control: bool,
    ) -> None:
        self.conn.execute(
            """
            INSERT OR REPLACE INTO client_leases
              (client_id, label, kind, host, pid, session_id, remote_control, heartbeat_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                client_id,
                label,
                kind,
                host or socket.gethostname(),
                int(pid),
                session_id,
                1 if remote_control else 0,
                time.time(),
            ),
        )

    def remove_lease(self, client_id: str) -> None:
        self.conn.execute(
            "DELETE FROM client_leases WHERE client_id = ?", (client_id,)
        )
        self.conn.execute(
            "UPDATE session_tabs SET owner_client = '' WHERE owner_client = ?",
            (client_id,),
        )

    def list_leases(self, ttl_sec: float = 30.0) -> list[dict[str, Any]]:
        cutoff = time.time() - ttl_sec
        local_host = socket.gethostname()
        rows = self.conn.execute(
            "SELECT * FROM client_leases ORDER BY heartbeat_at DESC"
        ).fetchall()
        live: list[dict[str, Any]] = []
        for r in rows:
            d = dict(r)
            same_host = d["host"] in (
                local_host,
                local_host.split(".")[0],
            ) or local_host.startswith(d["host"].split(".")[0])
            if d["heartbeat_at"] >= cutoff and (
                not same_host or pid_alive(int(d["pid"]))
            ):
                d["remote_control"] = bool(d["remote_control"])
                live.append(d)
            else:
                self.remove_lease(d["client_id"])
        return live
