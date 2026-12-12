//! Unified Multi-Node Human-in-the-Loop Attention Inbox (`inbox`).
//!
//! Normalizes every item needing human review across all connected machines
//! (`local`, `lightos`, `windows`) and all execution surfaces:
//!   - `pty`:   CLI AI Agent `[y/n]` approval prompts, model capacity stalls,
//!              and interactive OAuth URLs
//!   - `web`:   Browser tabs blocked on SSO login, 2FA QR scan, or CAPTCHA
//!   - `watch`: Triggered 24/7 Page Watcher change alerts

use crate::vault::str_field;
use serde_json::{json, Value};
use std::collections::HashSet;
use std::sync::Mutex;

pub struct AttentionInbox {
    dismissed_ids: Mutex<HashSet<String>>,
}

impl Default for AttentionInbox {
    fn default() -> Self {
        Self::new()
    }
}

impl AttentionInbox {
    pub fn new() -> Self {
        Self {
            dismissed_ids: Mutex::new(HashSet::new()),
        }
    }

    pub fn dismiss(&self, item_id: &str) {
        if let Ok(mut set) = self.dismissed_ids.lock() {
            set.insert(item_id.trim().to_string());
        }
    }

    pub fn clear_dismissed(&self, item_id: &str) {
        if let Ok(mut set) = self.dismissed_ids.lock() {
            set.remove(item_id.trim());
        }
    }

    /// Aggregate active attention items from PTY sessions, Web tabs, and Watch events.
    pub fn aggregate(
        &self,
        pty_sessions: &[Value],
        web_tabs: &[Value],
        watch_events: &[Value],
    ) -> Value {
        let dismissed = self
            .dismissed_ids
            .lock()
            .map(|s| s.clone())
            .unwrap_or_default();

        let mut items: Vec<Value> = Vec::new();

        // 1. Persistent PTY / AI Agent blocked items (across all nodes!)
        for p in pty_sessions {
            let need = p
                .get("attention")
                .and_then(|a| a.get("need_human"))
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            if !need {
                continue;
            }
            let node = str_field(p, "node", "local");
            let pid_id = str_field(p, "pty_id", "");
            let item_id = format!("pty:{node}:{pid_id}");
            if dismissed.contains(&item_id) {
                continue;
            }
            let att = p.get("attention").cloned().unwrap_or(Value::Null);
            let kind = str_field(&att, "kind", "approval");
            let summary = str_field(&att, "summary", "终端任务等待人工确认");
            let label = str_field(p, "label", &pid_id);
            let oauth_url = p.get("oauth_url").cloned().unwrap_or(Value::Null);
            let actions = match kind.as_str() {
                "approval" => json!(["approve_yes", "approve_no", "focus", "dismiss"]),
                "capacity" => json!(["continue", "focus", "dismiss"]),
                "oauth" => json!(["open_oauth", "focus", "dismiss"]),
                _ => json!(["focus", "dismiss"]),
            };
            items.push(json!({
                "item_id": item_id,
                "surface": "pty",
                "node": node,
                "target_id": pid_id,
                "severity": "blocked",
                "kind": kind,
                "title": format!("[{node}] {label}"),
                "summary": summary,
                "oauth_url": oauth_url,
                "updated_at": p.get("last_active_at").and_then(|v| v.as_f64()).unwrap_or(0.0),
                "actions": actions,
            }));
        }

        // 2. Web tabs waiting on human login / 2FA / CAPTCHA
        for t in web_tabs {
            let need = t
                .get("need_human")
                .and_then(|v| v.as_bool())
                .or_else(|| t.get("need_human").and_then(|v| v.as_i64()).map(|n| n != 0))
                .unwrap_or(false);
            if !need {
                continue;
            }
            let tid = str_field(t, "tab_id", "");
            let sid = str_field(t, "session_id", "default");
            let item_id = format!("web:{sid}:{tid}");
            if dismissed.contains(&item_id) {
                continue;
            }
            let kind = str_field(t, "act_kind", "auth");
            let msg = {
                let m = str_field(t, "act_msg", "");
                if m.is_empty() {
                    "网页等待登录或扫码确认".into()
                } else {
                    m
                }
            };
            let title = {
                let ttl = str_field(t, "title", "");
                if ttl.is_empty() {
                    str_field(t, "url", &tid)
                } else {
                    ttl
                }
            };
            items.push(json!({
                "item_id": item_id,
                "surface": "web",
                "node": if sid.starts_with("remote:") {
                    sid.trim_start_matches("remote:").to_string()
                } else {
                    "local".to_string()
                },
                "session_id": sid,
                "target_id": tid,
                "url": str_field(t, "url", ""),
                "severity": "blocked",
                "kind": kind,
                "title": title,
                "summary": msg,
                "updated_at": t.get("updated_at").and_then(|v| v.as_f64()).unwrap_or(0.0),
                "actions": ["focus", "resolve", "dismiss"],
            }));
        }

        // 3. Recent un-dismissed Page Watcher alerts
        for ev in watch_events.iter().take(10) {
            let eid = ev
                .get("event_id")
                .or_else(|| ev.get("id"))
                .and_then(|v| v.as_i64())
                .unwrap_or(0);
            let wid = str_field(ev, "watch_id", "");
            let item_id = format!("watch:{wid}:{eid}");
            if eid <= 0 || dismissed.contains(&item_id) {
                continue;
            }
            let new_txt = str_field(ev, "new_text", "");
            items.push(json!({
                "item_id": item_id,
                "surface": "watch",
                "node": "local",
                "target_id": wid,
                "url": str_field(ev, "url", ""),
                "severity": "alert",
                "kind": "watch_hit",
                "title": format!("页面变化提醒 ({wid})"),
                "summary": new_txt,
                "updated_at": ev.get("fired_at").and_then(|v| v.as_f64()).unwrap_or(0.0),
                "actions": ["open_url", "dismiss"],
            }));
        }

        items.sort_by(|a, b| {
            let ba = a["severity"].as_str() == Some("blocked");
            let bb = b["severity"].as_str() == Some("blocked");
            bb.cmp(&ba).then_with(|| {
                let ta = a["updated_at"].as_f64().unwrap_or(0.0);
                let tb = b["updated_at"].as_f64().unwrap_or(0.0);
                tb.partial_cmp(&ta).unwrap_or(std::cmp::Ordering::Equal)
            })
        });

        let blocked_count = items
            .iter()
            .filter(|i| i["severity"].as_str() == Some("blocked"))
            .count();

        json!({
            "ok": true,
            "count": items.len(),
            "blocked_count": blocked_count,
            "items": items,
        })
    }
}
