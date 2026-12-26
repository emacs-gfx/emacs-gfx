//! Temporal Web Memory (`L3`): SQLite FTS5 (`trigram` CJK + Latin BM25) full-text
//! search engine + 64-bit Block Merkle & SimHash temporal revision diffing.

use crate::bridge::{simhash_hamming_distance, DocOutSnapshot, SemanticBlock};
use crate::vault::{extract_url_parts, now_sec, BrowserDb};
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;

const SENSITIVE_HOST_KEYWORDS: &[&str] = &[
    "1password.",
    "bitwarden.",
    "vaultwarden",
    "lastpass.",
    "alipay.",
    "paypal.",
    "chase.com",
    "icbc.com",
    "cmbchina.com",
    "ccb.com",
    "abchina.com",
    "boc.cn",
];

const TRACKING_QUERY_KEYS: &[&str] = &[
    "utm_source",
    "utm_medium",
    "utm_campaign",
    "utm_term",
    "utm_content",
    "spm",
    "fbclid",
    "gclid",
    "vd_source",
];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemoryIngestResult {
    pub ingested: bool,
    pub status: String, // "skipped_sensitive" | "skipped_empty" | "unchanged" | "created" | "new_revision"
    pub doc_id: i64,
    pub revision_count: usize,
    pub root_merkle_hash: String,
}

#[derive(Clone)]
pub struct TemporalMemoryStore {
    db: BrowserDb,
}

