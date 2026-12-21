//! Anti-TRAMP Zero-Freeze Remote Virtual File System & Project Search (`vfs`).
//!
//! Eliminates synchronous `file-name-handler-alist` freezes in Emacs by pairing
//! local NVMe shadow buffers with asynchronous content-addressed (`Blake2b-256`)
//! reads, optimistic compare-and-swap (`CAS`) atomic writes (protecting against
//! concurrent remote AI Agent edits), fast directory snapshots, and `ripgrep`
//! project search over the multiplexed P2P/SSH fabric.

use crate::fabric::remote_gateway::expand_tilde;
use crate::vault::gen_id;
use blake2::{Blake2b512, Digest};
use serde_json::{json, Value};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::UNIX_EPOCH;

const MAX_VFS_FILE_BYTES: u64 = 16 * 1024 * 1024;

pub fn blake2b_hex(bytes: &[u8]) -> String {
    let mut h = Blake2b512::new();
    h.update(bytes);
    let out = h.finalize();
    out[..16].iter().map(|b| format!("{b:02x}")).collect()
}

fn file_mtime_sec(meta: &fs::Metadata) -> f64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| (d.as_secs_f64() * 1000.0).round() / 1000.0)
        .unwrap_or(0.0)
}

fn file_unix_mode(meta: &fs::Metadata) -> u32 {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o7777
    }
    #[cfg(not(unix))]
    {
        if meta.permissions().readonly() {
            0o444
        } else {
            0o644
        }
    }
}

pub fn vfs_read_file(raw_path: &str, known_hash: Option<&str>) -> Result<Value, String> {
    let p = expand_tilde(raw_path);
    let abs_str = p.to_string_lossy().to_string();
    if !p.exists() {
        return Ok(json!({
            "ok": true,
            "exists": false,
            "path": abs_str,
            "hash": "",
            "size": 0,
            "mtime": 0.0,
        }));
    }
    let meta = fs::metadata(&p).map_err(|e| format!("读取文件元数据失败 {abs_str}: {e}"))?;
    if meta.is_dir() {
        return Err(format!("路径是目录而非文件: {abs_str}"));
    }
    if meta.len() > MAX_VFS_FILE_BYTES {
        return Err(format!(
            "文件体积 ({} MiB) 超过实时编辑上限 (16 MiB): {abs_str}",
            meta.len() / (1024 * 1024)
        ));
    }
    let bytes = fs::read(&p).map_err(|e| format!("读取文件失败 {abs_str}: {e}"))?;
    let hash = blake2b_hex(&bytes);
    let mtime = file_mtime_sec(&meta);
    let mode = file_unix_mode(&meta);

    if let Some(kh) = known_hash.filter(|s| !s.is_empty()) {
        if kh == hash {
            return Ok(json!({
                "ok": true,
                "exists": true,
                "not_modified": true,
                "path": abs_str,
                "hash": hash,
                "size": bytes.len(),
                "mtime": mtime,
                "mode": mode,
            }));
        }
    }

    match std::str::from_utf8(&bytes) {
        Ok(text) => Ok(json!({
            "ok": true,
            "exists": true,
            "not_modified": false,
            "path": abs_str,
            "hash": hash,
            "size": bytes.len(),
            "mtime": mtime,
            "mode": mode,
            "encoding": "utf-8",
            "text": text,
        })),
        Err(_) => Ok(json!({
            "ok": true,
            "exists": true,
            "not_modified": false,
            "path": abs_str,
            "hash": hash,
            "size": bytes.len(),
            "mtime": mtime,
            "mode": mode,
            "encoding": "base64",
            "content_b64": base64_encode(&bytes),
        })),
    }
}

