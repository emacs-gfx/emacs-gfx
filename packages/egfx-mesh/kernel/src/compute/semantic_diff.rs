//! Noise-Masked Semantic DOM Watcher (`L3`):
//!   1. Intrinsic timestamp / relative-time noise masking,
//!   2. Two-cycle self-learning volatile token slot masking (`learned_noise_slots`),
//!   3. Multi-dimensional `SemanticAnchor` relocation surviving CSS/DOM refactors, and
//!   4. Persistent SQLite watcher registry + edge-triggered event log.

use crate::bridge::{DocOutSnapshot, SemanticAnchor, WebIoBus};
use crate::vault::{gen_id, now_sec, BrowserDb};
use crate::webhost::WebProcessKernel;
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::sync::Arc;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum WatchTrigger {
    /// Fire whenever non-masked semantic content changes.
    AnyChange,
    /// Fire on rising edge when `keyword` appears in non-masked text.
    Contains { keyword: String },
    /// Fire on rising edge when `keyword` disappears from non-masked text.
    NotContains { keyword: String },
    /// Fire on rising edge when primary business number satisfies `op` (`lt`|`lte`|`gt`|`gte`|`eq`).
    NumericThreshold { op: String, value: f64 },
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct WatchRuntimeState {
    pub baseline_tokens: Vec<String>,
    pub learned_noise_slots: BTreeSet<usize>,
    pub calibrated: bool,
    pub last_masked_sig: String,
    pub last_condition_met: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WatchCheckOutcome {
    pub watch_id: String,
    pub fired: bool,
    pub calibrating: bool,
    pub relocated: bool,
    pub raw_text: String,
    pub masked_sig: String,
    pub extracted_number: Option<f64>,
    pub reason: String,
}

/// Tokenize text after replacing intrinsic relative-time & clock-time noise with `<TIME>`.
pub fn mask_intrinsic_timestamps_and_tokenize(text: &str) -> Vec<String> {
    let normalized = replace_clock_and_relative_times(text);
    let mut tokens = Vec::new();
    let mut cur_ascii = String::new();
    let mut cur_num = String::new();

    let flush_num = |num: &mut String, out: &mut Vec<String>| {
        if !num.is_empty() {
            out.push(num.clone());
            num.clear();
        }
    };
    let flush_ascii = |asc: &mut String, out: &mut Vec<String>| {
        if !asc.is_empty() {
            out.push(asc.clone());
            asc.clear();
        }
    };

    let chars: Vec<char> = normalized.chars().collect();
    let mut i = 0usize;
    while i < chars.len() {
        // Preserve `<TIME>` placeholder atomically
        if chars[i..].starts_with(&['<', 'T', 'I', 'M', 'E', '>']) {
            flush_num(&mut cur_num, &mut tokens);
            flush_ascii(&mut cur_ascii, &mut tokens);
            tokens.push("<TIME>".to_string());
            i += 6;
            continue;
        }
        let c = chars[i];
        if c.is_ascii_digit()
            || ((c == '.' || c == ',' || c == '-')
                && !cur_num.is_empty()
                && chars.get(i + 1).is_some_and(|n| n.is_ascii_digit()))
            || (c == '-' && cur_num.is_empty() && chars.get(i + 1).is_some_and(|n| n.is_ascii_digit()))
        {
            flush_ascii(&mut cur_ascii, &mut tokens);
            if c != ',' {
                cur_num.push(c);
            }
        } else if c.is_ascii_alphabetic() || c == '_' {
            flush_num(&mut cur_num, &mut tokens);
            cur_ascii.push(c);
        } else if c.is_whitespace() {
            flush_num(&mut cur_num, &mut tokens);
            flush_ascii(&mut cur_ascii, &mut tokens);
        } else {
            flush_num(&mut cur_num, &mut tokens);
            flush_ascii(&mut cur_ascii, &mut tokens);
            tokens.push(c.to_string());
        }
        i += 1;
    }
    flush_num(&mut cur_num, &mut tokens);
    flush_ascii(&mut cur_ascii, &mut tokens);
    tokens
}

fn replace_clock_and_relative_times(input: &str) -> String {
    // 1. Replace `YYYY-MM-DD HH:MM(:SS)?` and `HH:MM:SS` / `HH:MM` clock strings.
    // 2. Replace relative phrases (`3 分钟前`, `15秒前`, `刚刚`, `5 mins ago`, `just now`, `2 hours ago`).
    let mut s = input
        .replace("刚刚更新", "<TIME>")
        .replace("刚刚", "<TIME>")
        .replace("just now", "<TIME>")
        .replace("Just now", "<TIME>");

    for unit in [
        "秒前",
        "分钟前",
        "小时前",
        "天前",
        "秒钟前",
        "secs ago",
        "sec ago",
        "seconds ago",
        "mins ago",
        "min ago",
        "minutes ago",
        "hours ago",
        "hour ago",
        "hr ago",
        "hrs ago",
    ] {
        while let Some(pos) = s.find(unit) {
            // Walk backward over whitespace and digits
            let prefix = &s[..pos];
            let trimmed = prefix.trim_end();
            let digit_start = trimmed
                .rfind(|c: char| !c.is_ascii_digit())
                .map(|idx| idx + trimmed[idx..].chars().next().unwrap().len_utf8())
                .unwrap_or(0);
            if digit_start < trimmed.len()
                && trimmed[digit_start..].chars().all(|c| c.is_ascii_digit())
            {
                let end = pos + unit.len();
                s.replace_range(digit_start..end, "<TIME>");
            } else {
                break;
            }
        }
    }

    // Mask `HH:MM(:SS)` and `YYYY-MM-DD` patterns token-safely.
    let mut out = String::with_capacity(s.len());
    let bytes = s.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        // YYYY-MM-DD
        if i + 10 <= bytes.len()
            && bytes[i..i + 4].iter().all(|b| b.is_ascii_digit())
            && (bytes[i + 4] == b'-' || bytes[i + 4] == b'/')
            && bytes[i + 5..i + 7].iter().all(|b| b.is_ascii_digit())
            && bytes[i + 7] == bytes[i + 4]
            && bytes[i + 8..i + 10].iter().all(|b| b.is_ascii_digit())
        {
            out.push_str("<TIME>");
            i += 10;
            continue;
        }
        // HH:MM(:SS)?
        if i + 5 <= bytes.len()
            && bytes[i..i + 2].iter().all(|b| b.is_ascii_digit())
            && bytes[i + 2] == b':'
            && bytes[i + 3..i + 5].iter().all(|b| b.is_ascii_digit())
        {
            out.push_str("<TIME>");
            if i + 8 <= bytes.len()
                && bytes[i + 5] == b':'
                && bytes[i + 6..i + 8].iter().all(|b| b.is_ascii_digit())
            {
                i += 8;
            } else {
                i += 5;
            }
            continue;
        }
        let ch = s[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

pub fn apply_noise_mask(tokens: &[String], learned_slots: &BTreeSet<usize>) -> (String, Vec<f64>) {
    let mut masked = Vec::with_capacity(tokens.len());
    let mut numbers = Vec::new();
    for (idx, tok) in tokens.iter().enumerate() {
        if tok == "<TIME>" || learned_slots.contains(&idx) {
            masked.push("<NOISE>".to_string());
        } else {
            if let Ok(n) = tok.parse::<f64>() {
                numbers.push(n);
            }
            masked.push(tok.clone());
        }
    }
    (masked.join(" "), numbers)
}

/// Evaluate one tick of the 2-cycle self-learning semantic diff state machine.
pub fn evaluate_semantic_tick(
    state: &mut WatchRuntimeState,
    trigger: &WatchTrigger,
    raw_text: &str,
    enable_two_cycle_calibration: bool,
) -> (bool, bool, String, Option<f64>, String) {
    let tokens = mask_intrinsic_timestamps_and_tokenize(raw_text);

    // Tick 0: Establish initial baseline
    if state.baseline_tokens.is_empty() {
        state.baseline_tokens = tokens.clone();
        state.calibrated = !enable_two_cycle_calibration;
        let (sig, nums) = apply_noise_mask(&tokens, &state.learned_noise_slots);
        state.last_masked_sig = sig.clone();
        state.last_condition_met = check_condition(trigger, &sig, &nums, &sig);
        return (
            false,
            enable_two_cycle_calibration,
            sig,
            nums.first().copied(),
            "baseline_captured".into(),
        );
    }

    // Tick 1 (when 2-cycle calibration is enabled): learn volatile slot indices
    // where numeric/ephemeral tokens drifted while structural length & surrounding context held!
    if !state.calibrated {
        if tokens.len() == state.baseline_tokens.len() {
            for (idx, (a, b)) in state.baseline_tokens.iter().zip(tokens.iter()).enumerate() {
                if a != b {
                    state.learned_noise_slots.insert(idx);
                }
            }
        }
        state.calibrated = true;
        let (sig, nums) = apply_noise_mask(&tokens, &state.learned_noise_slots);
        state.last_masked_sig = sig.clone();
        state.last_condition_met = check_condition(trigger, &sig, &nums, &sig);
        return (
            false,
            false,
            sig,
            nums.first().copied(),
            "calibration_completed".into(),
        );
    }

    // Tick >= 2 (or Tick >= 1 when `enable_two_cycle_calibration == false`): active guarding!
    let effective_slots = if tokens.len() == state.baseline_tokens.len() {
        &state.learned_noise_slots
    } else {
        &BTreeSet::new()
    };
    let (sig, nums) = apply_noise_mask(&tokens, effective_slots);
    let prev_sig = state.last_masked_sig.clone();

    let (fired, reason) = match trigger {
        WatchTrigger::AnyChange => {
            let changed = sig != prev_sig;
            (
                changed,
                if changed {
                    "semantic_content_changed".into()
                } else {
                    "unchanged".into()
                },
            )
        }
        _ => {
            let met = check_condition(trigger, &sig, &nums, &prev_sig);
            let rising_edge = met && !state.last_condition_met;
            state.last_condition_met = met;
            (
                rising_edge,
                if rising_edge {
                    "trigger_condition_crossed".into()
                } else {
                    "unchanged".into()
                },
            )
        }
    };

    state.last_masked_sig = sig.clone();
    (fired, false, sig, nums.first().copied(), reason)
}

fn check_condition(
    trigger: &WatchTrigger,
    masked_sig: &str,
    numbers: &[f64],
    prev_sig: &str,
) -> bool {
    match trigger {
        WatchTrigger::AnyChange => masked_sig != prev_sig,
        WatchTrigger::Contains { keyword } => {
            masked_sig.to_lowercase().contains(&keyword.to_lowercase())
        }
        WatchTrigger::NotContains { keyword } => {
            !masked_sig.to_lowercase().contains(&keyword.to_lowercase())
        }
        WatchTrigger::NumericThreshold { op, value } => {
            let Some(&n) = numbers.first() else {
                return false;
            };
            match op.as_str() {
                "lt" | "<" => n < *value,
                "lte" | "<=" => n <= *value,
                "gt" | ">" => n > *value,
                "gte" | ">=" => n >= *value,
                "eq" | "==" | "=" => (n - *value).abs() < 1e-6,
                _ => false,
            }
        }
    }
}

/// Persistent `L3` Semantic Watcher manager & periodic evaluator.
#[derive(Clone)]
pub struct SemanticWatchEngine {
    db: BrowserDb,
}

impl SemanticWatchEngine {
    pub fn new(db: BrowserDb) -> rusqlite::Result<Self> {
        db.with_conn(|conn| {
            conn.execute_batch(
                "CREATE TABLE IF NOT EXISTS web_watchers (
                   watch_id TEXT PRIMARY KEY,
                   session_id TEXT NOT NULL DEFAULT 'default',
                   name TEXT NOT NULL,
                   url TEXT NOT NULL,
                   anchor_json TEXT NOT NULL,
                   trigger_json TEXT NOT NULL,
                   interval_sec REAL NOT NULL DEFAULT 60.0,
                   calibrate_two_cycle INTEGER NOT NULL DEFAULT 1,
                   on_fire_cmd TEXT NOT NULL DEFAULT '',
                   state_json TEXT NOT NULL DEFAULT '{}',
                   last_text TEXT NOT NULL DEFAULT '',
                   last_checked_at REAL NOT NULL DEFAULT 0.0,
                   last_fired_at REAL NOT NULL DEFAULT 0.0,
                   fire_count INTEGER NOT NULL DEFAULT 0,
                   enabled INTEGER NOT NULL DEFAULT 1,
                   created_at REAL NOT NULL
                 );
                 CREATE TABLE IF NOT EXISTS web_watch_events (
                   event_id INTEGER PRIMARY KEY AUTOINCREMENT,
                   watch_id TEXT NOT NULL,
                   fired_at REAL NOT NULL,
                   prev_sig TEXT NOT NULL,
                   new_text TEXT NOT NULL,
                   reason TEXT NOT NULL
                 );",
            )?;
            Ok(())
        })?;
        Ok(Self { db })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn add_watcher(
        &self,
        session_id: &str,
        name: &str,
        url: &str,
        anchor: &SemanticAnchor,
        trigger: &WatchTrigger,
        interval_sec: f64,
        calibrate_two_cycle: bool,
        on_fire_cmd: &str,
        initial_text: Option<&str>,
    ) -> rusqlite::Result<Value> {
        let wid = gen_id("watch");
        let now = now_sec();
        let mut st = WatchRuntimeState::default();
        let init_txt = initial_text.unwrap_or("").trim();
        if !init_txt.is_empty() {
            let _ = evaluate_semantic_tick(&mut st, trigger, init_txt, calibrate_two_cycle);
        }

        let anchor_json = serde_json::to_string(anchor).unwrap_or_else(|_| "{}".into());
        let trigger_json =
            serde_json::to_string(trigger).unwrap_or_else(|_| r#"{"kind":"any_change"}"#.into());
        let state_json = serde_json::to_string(&st).unwrap_or_else(|_| "{}".into());
        let eff_interval = interval_sec.max(5.0);

        self.db.with_conn(|conn| {
            conn.execute(
                "INSERT INTO web_watchers
                   (watch_id, session_id, name, url, anchor_json, trigger_json, interval_sec,
                    calibrate_two_cycle, on_fire_cmd, state_json, last_text, last_checked_at,
                    last_fired_at, fire_count, enabled, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, 0.0, 0, 1, ?13)",
                params![
                    wid,
                    session_id,
                    if name.trim().is_empty() { url } else { name.trim() },
                    url,
                    anchor_json,
                    trigger_json,
                    eff_interval,
                    if calibrate_two_cycle { 1 } else { 0 },
                    on_fire_cmd,
                    state_json,
                    init_txt,
                    if init_txt.is_empty() { 0.0 } else { now },
                    now,
                ],
            )?;
            Ok(())
        })?;
        Ok(self.get_watcher(&wid)?.unwrap_or_else(|| json!({"watch_id": wid})))
    }

    pub fn list_watchers(&self, session_id: Option<&str>) -> rusqlite::Result<Vec<Value>> {
        self.db.with_conn(|conn| {
            let sql = if session_id.is_some() {
                "SELECT watch_id, session_id, name, url, anchor_json, trigger_json, interval_sec,
                        calibrate_two_cycle, on_fire_cmd, last_text, last_checked_at, last_fired_at,
                        fire_count, enabled, created_at, state_json
                 FROM web_watchers WHERE session_id = ?1 ORDER BY created_at DESC"
            } else {
                "SELECT watch_id, session_id, name, url, anchor_json, trigger_json, interval_sec,
                        calibrate_two_cycle, on_fire_cmd, last_text, last_checked_at, last_fired_at,
                        fire_count, enabled, created_at, state_json
                 FROM web_watchers ORDER BY created_at DESC"
            };
            let mut st = conn.prepare(sql)?;
            let map_fn = |r: &rusqlite::Row<'_>| {
                let st_raw: String = r.get(15).unwrap_or_default();
                let st_obj: WatchRuntimeState = serde_json::from_str(&st_raw).unwrap_or_default();
                Ok(json!({
                    "watch_id": r.get::<_, String>(0)?,
                    "session_id": r.get::<_, String>(1)?,
                    "name": r.get::<_, String>(2)?,
                    "url": r.get::<_, String>(3)?,
                    "anchor": serde_json::from_str::<Value>(&r.get::<_, String>(4)?).unwrap_or(Value::Null),
                    "trigger": serde_json::from_str::<Value>(&r.get::<_, String>(5)?).unwrap_or(Value::Null),
                    "interval_sec": r.get::<_, f64>(6)?,
                    "calibrate_two_cycle": r.get::<_, i64>(7)? != 0,
                    "on_fire_cmd": r.get::<_, String>(8)?,
                    "last_text": r.get::<_, String>(9)?,
                    "last_checked_at": r.get::<_, f64>(10)?,
                    "last_fired_at": r.get::<_, f64>(11)?,
                    "fire_count": r.get::<_, i64>(12)?,
                    "enabled": r.get::<_, i64>(13)? != 0,
                    "created_at": r.get::<_, f64>(14)?,
                    "baseline_masked": st_obj.last_masked_sig,
                    "learned_noise_slots": st_obj.learned_noise_slots,
                }))
            };
            let rows = if let Some(sid) = session_id {
                st.query_map(params![sid], map_fn)?
                    .collect::<rusqlite::Result<Vec<_>>>()?
            } else {
                st.query_map([], map_fn)?
                    .collect::<rusqlite::Result<Vec<_>>>()?
            };
            Ok(rows)
        })
    }

    pub fn get_watcher(&self, watch_id: &str) -> rusqlite::Result<Option<Value>> {
        let all = self.list_watchers(None)?;
        Ok(all.into_iter().find(|w| {
            w.get("watch_id")
                .and_then(|v| v.as_str())
                .is_some_and(|id| id == watch_id || id.ends_with(watch_id))
        }))
    }

    pub fn remove_watcher(&self, watch_id: &str) -> rusqlite::Result<bool> {
        let Some(found) = self.get_watcher(watch_id)? else {
            return Ok(false);
        };
        let exact_id = found
            .get("watch_id")
            .and_then(|v| v.as_str())
            .unwrap_or(watch_id);
        self.db.with_conn(|conn| {
            let n = conn.execute(
                "DELETE FROM web_watchers WHERE watch_id = ?1",
                params![exact_id],
            )?;
            let _ = conn.execute(
                "DELETE FROM web_watch_events WHERE watch_id = ?1",
                params![exact_id],
            );
            Ok(n > 0)
        })
    }

    pub fn list_events(&self, watch_id: Option<&str>, limit: usize) -> rusqlite::Result<Vec<Value>> {
        let cap = limit.clamp(1, 200) as i64;
        self.db.with_conn(|conn| {
            if let Some(wid) = watch_id {
                let mut st = conn.prepare(
                    "SELECT event_id, watch_id, fired_at, prev_sig, new_text, reason
                     FROM web_watch_events WHERE watch_id = ?1 ORDER BY fired_at DESC LIMIT ?2",
                )?;
                let rows = st.query_map(params![wid, cap], |r| {
                    Ok(json!({
                        "event_id": r.get::<_, i64>(0)?,
                        "watch_id": r.get::<_, String>(1)?,
                        "fired_at": r.get::<_, f64>(2)?,
                        "prev_sig": r.get::<_, String>(3)?,
                        "new_text": r.get::<_, String>(4)?,
                        "reason": r.get::<_, String>(5)?,
                    }))
                })?;
                rows.collect()
            } else {
                let mut st = conn.prepare(
                    "SELECT event_id, watch_id, fired_at, prev_sig, new_text, reason
                     FROM web_watch_events ORDER BY fired_at DESC LIMIT ?1",
                )?;
                let rows = st.query_map(params![cap], |r| {
                    Ok(json!({
                        "event_id": r.get::<_, i64>(0)?,
                        "watch_id": r.get::<_, String>(1)?,
                        "fired_at": r.get::<_, f64>(2)?,
                        "prev_sig": r.get::<_, String>(3)?,
                        "new_text": r.get::<_, String>(4)?,
                        "reason": r.get::<_, String>(5)?,
                    }))
                })?;
                rows.collect()
            }
        })
    }

    pub fn evaluate_region_extraction(
        &self,
        watch_id: &str,
        extracted_text: &str,
        extracted_anchor: Option<SemanticAnchor>,
    ) -> Result<WatchCheckOutcome, String> {
        let row: Option<(String, String, String, i64, String, String, i64)> = self
            .db
            .with_conn(|conn| {
                conn.query_row(
                    "SELECT watch_id, anchor_json, trigger_json, calibrate_two_cycle, on_fire_cmd, state_json, fire_count
                     FROM web_watchers WHERE watch_id = ?1",
                    params![watch_id],
                    |r| {
                        Ok((
                            r.get(0)?,
                            r.get(1)?,
                            r.get(2)?,
                            r.get(3)?,
                            r.get(4)?,
                            r.get(5)?,
                            r.get(6)?,
                        ))
                    },
                )
                .optional()
            })
            .map_err(|e| e.to_string())?;

        let Some((wid, anc_str, trig_str, cal_i, on_fire_cmd, st_str, prev_fires)) = row else {
            return Err(format!("未找到监控项: {watch_id}"));
        };
        let stored_anchor: SemanticAnchor = serde_json::from_str(&anc_str).unwrap_or_default();
        let trigger: WatchTrigger =
            serde_json::from_str(&trig_str).unwrap_or(WatchTrigger::AnyChange);
        let mut state: WatchRuntimeState = serde_json::from_str(&st_str).unwrap_or_default();

        let new_anchor = extracted_anchor.unwrap_or_else(|| stored_anchor.clone());
        let relocated = new_anchor != stored_anchor;
        let target_text = extracted_text.trim().to_string();

        let prev_sig = state.last_masked_sig.clone();
        let (fired, calibrating, masked_sig, num, reason) =
            evaluate_semantic_tick(&mut state, &trigger, &target_text, cal_i != 0);

        let now = now_sec();
        let new_anc_json = serde_json::to_string(&new_anchor).unwrap_or(anc_str);
        let new_st_json = serde_json::to_string(&state).unwrap_or(st_str);
        let next_fires = if fired { prev_fires + 1 } else { prev_fires };

        self.db
            .with_conn(|conn| {
                conn.execute(
                    "UPDATE web_watchers
                     SET anchor_json = ?1, state_json = ?2, last_text = ?3, last_checked_at = ?4,
                         last_fired_at = CASE WHEN ?5 != 0 THEN ?4 ELSE last_fired_at END,
                         fire_count = ?6
                     WHERE watch_id = ?7",
                    params![
                        new_anc_json,
                        new_st_json,
                        target_text,
                        now,
                        if fired { 1 } else { 0 },
                        next_fires,
                        wid,
                    ],
                )?;
                if fired {
                    conn.execute(
                        "INSERT INTO web_watch_events (watch_id, fired_at, prev_sig, new_text, reason)
                         VALUES (?1, ?2, ?3, ?4, ?5)",
                        params![wid, now, prev_sig, target_text, reason],
                    )?;
                }
                Ok(())
            })
            .map_err(|e| e.to_string())?;

        if fired && !on_fire_cmd.trim().is_empty() {
            let cmd_str = on_fire_cmd.trim().to_string();
            let txt_cp = target_text.clone();
            let wid_cp = wid.clone();
            tokio::spawn(async move {
                let _ = tokio::process::Command::new("/bin/sh")
                    .arg("-c")
                    .arg(&cmd_str)
                    .env("EGFX_WATCH_ID", wid_cp)
                    .env("EGFX_WATCH_TEXT", txt_cp)
                    .stdin(std::process::Stdio::null())
                    .stdout(std::process::Stdio::null())
                    .stderr(std::process::Stdio::null())
                    .spawn();
            });
        }

        Ok(WatchCheckOutcome {
            watch_id: wid,
            fired,
            calibrating,
            relocated,
            raw_text: target_text,
            masked_sig,
            extracted_number: num,
            reason,
        })
    }

    /// Evaluate a stored watcher against a freshly pulled `DocOutSnapshot` (relocating the
    /// target `SemanticAnchor` automatically if the site refactored its CSS classes).
    pub fn evaluate_against_snapshot(
        &self,
        watch_id: &str,
        snap: &DocOutSnapshot,
    ) -> Result<WatchCheckOutcome, String> {
        let row: Option<(String, String, String, i64, String, String, i64)> = self
            .db
            .with_conn(|conn| {
                conn.query_row(
                    "SELECT watch_id, anchor_json, trigger_json, calibrate_two_cycle, on_fire_cmd, state_json, fire_count
                     FROM web_watchers WHERE watch_id = ?1",
                    params![watch_id],
                    |r| {
                        Ok((
                            r.get(0)?,
                            r.get(1)?,
                            r.get(2)?,
                            r.get(3)?,
                            r.get(4)?,
                            r.get(5)?,
                            r.get(6)?,
                        ))
                    },
                )
                .optional()
            })
            .map_err(|e| e.to_string())?;

        let Some((wid, anc_str, trig_str, cal_i, on_fire_cmd, st_str, prev_fires)) = row else {
            return Err(format!("未找到监控项: {watch_id}"));
        };

        let stored_anchor: SemanticAnchor = serde_json::from_str(&anc_str).unwrap_or_default();
        let trigger: WatchTrigger =
            serde_json::from_str(&trig_str).unwrap_or(WatchTrigger::AnyChange);
        let mut state: WatchRuntimeState = serde_json::from_str(&st_str).unwrap_or_default();

        // Multi-anchor block match across `snap.blocks`
        let mut best_blk = None;
        let mut best_sim = 0.0f64;
        for blk in &snap.blocks {
            let sim = stored_anchor.similarity(&blk.anchor);
            if sim > best_sim {
                best_sim = sim;
                best_blk = Some(blk);
            }
        }
        let (target_text, new_anchor, relocated) = match best_blk {
            Some(blk) if best_sim >= 0.45 => {
                let reloc = blk.anchor != stored_anchor;
                (blk.text.clone(), blk.anchor.clone(), reloc)
            }
            _ => (snap.markdown.chars().take(1200).collect(), stored_anchor, false),
        };

        let prev_sig = state.last_masked_sig.clone();
        let (fired, calibrating, masked_sig, num, reason) =
            evaluate_semantic_tick(&mut state, &trigger, &target_text, cal_i != 0);

        let now = now_sec();
        let new_anc_json = serde_json::to_string(&new_anchor).unwrap_or(anc_str);
        let new_st_json = serde_json::to_string(&state).unwrap_or(st_str);
        let next_fires = if fired { prev_fires + 1 } else { prev_fires };

        self.db
            .with_conn(|conn| {
                conn.execute(
                    "UPDATE web_watchers
                     SET anchor_json = ?1, state_json = ?2, last_text = ?3, last_checked_at = ?4,
                         last_fired_at = CASE WHEN ?5 != 0 THEN ?4 ELSE last_fired_at END,
                         fire_count = ?6
                     WHERE watch_id = ?7",
                    params![
                        new_anc_json,
                        new_st_json,
                        target_text,
                        now,
                        if fired { 1 } else { 0 },
                        next_fires,
                        wid,
                    ],
                )?;
                if fired {
                    conn.execute(
                        "INSERT INTO web_watch_events (watch_id, fired_at, prev_sig, new_text, reason)
                         VALUES (?1, ?2, ?3, ?4, ?5)",
                        params![wid, now, prev_sig, target_text, reason],
                    )?;
                }
                Ok(())
            })
            .map_err(|e| e.to_string())?;

        if fired && !on_fire_cmd.trim().is_empty() {
            let cmd_str = on_fire_cmd.trim().to_string();
            let txt_cp = target_text.clone();
            let wid_cp = wid.clone();
            tokio::spawn(async move {
                let _ = tokio::process::Command::new("/bin/sh")
                    .arg("-c")
                    .arg(&cmd_str)
                    .env("EGFX_WATCH_ID", wid_cp)
                    .env("EGFX_WATCH_TEXT", txt_cp)
                    .status()
                    .await;
            });
        }

        Ok(WatchCheckOutcome {
            watch_id: wid,
            fired,
            calibrating,
            relocated,
            raw_text: target_text,
            masked_sig,
            extracted_number: num,
            reason,
        })
    }

    /// Execute a live headless check of `watch_id` via `L1 WebProcessKernel` + `L2 WebIoBus`!
    pub async fn poll_watcher_live(
        &self,
        watch_id: &str,
        kernel: &Arc<WebProcessKernel>,
        io_bus: &Arc<WebIoBus>,
    ) -> Result<WatchCheckOutcome, String> {
        let watcher = self
            .get_watcher(watch_id)
            .map_err(|e| e.to_string())?
            .ok_or_else(|| format!("未找到监控项: {watch_id}"))?;
        let exact_id = watcher
            .get("watch_id")
            .and_then(|v| v.as_str())
            .unwrap_or(watch_id)
            .to_string();
        let sid = watcher
            .get("session_id")
            .and_then(|v| v.as_str())
            .unwrap_or("default")
            .to_string();
        let url = watcher
            .get("url")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();

        // Reuse an already-open ServerLive tab on the same URL, or spin up an ephemeral headless worker tab!
        let temp_tid = format!("watch_probe_{exact_id}");
        let worker_store = kernel.profile_dir.join("worker-store");
        kernel
            .host
            .spawn_hydrated_tab(
                &self.db,
                &sid,
                &temp_tid,
                &url,
                "headless",
                &worker_store,
                None,
                None,
                1.0,
                true,
                None,
            )
            .await?;

        // Give SPA/DOM up to 900 ms to settle once readyState === 'complete'.
        for _ in 0..40 {
            tokio::time::sleep(std::time::Duration::from_millis(60)).await;
            if let Ok(r) = kernel
                .host
                .call(
                    "eval_js",
                    json!({
                        "tab_id": temp_tid,
                        "script": "(location.href !== 'about:blank' && document.readyState === 'complete') ? '1' : '0'"
                    }),
                    3.0,
                )
                .await
            {
                if r.get("value").and_then(|v| v.as_str()) == Some("1") {
                    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                    break;
                }
            }
        }

        let stored_anchor_val = watcher.get("anchor").cloned().unwrap_or_else(|| json!({}));
        let has_specific_anchor = stored_anchor_val
            .get("css_hint")
            .and_then(|v| v.as_str())
            .is_some_and(|s| !s.is_empty() && s != "main, article, body" && s != "body")
            || stored_anchor_val
                .get("key_label")
                .and_then(|v| v.as_str())
                .is_some_and(|s| !s.is_empty());

        if has_specific_anchor {
            let act_expr = format!(
                "window.__egfxIoBus.actIn({{\"kind\":\"extract_region\",\"target\":{}}})",
                serde_json::to_string(&stored_anchor_val).unwrap_or_else(|_| "{}".into())
            );
            if let Ok(reg) = io_bus
                .eval_bus_on_host(&kernel.host, &temp_tid, &act_expr, false, 10.0)
                .await
            {
                if reg.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                    if let Some(txt) = reg.get("text").and_then(|v| v.as_str()) {
                        let ext_anc = reg
                            .get("anchor")
                            .cloned()
                            .and_then(|a| serde_json::from_value::<SemanticAnchor>(a).ok());
                        let _ = kernel.host.flush_tab_to_vault(&self.db, &temp_tid).await;
                        let _ = kernel.host.destroy_tab(&temp_tid).await;
                        return self.evaluate_region_extraction(&exact_id, txt, ext_anc);
                    }
                }
            }
        }

        let raw_doc = io_bus
            .eval_bus_on_host(
                &kernel.host,
                &temp_tid,
                "window.__egfxIoBus.docOut({\"maxBlocks\":160})",
                true,
                12.0,
            )
            .await;
        let _ = kernel.host.flush_tab_to_vault(&self.db, &temp_tid).await;
        let _ = kernel.host.destroy_tab(&temp_tid).await;

        let snap = WebIoBus::enrich_doc_out_payload(raw_doc?)?;
        if snap.gate.blocked {
            return Err(format!(
                "监控页触发登录或验证门禁 ({}): {}",
                snap.gate.kind, snap.gate.message
            ));
        }
        self.evaluate_against_snapshot(&exact_id, &snap)
    }

    pub fn due_watcher_ids(&self) -> Vec<String> {
        let now = now_sec();
        self.db
            .with_conn(|conn| {
                let mut st = conn.prepare(
                    "SELECT watch_id FROM web_watchers
                     WHERE enabled = 1 AND (?1 - last_checked_at) >= interval_sec
                     ORDER BY last_checked_at ASC LIMIT 4",
                )?;
                let rows = st.query_map(params![now], |r| r.get(0))?;
                rows.collect::<rusqlite::Result<Vec<String>>>()
            })
            .unwrap_or_default()
    }
}
