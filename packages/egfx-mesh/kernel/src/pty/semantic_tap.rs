//! Zero-backtracking Semantic Terminal Tap for CLI <-> Browser & AI Agent awareness.
//!
//! Passively inspects visible terminal tail lines and OSC events to detect:
//!   1. OAuth / SSO interactive login URLs (+ optional `127.0.0.1:<port>` callback)
//!   2. Newly announced dev-server ports (`http://localhost:5173`, etc.)
//!   3. AI Agent (`claude` / `codex` / `pi`) human-approval & capacity-stall states

use crate::pty::vt_grid::OscEvent;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentAttention {
    pub state: String,   // "running" | "blocked" | "idle"
    pub kind: String,    // "approval" | "capacity" | "oauth" | ""
    pub summary: String, // short human-facing reason
    pub need_human: bool,
}

impl Default for AgentAttention {
    fn default() -> Self {
        Self {
            state: "idle".into(),
            kind: String::new(),
            summary: String::new(),
            need_human: false,
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct TapFindings {
    pub attention: AgentAttention,
    pub oauth_url: Option<String>,
    pub oauth_callback_port: Option<u16>,
    pub detected_ports: Vec<u16>,
}

impl TapFindings {
    pub fn analyze(visible_lines: &[String], osc_events: &[OscEvent], is_agent: bool) -> Option<Self> {
        let mut out = TapFindings::default();
        let mut explicit_osc = false;

        // 1. Explicit `OSC 7501;state=blocked;kind=approval;msg=...`
        for ev in osc_events {
            if ev.code == 7501 {
                explicit_osc = true;
                let mut st = "running".to_string();
                let mut kd = String::new();
                let mut msg = String::new();
                for kv in ev.payload.split(';') {
                    if let Some((k, v)) = kv.split_once('=') {
                        match k.trim() {
                            "state" => st = v.trim().to_string(),
                            "kind" => kd = v.trim().to_string(),
                            "msg" | "message" => msg = v.trim().to_string(),
                            _ => {}
                        }
                    }
                }
                let need = st == "blocked";
                out.attention = AgentAttention {
                    state: st,
                    kind: kd,
                    summary: msg,
                    need_human: need,
                };
            }
        }

        // Collect last 8 non-empty lines from the visible terminal grid.
        let non_empty: Vec<&str> = visible_lines
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .rev()
            .take(8)
            .collect();

        for &line in &non_empty {
            // Scan URLs on this line
            for url in extract_urls_from_line(line) {
                if let Some(port) = extract_local_port(&url) {
                    if !out.detected_ports.contains(&port) {
                        out.detected_ports.push(port);
                    }
                }
                if out.oauth_url.is_none() && looks_like_oauth_url(&url, line) {
                    out.oauth_callback_port = extract_redirect_local_port(&url);
                    out.oauth_url = Some(url);
                }
            }
        }

        if !explicit_osc {
            if let Some(ref auth_u) = out.oauth_url {
                out.attention = AgentAttention {
                    state: "blocked".into(),
                    kind: "oauth".into(),
                    summary: format!("CLI 等待网页登录授权: {}", truncate_chars(auth_u, 56)),
                    need_human: true,
                };
            } else if let Some(&tail) = non_empty.first() {
                let tail_low = tail.to_ascii_lowercase();
                let recent_joined = non_empty
                    .iter()
                    .take(4)
                    .copied()
                    .collect::<Vec<_>>()
                    .join(" ");
                let recent_low = recent_joined.to_ascii_lowercase();

                if recent_low.contains("selected model is at capacity")
                    || recent_low.contains("rate limit exceeded")
                {
                    out.attention = AgentAttention {
                        state: "blocked".into(),
                        kind: "capacity".into(),
                        summary: "模型容量限流中断，等待继续或切换".into(),
                        need_human: true,
                    };
                } else if looks_like_approval_prompt(tail, &tail_low, is_agent) {
                    out.attention = AgentAttention {
                        state: "blocked".into(),
                        kind: "approval".into(),
                        summary: truncate_chars(tail, 68),
                        need_human: true,
                    };
                }
            }
        }

        if out.attention.need_human || out.oauth_url.is_some() || !out.detected_ports.is_empty() {
            Some(out)
        } else {
            None
        }
    }
}

fn looks_like_approval_prompt(line: &str, low: &str, is_agent: bool) -> bool {
    let yn_marker = low.contains("[y/n]")
        || low.contains("(y/n)")
        || low.contains("[y/n/a]")
        || low.contains("y/n?")
        || line.ends_with("? [Y/n]")
        || line.ends_with("? [y/N]");
    if yn_marker {
        return true;
    }
    if is_agent
        && (low.contains("do you want to proceed")
            || low.contains("allow this action")
            || low.contains("approve command")
            || low.contains("allow bash")
            || low.contains("run this command?"))
    {
        return true;
    }
    false
}

fn extract_urls_from_line(line: &str) -> Vec<String> {
    let mut out = Vec::new();
    for prefix in ["https://", "http://"] {
        let mut rest = line;
        while let Some(idx) = rest.find(prefix) {
            let sub = &rest[idx..];
            let end = sub
                .find(|c: char| {
                    c.is_whitespace() || matches!(c, '"' | '\'' | '>' | '<' | ')' | ']')
                })
                .unwrap_or(sub.len());
            let clean = sub[..end].trim_end_matches(['.', ',', ';']).to_string();
            if clean.len() > prefix.len() + 3 && !out.contains(&clean) {
                out.push(clean);
            }
            rest = &sub[end..];
        }
    }
    out
}

fn looks_like_oauth_url(url: &str, line: &str) -> bool {
    let u = url.to_ascii_lowercase();
    if u.starts_with("http://localhost") || u.starts_with("http://127.0.0.1") {
        // Local URL is only OAuth if it explicitly carries auth path
        return u.contains("/oauth") || u.contains("/auth") || u.contains("token=");
    }
    let has_auth_kw = u.contains("/oauth")
        || u.contains("/authorize")
        || u.contains("/login/device")
        || u.contains("client_id=")
        || u.contains("response_type=")
        || u.contains("user_code=")
        || u.contains("device_code")
        || u.contains("/sso/");
    if has_auth_kw {
        return true;
    }
    let l = line.to_ascii_lowercase();
    l.contains("open this url")
        || l.contains("visit ")
        || l.contains("authenticate")
        || l.contains("sign in")
        || l.contains("browser to login")
}

fn extract_local_port(url: &str) -> Option<u16> {
    let u = url.to_ascii_lowercase();
    for host in ["http://localhost:", "http://127.0.0.1:", "http://0.0.0.0:"] {
        if let Some(rest) = u.strip_prefix(host) {
            let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
            if let Ok(p) = digits.parse::<u16>() {
                if p >= 1024 {
                    return Some(p);
                }
            }
        }
    }
    None
}

fn extract_redirect_local_port(url: &str) -> Option<u16> {
    let dec = url
        .replace("%3A", ":")
        .replace("%3a", ":")
        .replace("%2F", "/")
        .replace("%2f", "/");
    for marker in ["127.0.0.1:", "localhost:"] {
        if let Some(idx) = dec.find(marker) {
            let after = &dec[idx + marker.len()..];
            let digits: String = after.chars().take_while(|c| c.is_ascii_digit()).collect();
            if let Ok(p) = digits.parse::<u16>() {
                if p > 0 {
                    return Some(p);
                }
            }
        }
    }
    None
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    let mut out = String::new();
    for (i, ch) in s.chars().enumerate() {
        if i >= max_chars {
            out.push('…');
            break;
        }
        out.push(ch);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_semantic_tap_oauth_port_and_agent_approval_detection() {
        let lines = vec![
            "Starting dev server on http://localhost:5173/".to_string(),
            "Please visit https://github.com/login/oauth/authorize?client_id=abc&redirect_uri=http%3A%2F%2F127.0.0.1%3A8912%2Fcb".to_string(),
        ];
        let found = TapFindings::analyze(&lines, &[], false).expect("should detect oauth + port");
        assert_eq!(found.detected_ports, vec![5173]);
        assert_eq!(found.oauth_callback_port, Some(8912));
        assert!(found.attention.need_human);
        assert_eq!(found.attention.kind, "oauth");

        let agent_lines = vec![
            "Running cargo test --workspace...".to_string(),
            "Allow bash command `rm -rf target/tmp`? [y/n]".to_string(),
        ];
        let found2 = TapFindings::analyze(&agent_lines, &[], true).expect("should detect approval");
        assert!(found2.attention.need_human);
        assert_eq!(found2.attention.kind, "approval");
    }
}