pub fn vfs_write_atomic(
    raw_path: &str,
    text_or_b64: &str,
    is_base64: bool,
    expected_hash: Option<&str>,
    force: bool,
) -> Result<Value, String> {
    let p = expand_tilde(raw_path);
    let abs_str = p.to_string_lossy().to_string();
    let existing_meta = fs::metadata(&p).ok();

    // Optimistic Compare-And-Swap (`CAS`) check against concurrent Agent / peer edits!
    if !force {
        if let Some(exp) = expected_hash.map(str::trim) {
            if p.exists() {
                let disk_bytes =
                    fs::read(&p).map_err(|e| format!("冲突校验读取失败 {abs_str}: {e}"))?;
                let disk_hash = blake2b_hex(&disk_bytes);
                if exp.is_empty() || disk_hash != exp {
                    let disk_text = String::from_utf8_lossy(&disk_bytes).to_string();
                    return Ok(json!({
                        "ok": false,
                        "conflict": true,
                        "path": abs_str,
                        "expected_hash": exp,
                        "remote_hash": disk_hash,
                        "remote_text": disk_text,
                    }));
                }
            }
        }
    }

    let bytes = if is_base64 {
        base64_decode(text_or_b64)?
    } else {
        text_or_b64.as_bytes().to_vec()
    };

    if let Some(parent) = p.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("创建父目录失败 {}: {e}", parent.display()))?;
    }

    let file_name = p
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("file");
    let tmp_name = format!(".{file_name}.{}", gen_id("msh"));
    let tmp_path = p.with_file_name(tmp_name);

    {
        let mut f = fs::File::create(&tmp_path)
            .map_err(|e| format!("创建临时文件失败 {}: {e}", tmp_path.display()))?;
        f.write_all(&bytes)
            .map_err(|e| format!("写入临时文件失败 {}: {e}", tmp_path.display()))?;
        let _ = f.sync_all();
    }

    #[cfg(unix)]
    if let Some(ref em) = existing_meta {
        let _ = fs::set_permissions(&tmp_path, em.permissions());
    }

    fs::rename(&tmp_path, &p).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("原子重命名失败 {abs_str}: {e}")
    })?;

    let new_meta = fs::metadata(&p).map_err(|e| e.to_string())?;
    let new_hash = blake2b_hex(&bytes);

    Ok(json!({
        "ok": true,
        "conflict": false,
        "path": abs_str,
        "hash": new_hash,
        "size": bytes.len(),
        "mtime": file_mtime_sec(&new_meta),
        "mode": file_unix_mode(&new_meta),
    }))
}

pub fn vfs_list_dir(raw_path: &str) -> Result<Value, String> {
    let p = expand_tilde(raw_path);
    let abs_str = p.to_string_lossy().to_string();
    let rd = fs::read_dir(&p).map_err(|e| format!("读取目录失败 {abs_str}: {e}"))?;
    let mut entries = Vec::new();
    for ent in rd.flatten() {
        let ep = ent.path();
        let name = ent.file_name().to_string_lossy().to_string();
        let lmeta = fs::symlink_metadata(&ep).ok();
        let is_sym = lmeta.as_ref().is_some_and(|m| m.file_type().is_symlink());
        let sym_target = if is_sym {
            fs::read_link(&ep)
                .ok()
                .map(|t| t.to_string_lossy().to_string())
                .unwrap_or_default()
        } else {
            String::new()
        };
        if let Some(meta) = fs::metadata(&ep).ok().or(lmeta) {
            let kind = if meta.is_dir() {
                "dir"
            } else if is_sym {
                "symlink"
            } else {
                "file"
            };
            entries.push(json!({
                "name": name,
                "kind": kind,
                "is_symlink": is_sym,
                "symlink_target": sym_target,
                "mode": file_unix_mode(&meta),
                "size": meta.len(),
                "mtime": file_mtime_sec(&meta),
            }));
        }
    }
    entries.sort_by(|a, b| {
        let da = a["kind"].as_str() == Some("dir");
        let db = b["kind"].as_str() == Some("dir");
        db.cmp(&da).then_with(|| {
            a["name"]
                .as_str()
                .unwrap_or("")
                .cmp(b["name"].as_str().unwrap_or(""))
        })
    });
    Ok(json!({
        "ok": true,
        "path": abs_str,
        "count": entries.len(),
        "entries": entries,
    }))
}

pub fn vfs_stat_batch(paths: &[String]) -> Value {
    let mut items = Vec::with_capacity(paths.len());
    for raw in paths {
        let p = expand_tilde(raw);
        let abs_str = p.to_string_lossy().to_string();
        let lmeta = fs::symlink_metadata(&p).ok();
        let is_sym = lmeta.as_ref().is_some_and(|m| m.file_type().is_symlink());
        let sym_target = if is_sym {
            fs::read_link(&p)
                .ok()
                .map(|t| t.to_string_lossy().to_string())
                .unwrap_or_default()
        } else {
            String::new()
        };
        match fs::metadata(&p).ok().or(lmeta) {
            Some(meta) => {
                let hash = if meta.is_file() && meta.len() <= MAX_VFS_FILE_BYTES {
                    fs::read(&p).map(|b| blake2b_hex(&b)).unwrap_or_default()
                } else {
                    String::new()
                };
                items.push(json!({
                    "path": abs_str,
                    "exists": true,
                    "is_dir": meta.is_dir(),
                    "is_symlink": is_sym,
                    "symlink_target": sym_target,
                    "mode": file_unix_mode(&meta),
                    "size": meta.len(),
                    "mtime": file_mtime_sec(&meta),
                    "hash": hash,
                }));
            }
            None => {
                items.push(json!({
                    "path": abs_str,
                    "exists": false,
                }));
            }
        }
    }
    json!({ "ok": true, "items": items })
}

