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

/// Fast `.git/HEAD`-only branch lookup returning `loaded: false` so the pane can
/// immediately display Go's ghost placeholder badge (`main   ✚   ◈   ✕`) while
/// the full status scan runs asynchronously in the background.
pub async fn quick_branch_placeholder(dir: &str) -> Option<RepoBadgeInfo> {
    let repo = Repository::discover(dir).await?;
    let branch = repo.head_branch_name().await;
    Some(RepoBadgeInfo {
        branch,
        added: 0,
        modified: 0,
        deleted: 0,
        loaded: false,
        entry_changes: Vec::new(),
    })
}

/// Computes `RepoBadgeInfo` and per-entry change markers for `dir` strictly
/// asynchronously using only in-process `.git` parsing.
pub async fn repo_badge_info(dir: &str) -> Option<RepoBadgeInfo> {
    repo_badge_info_cancellable(dir, || false).await
}

/// Cancellable variant of [`repo_badge_info`] that aborts promptly when `is_cancelled()`
/// returns `true` (e.g. when the user navigates to a different directory mid-scan).
pub async fn repo_badge_info_cancellable<F: Fn() -> bool>(
    dir: &str,
    is_cancelled: F,
) -> Option<RepoBadgeInfo> {
    if is_cancelled() {
        return None;
    }
    let mut repo = Repository::discover(dir).await?;
    if is_cancelled() {
        return None;
    }
    let branch = repo.head_branch_name().await;

    let rel_dir = repo_relative_path(&repo.workdir, dir);
    // Never scan inside `.git` itself.
    if rel_dir == ".git" || rel_dir.starts_with(".git/") {
        return None;
    }

    let index_bytes = std::fs::read(&join_path(&repo.git_dir, "index")).await.ok();
    let index = index_bytes
        .as_deref()
        .and_then(Index::parse)
        .unwrap_or_default();

    let head_files = repo.head_files().await;

    // Git ignore precedence: core.excludesFile (or XDG global ignore) -> info/exclude -> .gitignore.
    let mut ignore = IgnoreRules::new();
    let global_excl_path = repo
        .config
        .excludes_file
        .as_deref()
        .map(expand_tilde_path)
        .or_else(default_xdg_excludes_path);
    if let Some(ref global_excl) = global_excl_path {
        if let Ok(text) = std::fs::read_to_string(global_excl).await {
            ignore.add_file("", &text);
        }
    }
    if let Ok(excl) = std::fs::read_to_string(&join_path(&repo.common_dir, "info/exclude")).await {
        ignore.add_file("", &excl);
    }
    if let Ok(root_gi) = std::fs::read_to_string(&join_path(&repo.workdir, ".gitignore")).await {
        ignore.add_file("", &root_gi);
    }
    // Load ancestor `.gitignore` files when inspecting a subdirectory.
    if !rel_dir.is_empty() {
        let mut accum = String::new();
        for part in rel_dir.split('/') {
            if !accum.is_empty() {
                accum.push('/');
            }
            accum.push_str(part);
            let gi_path = join_path(&join_path(&repo.workdir, &accum), ".gitignore");
            if let Ok(gi) = std::fs::read_to_string(&gi_path).await {
                ignore.add_file(&accum, &gi);
            }
        }
    }

    let mut added = 0usize;
    let mut modified = 0usize;
    let mut deleted = 0usize;
    let mut entry_changes: HashMap<String, char> = HashMap::new();
    let mut deleted_oids: HashSet<Oid> = HashSet::new();
    let mut added_candidates: Vec<(String, Option<Oid>)> = Vec::new();

    let mut tracked_paths: HashSet<&str> = HashSet::new();
    for p in head_files.keys() {
        tracked_paths.insert(p.as_str());
    }
    for p in index.entries.keys() {
        tracked_paths.insert(p.as_str());
    }

    let is_subdir_scope = !rel_dir.is_empty();
    let subdir_prefix = if is_subdir_scope {
        format!("{rel_dir}/")
    } else {
        String::new()
    };

    // 1. Compare HEAD vs index vs working tree (with stat-cache fast path & directory scoping).
    for &rel_path in &tracked_paths {
        if is_cancelled() {
            return None;
        }
        if is_subdir_scope && !rel_path.starts_with(&subdir_prefix) {
            continue;
        }
        let head_ent = head_files.get(rel_path);
        let idx_ent = index.entries.get(rel_path);
        let disk_path = join_path(&repo.workdir, rel_path);

        let kind = match (head_ent, idx_ent) {
            (None, Some(ie)) => {
                added += 1;
                added_candidates.push((rel_path.to_string(), Some(ie.oid)));
                Some('A')
            }
            (Some((_, head_oid)), None) => {
                deleted += 1;
                deleted_oids.insert(*head_oid);
                // Deleted file inside a subdirectory marks the parent directory modified (`'M'`).
                if is_nested_under(&rel_dir, rel_path) {
                    Some('M')
                } else {
                    None
                }
            }
            (Some((_, head_oid)), Some(ie)) => {
                let staged_changed = *head_oid != ie.oid;
                let worktree_state =
                    check_worktree_entry(&disk_path, ie.oid, ie.size, ie.mtime_sec, repo.config.autocrlf)
                        .await;
                match worktree_state {
                    WorktreeState::Deleted => {
                        deleted += 1;
                        deleted_oids.insert(*head_oid);
                        if is_nested_under(&rel_dir, rel_path) {
                            Some('M')
                        } else {
                            None
                        }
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

    // 2. Scan untracked files scoped to `rel_dir` (pruning ignored dirs and nested `.git` repos).
    let mut untracked_stack: Vec<String> = vec![rel_dir.clone()];
    while let Some(sub_rel) = untracked_stack.pop() {
        if is_cancelled() {
            return None;
        }
        let abs_sub = if sub_rel.is_empty() {
            repo.workdir.clone()
        } else {
            join_path(&repo.workdir, &sub_rel)
        };
        if !sub_rel.is_empty() && sub_rel != rel_dir {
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
                // Stop untracked walk at nested `.git` repositories.
                let nested_git = join_path(&join_path(&repo.workdir, &child_rel), ".git");
                if std::fs::metadata(&nested_git).await.is_ok() {
                    continue;
                }
                untracked_stack.push(child_rel);
            } else if !tracked_paths.contains(child_rel.as_str()) {
                added += 1;
                if !deleted_oids.is_empty() {
                    added_candidates.push((child_rel.clone(), None));
                }
                mark_child_entry(&mut entry_changes, &rel_dir, &child_rel, 'A');
            }
        }
    }

    // 3. Rename detection (`'R'`): match added/untracked blobs against deleted tracked OIDs.
    if !deleted_oids.is_empty() && !added_candidates.is_empty() {
        for (rel_path, opt_oid) in added_candidates {
            if is_cancelled() {
                return None;
            }
            let oid = match opt_oid {
                Some(o) => Some(o),
                None => {
                    let disk_path = join_path(&repo.workdir, &rel_path);
                    std::fs::read(&disk_path)
                        .await
                        .ok()
                        .map(|b| Oid::hash_blob(&b))
                }
            };
            if let Some(o) = oid {
                if deleted_oids.contains(&o) {
                    mark_child_entry(&mut entry_changes, &rel_dir, &rel_path, 'R');
                }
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

fn expand_tilde_path(raw: &str) -> String {
    if let Some(rest) = raw.strip_prefix("~/").or_else(|| raw.strip_prefix("~\\")) {
        if let Some(home) = std::env::var("HOME")
            .ok()
            .filter(|s| !s.is_empty())
            .or_else(|| std::env::var("USERPROFILE").ok().filter(|s| !s.is_empty()))
        {
            return join_path(&home, rest);
        }
    }
    raw.to_string()
}

fn default_xdg_excludes_path() -> Option<String> {
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
        if !xdg.is_empty() {
            return Some(join_path(&xdg, "git/ignore"));
        }
    }
    let home = std::env::var("HOME")
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| std::env::var("USERPROFILE").ok().filter(|s| !s.is_empty()))?;
    Some(join_path(&home, ".config/git/ignore"))
}

/// Reads the `HEAD` blob contents for `file_path` (when inside a Git repository)
/// so `Editor` can automatically populate its Git `HEAD` vs working-tree diff base.
pub async fn head_blob_for_file(file_path: &str) -> Option<Vec<u8>> {
    let parent = match file_path.rfind(['/', '\\']) {
        Some(pos) if pos > 0 => &file_path[..pos],
        _ => ".",
    };
    let mut repo = Repository::discover(parent).await?;
    let rel = repo_relative_path(&repo.workdir, file_path);
    if rel.is_empty() || rel == ".git" || rel.starts_with(".git/") {
        return None;
    }
    let head_files = repo.head_files().await;
    let (_, oid) = head_files.get(&rel)?;
    let obj = repo.read_object(*oid).await?;
    Some(obj.data)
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

fn is_nested_under(rel_dir: &str, rel_file: &str) -> bool {
    let scoped = if rel_dir.is_empty() {
        rel_file
    } else if let Some(rest) = rel_file.strip_prefix(rel_dir) {
        match rest.strip_prefix('/') {
            Some(after) => after,
            None => return false,
        }
    } else {
        return false;
    };
    scoped.contains('/')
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
