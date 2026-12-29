//! Pure-Rust strictly-async working-tree stat-cache status engine ported from
//! `kabibi/gitcore/dir_status.go`.
//!
//! Computes `RepoBadgeInfo` (`branch`, `added`, `modified`, `deleted`) and
//! per-entry `A`/`M`/`R` markers directly from `.git` (HEAD tree + index +
//! stat-cache fast path via `std::fs::metadata().await`), with **zero**
//! external `git` subprocess spawning.

use crate::file_ops::join_path;
use crate::gitcore::ignore::IgnoreRules;
use crate::gitcore::index::Index;
use crate::gitcore::oid::Oid;
use crate::gitcore::store::Repository;
use std::collections::{HashMap, HashSet};

/// Live repository badge info matching Go `kabibi/gitcore.RepoBadgeInfo`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RepoBadgeInfo {
    pub branch: String,
    pub added: usize,
    pub modified: usize,
    pub deleted: usize,
    pub loaded: bool,
    /// Immediate child entry name (within the inspected directory) -> `'A'`, `'M'`, or `'R'`.
    pub entry_changes: Vec<(String, char)>,
}

/// Computes `RepoBadgeInfo` and per-entry change markers for `dir` strictly
/// asynchronously using only in-process `.git` parsing.
pub async fn repo_badge_info(dir: &str) -> Option<RepoBadgeInfo> {
    let mut repo = Repository::discover(dir).await?;
    let branch = repo.head_branch_name().await;

    let index_bytes = std::fs::read(&join_path(&repo.git_dir, "index")).await.ok();
    let index = index_bytes
        .as_deref()
        .and_then(Index::parse)
        .unwrap_or_default();

    let head_files = repo.head_files().await;

    let mut ignore = IgnoreRules::new();
    if let Ok(excl) = std::fs::read_to_string(&join_path(&repo.common_dir, "info/exclude")).await {
        ignore.add_file("", &excl);
    }
    if let Some(ref global_excl) = repo.config.excludes_file {
        if let Ok(text) = std::fs::read_to_string(global_excl).await {
            ignore.add_file("", &text);
        }
    }
    if let Ok(root_gi) = std::fs::read_to_string(&join_path(&repo.workdir, ".gitignore")).await {
        ignore.add_file("", &root_gi);
    }

    let mut added = 0usize;
    let mut modified = 0usize;
    let mut deleted = 0usize;
    let mut entry_changes: HashMap<String, char> = HashMap::new();

    let rel_dir = repo_relative_path(&repo.workdir, dir);

    let mut tracked_paths: HashSet<&str> = HashSet::new();
    for p in head_files.keys() {
        tracked_paths.insert(p.as_str());
    }
    for p in index.entries.keys() {
        tracked_paths.insert(p.as_str());
    }

    // 1. Compare HEAD vs index vs working tree (with stat-cache fast path).
    for &rel_path in &tracked_paths {
        let head_ent = head_files.get(rel_path);
        let idx_ent = index.entries.get(rel_path);
        let disk_path = join_path(&repo.workdir, rel_path);

        let kind = match (head_ent, idx_ent) {
            (None, Some(_)) => {
                added += 1;
                Some('A')
            }
            (Some(_), None) => {
                deleted += 1;
                None
            }
            (Some((_, head_oid)), Some(ie)) => {
                let staged_changed = *head_oid != ie.oid;
                let worktree_state =
                    check_worktree_entry(&disk_path, ie.oid, ie.size, ie.mtime_sec, repo.config.autocrlf)
                        .await;
                match worktree_state {
                    WorktreeState::Deleted => {
                        deleted += 1;
                        None
                    }
                    WorktreeState::Modified => {
                        modified += 1;
                        Some('M')
                    }
                    WorktreeState::Clean if staged_changed => {
                        modified += 1;
                        Some('M')
                    }
                    WorktreeState::Clean => None,
                }
            }
            (None, None) => None,
        };

        if let Some(ch) = kind {
            mark_child_entry(&mut entry_changes, &rel_dir, rel_path, ch);
        }
    }

    // 2. Scan untracked files (pruning ignored directories).
    let mut untracked_stack: Vec<String> = vec![String::new()];
    while let Some(sub_rel) = untracked_stack.pop() {
        let abs_sub = if sub_rel.is_empty() {
            repo.workdir.clone()
        } else {
            join_path(&repo.workdir, &sub_rel)
        };
        if !sub_rel.is_empty() {
            let gi_path = join_path(&abs_sub, ".gitignore");
            if let Ok(gi) = std::fs::read_to_string(&gi_path).await {
                ignore.add_file(&sub_rel, &gi);
            }
        }
        let Ok(rd) = std::fs::read_dir(&abs_sub).await else {
            continue;
        };
        for ent in rd.flatten() {
            let name = ent.file_name().to_string();
            if name == "." || name == ".." || name == ".git" {
                continue;
            }
            let child_rel = if sub_rel.is_empty() {
                name.clone()
            } else {
                format!("{sub_rel}/{name}")
            };
            let is_dir = ent.file_type().map(|ft| ft.is_dir()).unwrap_or(false);
            if ignore.is_ignored(&child_rel, is_dir) {
                continue;
            }
            if is_dir {
                untracked_stack.push(child_rel);
            } else if !tracked_paths.contains(child_rel.as_str()) {
                added += 1;
                mark_child_entry(&mut entry_changes, &rel_dir, &child_rel, 'A');
            }
        }
    }

    let changes_vec: Vec<(String, char)> = entry_changes.into_iter().collect();
    Some(RepoBadgeInfo {
        branch,
        added,
        modified,
        deleted,
        loaded: true,
        entry_changes: changes_vec,
    })
}