pub fn vfs_mkdir(raw_path: &str, parents: bool) -> Result<Value, String> {
    let p = expand_tilde(raw_path);
    let abs_str = p.to_string_lossy().to_string();
    if parents {
        fs::create_dir_all(&p).map_err(|e| format!("创建目录失败 {abs_str}: {e}"))?;
    } else if !p.exists() {
        fs::create_dir(&p).map_err(|e| format!("创建目录失败 {abs_str}: {e}"))?;
    }
    Ok(json!({ "ok": true, "path": abs_str }))
}

pub fn vfs_delete(raw_path: &str, recursive: bool) -> Result<Value, String> {
    let p = expand_tilde(raw_path);
    let abs_str = p.to_string_lossy().to_string();
    let Ok(lmeta) = fs::symlink_metadata(&p) else {
        return Ok(json!({ "ok": true, "path": abs_str, "deleted": false }));
    };
    if lmeta.file_type().is_symlink() || lmeta.is_file() {
        fs::remove_file(&p).map_err(|e| format!("删除文件失败 {abs_str}: {e}"))?;
    } else if lmeta.is_dir() {
        if recursive {
            fs::remove_dir_all(&p).map_err(|e| format!("删除目录失败 {abs_str}: {e}"))?;
        } else {
            fs::remove_dir(&p).map_err(|e| format!("删除空目录失败 {abs_str}: {e}"))?;
        }
    }
    Ok(json!({ "ok": true, "path": abs_str, "deleted": true }))
}

pub fn vfs_rename(raw_src: &str, raw_dst: &str, overwrite: bool) -> Result<Value, String> {
    let src = expand_tilde(raw_src);
    let dst = expand_tilde(raw_dst);
    let src_s = src.to_string_lossy().to_string();
    let dst_s = dst.to_string_lossy().to_string();
    if !overwrite && dst.exists() {
        return Err(format!("目标路径已存在: {dst_s}"));
    }
    if let Some(parent) = dst.parent() {
        let _ = fs::create_dir_all(parent);
    }
    if let Err(e) = fs::rename(&src, &dst) {
        if src.is_file() {
            fs::copy(&src, &dst).map_err(|ce| format!("重命名失败 {src_s} -> {dst_s}: {e} ({ce})"))?;
            fs::remove_file(&src).map_err(|re| format!("清理源文件失败 {src_s}: {re}"))?;
        } else {
            return Err(format!("重命名失败 {src_s} -> {dst_s}: {e}"));
        }
    }
    Ok(json!({ "ok": true, "from": src_s, "to": dst_s }))
}

pub fn vfs_chmod(raw_path: &str, mode: u32) -> Result<Value, String> {
    let p = expand_tilde(raw_path);
    let abs_str = p.to_string_lossy().to_string();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&p, fs::Permissions::from_mode(mode & 0o7777))
            .map_err(|e| format!("修改权限失败 {abs_str}: {e}"))?;
    }
    #[cfg(not(unix))]
    {
        let mut perm = fs::metadata(&p)
            .map_err(|e| format!("读取权限失败 {abs_str}: {e}"))?
            .permissions();
        perm.set_readonly((mode & 0o200) == 0);
        fs::set_permissions(&p, perm).map_err(|e| format!("修改权限失败 {abs_str}: {e}"))?;
    }
    Ok(json!({ "ok": true, "path": abs_str, "mode": mode & 0o7777 }))
}

pub fn vfs_search(raw_root: &str, query: &str, glob_filter: Option<&str>, limit: usize) -> Result<Value, String> {
    let q = query.trim();
    if q.is_empty() {
        return Err("搜索词不能为空".into());
    }
    let root = expand_tilde(raw_root);
    if !root.is_dir() {
        return Err(format!("搜索目录不存在: {}", root.display()));
    }
    let cap = limit.clamp(1, 500);

    // Prefer `rg` (`ripgrep`) when present on the host, with automatic pure-Rust fallback!
    if let Some(hits) = try_ripgrep_search(&root, q, glob_filter, cap) {
        return Ok(json!({
            "ok": true,
            "engine": "ripgrep",
            "root": root.to_string_lossy(),
            "query": q,
            "count": hits.len(),
            "hits": hits,
        }));
    }

    let mut hits = Vec::new();
    walk_search_fallback(&root, &root, q, glob_filter, cap, &mut hits);
    Ok(json!({
        "ok": true,
        "engine": "rust-scan",
        "root": root.to_string_lossy(),
        "query": q,
        "count": hits.len(),
        "hits": hits,
    }))
}