impl TemporalMemoryStore {
    pub fn new(db: BrowserDb) -> rusqlite::Result<Self> {
        db.with_conn(|conn| {
            conn.execute_batch(
                "CREATE TABLE IF NOT EXISTS web_memory_docs (
                   doc_id INTEGER PRIMARY KEY AUTOINCREMENT,
                   session_id TEXT NOT NULL DEFAULT 'default',
                   url TEXT NOT NULL,
                   norm_url TEXT NOT NULL,
                   origin TEXT NOT NULL DEFAULT '',
                   title TEXT NOT NULL DEFAULT '',
                   markdown TEXT NOT NULL DEFAULT '',
                   blocks_json TEXT NOT NULL DEFAULT '[]',
                   root_merkle TEXT NOT NULL DEFAULT '',
                   doc_simhash TEXT NOT NULL DEFAULT '',
                   captured_at REAL NOT NULL
                 );
                 CREATE INDEX IF NOT EXISTS idx_web_memory_norm_url
                   ON web_memory_docs(norm_url, captured_at DESC);

                 CREATE VIRTUAL TABLE IF NOT EXISTS web_memory_fts USING fts5(
                   title,
                   markdown,
                   url,
                   content='web_memory_docs',
                   content_rowid='doc_id',
                   tokenize='trigram'
                 );",
            )?;
            Ok(())
        })?;
        Ok(Self { db })
    }

    pub fn stats(&self) -> rusqlite::Result<(i64, i64)> {
        self.db.with_conn(|conn| {
            conn.query_row(
                "SELECT COUNT(*), COUNT(DISTINCT norm_url) FROM web_memory_docs",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
        })
    }

    pub fn is_sensitive_or_excluded_url(url: &str) -> bool {
        let low = url.trim().to_ascii_lowercase();
        if !low.starts_with("http://") && !low.starts_with("https://") {
            return true;
        }
        let Some(parts) = extract_url_parts(&low) else {
            return true;
        };
        if SENSITIVE_HOST_KEYWORDS
            .iter()
            .any(|kw| parts.host.contains(kw))
        {
            return true;
        }
        let p = parts.path.as_str();
        matches!(
            p,
            "/login" | "/signin" | "/sign-in" | "/auth" | "/oauth" | "/sso" | "/password"
        ) || p.contains("/oauth/")
            || p.contains("/signin/")
    }

    pub fn normalize_memory_url(url: &str) -> String {
        let trimmed = url.trim();
        let without_hash = trimmed.split('#').next().unwrap_or(trimmed);
        let Some((base, query)) = without_hash.split_once('?') else {
            return without_hash.trim_end_matches('/').to_string();
        };
        let kept: Vec<&str> = query
            .split('&')
            .filter(|pair| {
                let k = pair.split('=').next().unwrap_or("").to_ascii_lowercase();
                !k.is_empty() && !TRACKING_QUERY_KEYS.contains(&k.as_str())
            })
            .collect();
        if kept.is_empty() {
            base.trim_end_matches('/').to_string()
        } else {
            format!("{}?{}", base.trim_end_matches('/'), kept.join("&"))
        }
    }

    /// Ingest an `L2 DocOutSnapshot` into the Temporal Web Memory index.
    pub fn ingest_snapshot(
        &self,
        session_id: &str,
        snap: &DocOutSnapshot,
        ephemeral: bool,
    ) -> rusqlite::Result<MemoryIngestResult> {
        if ephemeral || snap.gate.blocked || Self::is_sensitive_or_excluded_url(&snap.url) {
            return Ok(MemoryIngestResult {
                ingested: false,
                status: "skipped_sensitive".into(),
                doc_id: 0,
                revision_count: 0,
                root_merkle_hash: snap.root_merkle_hash.clone(),
            });
        }
        let body_text = snap.markdown.trim();
        if body_text.len() < 16 && snap.blocks.is_empty() {
            return Ok(MemoryIngestResult {
                ingested: false,
                status: "skipped_empty".into(),
                doc_id: 0,
                revision_count: 0,
                root_merkle_hash: snap.root_merkle_hash.clone(),
            });
        }

        let norm_url = Self::normalize_memory_url(&snap.url);
        let now = now_sec();
        let blocks_json = serde_json::to_string(&snap.blocks).unwrap_or_else(|_| "[]".into());

        self.db.with_conn(|conn| {
            let tx = conn.transaction()?;
            let prev: Option<(i64, String)> = tx
                .query_row(
                    "SELECT doc_id, root_merkle FROM web_memory_docs
                     WHERE norm_url = ?1
                     ORDER BY captured_at DESC, doc_id DESC LIMIT 1",
                    params![norm_url],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;

            if let Some((prev_id, prev_merkle)) = &prev {
                if prev_merkle == &snap.root_merkle_hash {
                    tx.execute(
                        "UPDATE web_memory_docs SET captured_at = ?1 WHERE doc_id = ?2",
                        params![now, prev_id],
                    )?;
                    let rev_count: i64 = tx.query_row(
                        "SELECT COUNT(*) FROM web_memory_docs WHERE norm_url = ?1",
                        params![norm_url],
                        |r| r.get(0),
                    )?;
                    tx.commit()?;
                    return Ok(MemoryIngestResult {
                        ingested: true,
                        status: "unchanged".into(),
                        doc_id: *prev_id,
                        revision_count: rev_count as usize,
                        root_merkle_hash: snap.root_merkle_hash.clone(),
                    });
                }
            }

            tx.execute(
                "INSERT INTO web_memory_docs
                   (session_id, url, norm_url, origin, title, markdown, blocks_json, root_merkle, doc_simhash, captured_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
                params![
                    session_id,
                    snap.url,
                    norm_url,
                    snap.origin,
                    snap.title,
                    body_text,
                    blocks_json,
                    snap.root_merkle_hash,
                    snap.doc_simhash,
                    now,
                ],
            )?;
            let doc_id = tx.last_insert_rowid();
            tx.execute(
                "INSERT INTO web_memory_fts (rowid, title, markdown, url)
                 VALUES (?1, ?2, ?3, ?4)",
                params![doc_id, snap.title, body_text, snap.url],
            )?;

            // Bound per-URL temporal history to 16 revisions (cleaning external-content FTS5 cleanly).
            let stale_ids: Vec<(i64, String, String, String)> = {
                let mut st = tx.prepare(
                    "SELECT doc_id, title, markdown, url FROM web_memory_docs
                     WHERE norm_url = ?1
                     ORDER BY captured_at DESC, doc_id DESC LIMIT -1 OFFSET 16",
                )?;
                let rows = st.query_map(params![norm_url], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };
            for (old_id, old_t, old_m, old_u) in stale_ids {
                tx.execute(
                    "INSERT INTO web_memory_fts (web_memory_fts, rowid, title, markdown, url)
                     VALUES ('delete', ?1, ?2, ?3, ?4)",
                    params![old_id, old_t, old_m, old_u],
                )?;
                tx.execute(
                    "DELETE FROM web_memory_docs WHERE doc_id = ?1",
                    params![old_id],
                )?;
            }

            let rev_count: i64 = tx.query_row(
                "SELECT COUNT(*) FROM web_memory_docs WHERE norm_url = ?1",
                params![norm_url],
                |r| r.get(0),
            )?;
            tx.commit()?;
            Ok(MemoryIngestResult {
                ingested: true,
                status: if prev.is_some() {
                    "new_revision".into()
                } else {
                    "created".into()
                },
                doc_id,
                revision_count: rev_count as usize,
                root_merkle_hash: snap.root_merkle_hash.clone(),
            })
        })
    }

    /// Full-text BM25 search across all remembered web pages (`< 15 ms`), returning
    /// deduplicated top URLs with contextual snippets and revision counts.
    pub fn search(&self, query: &str, limit: usize) -> rusqlite::Result<Vec<Value>> {
        let q = query.trim();
        let cap = limit.clamp(1, 100);
        if q.is_empty() {
            return self.recent(cap);
        }

        self.db.with_conn(|conn| {
            // FTS5 `trigram` requires >= 3 UTF-8 bytes per phrase (1+ CJK char or 3+ ASCII chars).
            let raw_rows: Vec<(i64, String, String, String, String, f64, f64)> = if q.len() >= 3 {
                let fts_phrase = format!("\"{}\"", q.replace('"', "\"\""));
                let mut st = conn.prepare(
                    "SELECT d.doc_id, d.url, d.norm_url, d.title, d.markdown, d.captured_at,
                            bm25(web_memory_fts, 5.0, 1.0, 2.0) AS rank_score
                     FROM web_memory_fts
                     JOIN web_memory_docs d ON d.doc_id = web_memory_fts.rowid
                     WHERE web_memory_fts MATCH ?1
                     ORDER BY rank_score ASC, d.captured_at DESC
                     LIMIT ?2",
                )?;
                let rows = st.query_map(params![fts_phrase, (cap * 3) as i64], |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                    ))
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            } else {
                let pat = format!("%{q}%");
                let mut st = conn.prepare(
                    "SELECT doc_id, url, norm_url, title, markdown, captured_at, 0.0
                     FROM web_memory_docs
                     WHERE title LIKE ?1 OR markdown LIKE ?1 OR url LIKE ?1
                     ORDER BY captured_at DESC
                     LIMIT ?2",
                )?;
                let rows = st.query_map(params![pat, (cap * 2) as i64], |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                    ))
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };

            let mut seen_norm = std::collections::HashSet::new();
            let mut hits = Vec::new();
            for (doc_id, url, norm_url, title, md, captured_at, score) in raw_rows {
                if !seen_norm.insert(norm_url.clone()) {
                    continue;
                }
                let rev_count: i64 = conn.query_row(
                    "SELECT COUNT(*) FROM web_memory_docs WHERE norm_url = ?1",
                    params![norm_url],
                    |r| r.get(0),
                )?;
                hits.push(json!({
                    "doc_id": doc_id,
                    "url": url,
                    "norm_url": norm_url,
                    "title": title,
                    "snippet": extract_snippet(&md, q, 180),
                    "captured_at": captured_at,
                    "score": (-score * 100.0).round() / 100.0,
                    "revisions": rev_count,
                }));
                if hits.len() >= cap {
                    break;
                }
            }
            Ok(hits)
        })
    }

    pub fn recent(&self, limit: usize) -> rusqlite::Result<Vec<Value>> {
        let cap = limit.clamp(1, 100);
        self.db.with_conn(|conn| {
            let mut st = conn.prepare(
                "SELECT doc_id, url, norm_url, title, markdown, captured_at
                 FROM web_memory_docs
                 ORDER BY captured_at DESC, doc_id DESC
                 LIMIT ?1",
            )?;
            let rows = st
                .query_map(params![(cap * 2) as i64], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                        r.get::<_, f64>(5)?,
                    ))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?;

            let mut seen = std::collections::HashSet::new();
            let mut out = Vec::new();
            for (doc_id, url, norm_url, title, md, ts) in rows {
                if !seen.insert(norm_url.clone()) {
                    continue;
                }
                let snippet: String = md.chars().take(160).collect();
                out.push(json!({
                    "doc_id": doc_id,
                    "url": url,
                    "norm_url": norm_url,
                    "title": title,
                    "snippet": snippet,
                    "captured_at": ts,
                }));
                if out.len() >= cap {
                    break;
                }
            }
            Ok(out)
        })
    }

    pub fn get_snapshot(&self, doc_id: i64) -> rusqlite::Result<Option<Value>> {
        self.db.with_conn(|conn| {
            conn.query_row(
                "SELECT doc_id, session_id, url, norm_url, origin, title, markdown, root_merkle, doc_simhash, captured_at
                 FROM web_memory_docs WHERE doc_id = ?1",
                params![doc_id],
                |r| {
                    Ok(json!({
                        "doc_id": r.get::<_, i64>(0)?,
                        "session_id": r.get::<_, String>(1)?,
                        "url": r.get::<_, String>(2)?,
                        "norm_url": r.get::<_, String>(3)?,
                        "origin": r.get::<_, String>(4)?,
                        "title": r.get::<_, String>(5)?,
                        "markdown": r.get::<_, String>(6)?,
                        "root_merkle": r.get::<_, String>(7)?,
                        "doc_simhash": r.get::<_, String>(8)?,
                        "captured_at": r.get::<_, f64>(9)?,
                    }))
                },
            )
            .optional()
        })
    }

    /// Compute a semantic block-level temporal diff between the latest two revisions
    /// (or explicit `(older_doc_id, newer_doc_id)`) of `url`.
    pub fn diff_url_revisions(
        &self,
        url: &str,
        older_doc_id: Option<i64>,
        newer_doc_id: Option<i64>,
    ) -> rusqlite::Result<Value> {
        let norm_url = Self::normalize_memory_url(url);
        self.db.with_conn(|conn| {
            let revs: Vec<(i64, String, String, String, f64)> = if let (Some(a), Some(b)) =
                (older_doc_id, newer_doc_id)
            {
                let mut st = conn.prepare(
                    "SELECT doc_id, title, blocks_json, root_merkle, captured_at
                     FROM web_memory_docs WHERE doc_id IN (?1, ?2) ORDER BY captured_at DESC, doc_id DESC",
                )?;
                let rows = st.query_map(params![a, b], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            } else {
                let mut st = conn.prepare(
                    "SELECT doc_id, title, blocks_json, root_merkle, captured_at
                     FROM web_memory_docs WHERE norm_url = ?1 ORDER BY captured_at DESC, doc_id DESC LIMIT 2",
                )?;
                let rows = st.query_map(params![norm_url], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };

            if revs.len() < 2 {
                return Ok(json!({
                    "ok": true,
                    "norm_url": norm_url,
                    "has_diff": false,
                    "revisions_found": revs.len(),
                    "message": "Only one snapshot stored so far",
                }));
            }

            let newer = &revs[0];
            let older = &revs[1];
            let newer_blocks: Vec<SemanticBlock> =
                serde_json::from_str(&newer.2).unwrap_or_default();
            let older_blocks: Vec<SemanticBlock> =
                serde_json::from_str(&older.2).unwrap_or_default();

            let mut old_by_hash: HashMap<&str, usize> = HashMap::new();
            for (idx, b) in older_blocks.iter().enumerate() {
                old_by_hash.entry(b.content_hash.as_str()).or_insert(idx);
            }

            let mut matched_old = vec![false; older_blocks.len()];
            let mut unmatched_new = Vec::new();
            let mut unchanged_count = 0usize;

            for nb in &newer_blocks {
                if let Some(&oidx) = old_by_hash.get(nb.content_hash.as_str()) {
                    if !matched_old[oidx] {
                        matched_old[oidx] = true;
                        unchanged_count += 1;
                        continue;
                    }
                }
                unmatched_new.push(nb);
            }

            // Pair modified blocks by Anchor similarity + SimHash locality!
            let mut modified = Vec::new();
            let mut added = Vec::new();
            for nb in unmatched_new {
                let nb_sh = u64::from_str_radix(&nb.simhash, 16).unwrap_or(0);
                let mut best_match: Option<(usize, f64, u32)> = None;
                for (oidx, ob) in older_blocks.iter().enumerate() {
                    if matched_old[oidx] {
                        continue;
                    }
                    let anc_sim = ob.anchor.similarity(&nb.anchor);
                    let ob_sh = u64::from_str_radix(&ob.simhash, 16).unwrap_or(0);
                    let ham = simhash_hamming_distance(nb_sh, ob_sh);
                    if anc_sim >= 0.65 || ham <= 16 {
                        let combined = anc_sim * 100.0 + (64.0 - ham as f64);
                        if best_match.is_none_or(|(_, sc, _)| combined > sc) {
                            best_match = Some((oidx, combined, ham));
                        }
                    }
                }
                if let Some((oidx, _, ham)) = best_match {
                    matched_old[oidx] = true;
                    modified.push(json!({
                        "heading": nb.anchor.heading_path,
                        "key_label": nb.anchor.key_label,
                        "before": older_blocks[oidx].text,
                        "after": nb.text,
                        "simhash_distance": ham,
                    }));
                } else {
                    added.push(json!({
                        "heading": nb.anchor.heading_path,
                        "text": nb.text,
                    }));
                }
            }

            let mut removed = Vec::new();
            for (oidx, ob) in older_blocks.iter().enumerate() {
                if !matched_old[oidx] {
                    removed.push(json!({
                        "heading": ob.anchor.heading_path,
                        "text": ob.text,
                    }));
                }
            }

            let mut changes = Vec::new();
            for m in &modified {
                changes.push(json!({
                    "change": "modified",
                    "heading_path": m.get("heading").cloned().unwrap_or_else(|| json!([])),
                    "before": m.get("before").cloned().unwrap_or(Value::Null),
                    "after": m.get("after").cloned().unwrap_or(Value::Null),
                }));
            }
            for a in &added {
                changes.push(json!({
                    "change": "added",
                    "heading_path": a.get("heading").cloned().unwrap_or_else(|| json!([])),
                    "after": a.get("text").cloned().unwrap_or(Value::Null),
                }));
            }
            for r in &removed {
                changes.push(json!({
                    "change": "removed",
                    "heading_path": r.get("heading").cloned().unwrap_or_else(|| json!([])),
                    "before": r.get("text").cloned().unwrap_or(Value::Null),
                }));
            }

            Ok(json!({
                "ok": true,
                "norm_url": norm_url,
                "has_diff": !changes.is_empty(),
                "older_doc_id": older.0,
                "older_captured_at": older.4,
                "newer_doc_id": newer.0,
                "newer_captured_at": newer.4,
                "unchanged_blocks": unchanged_count,
                "modified": modified,
                "added": added,
                "removed": removed,
                "changes": changes,
            }))
        })
    }
}

fn extract_snippet(markdown: &str, query: &str, max_chars: usize) -> String {
    let low_md = markdown.to_lowercase();
    let low_q = query.to_lowercase();
    if let Some(byte_idx) = low_md.find(&low_q) {
        let prefix_chars = markdown[..byte_idx].chars().count();
        let start_char = prefix_chars.saturating_sub(max_chars / 3);
        let snippet: String = markdown
            .chars()
            .skip(start_char)
            .take(max_chars)
            .collect();
        let clean = snippet.replace('\n', " ");
        if start_char > 0 {
            format!("...{}", clean.trim())
        } else {
            clean.trim().to_string()
        }
    } else {
        markdown
            .chars()
            .take(max_chars)
            .collect::<String>()
            .replace('\n', " ")
    }
}