/// Returns per-entry `'A'`/`'M'`/`'R'` change markers scoped to `dir`.
#[allow(dead_code)]
pub async fn dir_change_status(dir: &str) -> HashMap<String, char> {
    match repo_badge_info(dir).await {
        Some(info) => info.entry_changes.into_iter().collect(),
        None => HashMap::new(),
    }
}

enum WorktreeState {
    Clean,
    Modified,
    Deleted,
}

async fn check_worktree_entry(
    disk_path: &str,
    expected_oid: Oid,
    idx_size: u32,
    idx_mtime_sec: u32,
    autocrlf: bool,
) -> WorktreeState {
    let Ok(meta) = std::fs::metadata(disk_path).await else {
        return WorktreeState::Deleted;
    };
    if meta.is_dir() {
        return WorktreeState::Clean;
    }
    let disk_size = meta.len();
    let disk_mtime_sec = (meta.modified_ns().max(0) / 1_000_000_000) as u64;

    // Stat-cache fast path (matches `kabibi/gitcore/dir_status.go`).
    if disk_size < (u32::MAX as u64)
        && disk_size == (idx_size as u64)
        && idx_mtime_sec != 0
        && disk_mtime_sec == (idx_mtime_sec as u64)
    {
        return WorktreeState::Clean;
    }

    let Ok(bytes) = std::fs::read(disk_path).await else {
        return WorktreeState::Deleted;
    };
    let hash_oid = if autocrlf && !is_probably_binary(&bytes) && bytes.contains(&b'\r') {
        let mut normalized = Vec::with_capacity(bytes.len());
        let mut i = 0;
        while i < bytes.len() {
            if bytes[i] == b'\r' && bytes.get(i + 1) == Some(&b'\n') {
                normalized.push(b'\n');
                i += 2;
            } else {
                normalized.push(bytes[i]);
                i += 1;
            }
        }
        Oid::hash_blob(&normalized)
    } else {
        Oid::hash_blob(&bytes)
    };
    if hash_oid == expected_oid {
        WorktreeState::Clean
    } else {
        WorktreeState::Modified
    }
}

fn is_probably_binary(bytes: &[u8]) -> bool {
    let check_len = bytes.len().min(8000);
    bytes[..check_len].contains(&0)
}

fn repo_relative_path(workdir: &str, dir: &str) -> String {
    let wd = workdir.replace('\\', "/");
    let d = dir.replace('\\', "/");
    let wd_trim = wd.trim_end_matches('/');
    let d_trim = d.trim_end_matches('/');
    if d_trim.eq_ignore_ascii_case(wd_trim) {
        return String::new();
    }
    if d_trim.len() > wd_trim.len() && d_trim[..wd_trim.len()].eq_ignore_ascii_case(wd_trim) {
        let rest = &d_trim[wd_trim.len()..];
        if let Some(after) = rest.strip_prefix('/') {
            return after.to_string();
        }
    }
    String::new()
}

fn mark_child_entry(
    out: &mut HashMap<String, char>,
    rel_dir: &str,
    rel_file: &str,
    kind: char,
) {
    let scoped = if rel_dir.is_empty() {
        rel_file
    } else if let Some(rest) = rel_file.strip_prefix(rel_dir) {
        match rest.strip_prefix('/') {
            Some(after) => after,
            None => return,
        }
    } else {
        return;
    };
    let child = scoped.split('/').next().unwrap_or(scoped);
    if child.is_empty() {
        return;
    }
    match out.get_mut(child) {
        Some(existing) => {
            if *existing != 'M' && kind == 'M' {
                *existing = 'M';
            }
        }
        None => {
            out.insert(child.to_string(), kind);
        }
    }
}