fn try_ripgrep_search(
    root: &Path,
    query: &str,
    glob_filter: Option<&str>,
    cap: usize,
) -> Option<Vec<Value>> {
    let mut cmd = Command::new("rg");
    cmd.arg("--no-config")
        .arg("--no-heading")
        .arg("--with-filename")
        .arg("--line-number")
        .arg("--column")
        .arg("--color=never")
        .arg("--smart-case")
        .arg("--max-columns=240")
        .arg("--max-columns-preview");
    if let Some(g) = glob_filter.map(str::trim).filter(|s| !s.is_empty()) {
        cmd.arg("--glob").arg(g);
    }
    cmd.arg("--").arg(query).arg(root);

    let out = cmd.output().ok()?;
    if !out.status.success() && out.status.code() != Some(1) {
        return None;
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    let mut hits = Vec::new();
    for line in stdout.lines() {
        // Format: `<file>:<line>:<col>:<text>`
        let mut parts = line.splitn(4, ':');
        let (Some(f), Some(ln_s), Some(col_s), Some(txt)) =
            (parts.next(), parts.next(), parts.next(), parts.next())
        else {
            continue;
        };
        if let (Ok(ln), Ok(col)) = (ln_s.parse::<usize>(), col_s.parse::<usize>()) {
            let rel = Path::new(f)
                .strip_prefix(root)
                .map(|p| p.to_string_lossy().to_string())
                .unwrap_or_else(|_| f.to_string());
            hits.push(json!({
                "path": f,
                "rel_path": rel,
                "line": ln,
                "col": col,
                "text": txt.trim_end(),
            }));
            if hits.len() >= cap {
                break;
            }
        }
    }
    Some(hits)
}

fn walk_search_fallback(
    base: &Path,
    dir: &Path,
    query: &str,
    glob_filter: Option<&str>,
    cap: usize,
    hits: &mut Vec<Value>,
) {
    if hits.len() >= cap {
        return;
    }
    let Ok(rd) = fs::read_dir(dir) else {
        return;
    };
    let q_low = query.to_lowercase();
    let case_sensitive = query.chars().any(|c| c.is_uppercase());
    let sfx_filter = glob_filter
        .map(str::trim)
        .and_then(|g| g.strip_prefix("*."))
        .filter(|s| !s.is_empty());

    let mut children: Vec<PathBuf> = rd.flatten().map(|e| e.path()).collect();
    children.sort();

    for p in children {
        if hits.len() >= cap {
            break;
        }
        let Some(name) = p.file_name().and_then(|s| s.to_str()) else {
            continue;
        };
        if matches!(
            name,
            ".git" | ".jj" | "target" | "node_modules" | "__pycache__" | ".cache" | "build"
        ) {
            continue;
        }
        if p.is_dir() {
            walk_search_fallback(base, &p, query, glob_filter, cap, hits);
        } else if p.is_file() {
            if let Some(ext) = sfx_filter {
                if p.extension().and_then(|s| s.to_str()) != Some(ext) {
                    continue;
                }
            }
            let Ok(meta) = fs::metadata(&p) else {
                continue;
            };
            if meta.len() > 2 * 1024 * 1024 {
                continue;
            }
            let Ok(bytes) = fs::read(&p) else {
                continue;
            };
            if bytes.iter().take(512).any(|&b| b == 0) {
                continue;
            }
            let Ok(text) = std::str::from_utf8(&bytes) else {
                continue;
            };
            for (idx, line) in text.lines().enumerate() {
                let col_opt = if case_sensitive {
                    line.find(query)
                } else {
                    line.to_lowercase().find(&q_low)
                };
                if let Some(byte_col) = col_opt {
                    let rel = p
                        .strip_prefix(base)
                        .map(|r| r.to_string_lossy().to_string())
                        .unwrap_or_else(|_| p.to_string_lossy().to_string());
                    hits.push(json!({
                        "path": p.to_string_lossy(),
                        "rel_path": rel,
                        "line": idx + 1,
                        "col": byte_col + 1,
                        "text": line.chars().take(220).collect::<String>(),
                    }));
                    if hits.len() >= cap {
                        break;
                    }
                }
            }
        }
    }
}

pub fn vfs_git_status(raw_root: &str) -> Result<Value, String> {
    let root = expand_tilde(raw_root);
    let out = Command::new("git")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .arg("--no-pager")
        .arg("-c")
        .arg("color.ui=false")
        .arg("-C")
        .arg(&root)
        .arg("status")
        .arg("--porcelain=v1")
        .arg("-b")
        .output()
        .map_err(|e| format!("git status 执行失败: {e}"))?;
    if !out.status.success() {
        return Err(String::from_utf8_lossy(&out.stderr).trim().to_string());
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let mut branch = String::new();
    let mut files = Vec::new();
    for line in text.lines() {
        if let Some(b) = line.strip_prefix("## ") {
            branch = b.to_string();
        } else if line.len() >= 4 {
            files.push(json!({
                "status": line[..2].trim(),
                "path": line[3..].trim(),
            }));
        }
    }
    Ok(json!({
        "ok": true,
        "root": root.to_string_lossy(),
        "branch": branch,
        "dirty_count": files.len(),
        "files": files,
    }))
}

fn base64_encode(input: &[u8]) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity((input.len() + 2) / 3 * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = chunk.get(1).copied().unwrap_or(0) as u32;
        let b2 = chunk.get(2).copied().unwrap_or(0) as u32;
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(T[((n >> 18) & 63) as usize] as char);
        out.push(T[((n >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(T[((n >> 6) & 63) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(T[(n & 63) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

fn base64_decode(s: &str) -> Result<Vec<u8>, String> {
    fn val(b: u8) -> Option<u32> {
        match b {
            b'A'..=b'Z' => Some((b - b'A') as u32),
            b'a'..=b'z' => Some((b - b'a' + 26) as u32),
            b'0'..=b'9' => Some((b - b'0' + 52) as u32),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }
    let clean: Vec<u8> = s
        .bytes()
        .filter(|b| !b.is_ascii_whitespace())
        .collect();
    let mut out = Vec::with_capacity(clean.len() * 3 / 4);
    for chunk in clean.chunks(4) {
        if chunk.len() < 4 {
            return Err("无效的 base64 长度".into());
        }
        let a = val(chunk[0]).ok_or("无效 base64 字符")?;
        let b = val(chunk[1]).ok_or("无效 base64 字符")?;
        let c = if chunk[2] == b'=' {
            0
        } else {
            val(chunk[2]).ok_or("无效 base64 字符")?
        };
        let d = if chunk[3] == b'=' {
            0
        } else {
            val(chunk[3]).ok_or("无效 base64 字符")?
        };
        let n = (a << 18) | (b << 12) | (c << 6) | d;
        out.push(((n >> 16) & 0xff) as u8);
        if chunk[2] != b'=' {
            out.push(((n >> 8) & 0xff) as u8);
        }
        if chunk[3] != b'=' {
            out.push((n & 0xff) as u8);
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_vfs_cas_atomic_write_conflict_protection_and_search() {
        let dir = std::env::temp_dir().join(format!("egfx_vfs_test_{}", gen_id("d")));
        fs::create_dir_all(&dir).unwrap();
        let fpath = dir.join("hello.rs");
        let fstr = fpath.to_string_lossy().to_string();

        // 1. Initial atomic write of new file
        let w1 = vfs_write_atomic(&fstr, "fn main() {\n    println!(\"v1\");\n}\n", false, None, false)
            .unwrap();
        assert_eq!(w1["ok"].as_bool(), Some(true));
        let h1 = w1["hash"].as_str().unwrap().to_string();

        // 2. Read with matching known_hash returns `not_modified: true`
        let r_same = vfs_read_file(&fstr, Some(&h1)).unwrap();
        assert_eq!(r_same["not_modified"].as_bool(), Some(true));

        // 3. Simulate concurrent remote AI Agent modifying the file on disk
        fs::write(&fpath, "fn main() {\n    println!(\"agent_v2\");\n}\n").unwrap();

        // 4. Saving stale `h1` triggers conflict protection without overwriting Agent's edit!
        let w_conflict =
            vfs_write_atomic(&fstr, "fn main() { /* stale */ }\n", false, Some(&h1), false)
                .unwrap();
        assert_eq!(w_conflict["conflict"].as_bool(), Some(true));
        assert!(w_conflict["remote_text"]
            .as_str()
            .unwrap()
            .contains("agent_v2"));
        assert!(fs::read_to_string(&fpath).unwrap().contains("agent_v2"));

        // 5. Project search locates `agent_v2`
        let srch = vfs_search(&dir.to_string_lossy(), "agent_v2", Some("*.rs"), 20).unwrap();
        assert_eq!(srch["count"].as_u64(), Some(1));
        assert_eq!(srch["hits"][0]["line"].as_u64(), Some(2));

        let _ = fs::remove_dir_all(&dir);
    }
}
