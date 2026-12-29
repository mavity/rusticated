//! Built-in strictly async pure-Rust Git repository inspector (`.git` gateway,
//! HEAD/branch resolution, and recent commit log without spawning external `git`).

use crate::file_ops::join_path;

/// Walks upward from `start_dir` looking for a `.git` directory or gitdir pointer file.
pub async fn find_git_dir(start_dir: &str) -> Option<String> {
    let mut cur = start_dir.trim_end_matches(['/', '\\']).to_string();
    for _ in 0..32 {
        if cur.is_empty() {
            break;
        }
        let candidate = join_path(&cur, ".git");
        if let Ok(meta) = std::fs::metadata(&candidate).await {
            if meta.is_dir() {
                return Some(candidate);
            }
            if let Ok(text) = std::fs::read_to_string(&candidate).await {
                if let Some(rest) = text.trim().strip_prefix("gitdir:") {
                    return Some(join_path(&cur, rest.trim()));
                }
            }
        }
        match cur.rfind(['/', '\\']) {
            Some(0) | None => break,
            Some(pos) => {
                if pos == 2 && cur.as_bytes().get(1) == Some(&b':') {
                    break;
                }
                cur.truncate(pos);
            }
        }
    }
    None
}

/// Parses `.git/HEAD` content into a branch name or detached short SHA.
pub fn parse_head_ref(head_contents: &str) -> String {
    let trimmed = head_contents.trim();
    if let Some(ref_path) = trimmed.strip_prefix("ref:") {
        let r = ref_path.trim();
        return r
            .strip_prefix("refs/heads/")
            .unwrap_or(r)
            .to_string();
    }
    trimmed.chars().take(12).collect()
}

/// Parses `.git/logs/HEAD` lines into concise reverse-chronological commit entries.
pub fn parse_reflog_lines(reflog: &str, limit: usize) -> Vec<String> {
    let mut entries = Vec::new();
    for line in reflog.lines().rev() {
        if entries.len() >= limit {
            break;
        }
        let (meta, msg) = match line.split_once('\t') {
            Some((m, msg)) => (m, msg.trim()),
            None => continue,
        };
        let mut cols = meta.split_whitespace();
        let _old = cols.next();
        let new_sha = cols.next().unwrap_or("0000000");
        let short_sha: String = new_sha.chars().take(8).collect();
        entries.push(format!("{short_sha} {msg}"));
    }
    entries
}

/// Produces a concise Git repository summary (`branch`, `HEAD`, recent commits)
/// using strictly async `std::fs` reads.
pub async fn inspect_repo(start_dir: &str, log_limit: usize) -> Vec<String> {
    let Some(git_dir) = find_git_dir(start_dir).await else {
        return vec![format!("Not a git repository: {start_dir}")];
    };
    let mut out = Vec::new();
    let head_path = join_path(&git_dir, "HEAD");
    let branch = match std::fs::read_to_string(&head_path).await {
        Ok(text) => parse_head_ref(&text),
        Err(_) => String::from("<unknown>"),
    };
    out.push(format!("Git repo: {git_dir}"));
    out.push(format!("Branch:   {branch}"));

    let log_path = join_path(&git_dir, "logs/HEAD");
    if let Ok(reflog) = std::fs::read_to_string(&log_path).await {
        let commits = parse_reflog_lines(&reflog, log_limit);
        if !commits.is_empty() {
            out.push(String::from("Recent activity:"));
            for c in commits {
                out.push(format!("  {c}"));
            }
        }
    }
    out
}

async fn run_git_subcommand(cwd: &str, args: &[&str]) -> Vec<String> {
    let owned: Vec<String> = args.iter().map(|s| (*s).to_string()).collect();
    let res = crate::git_builtin::run_git(cwd, &owned).await;
    let lines = res.combined_lines();
    if lines.is_empty() {
        vec![String::from("(clean)")]
    } else {
        lines
    }
}

/// Live repository badge info matching Go `kabibi/gitcore.RepoBadgeInfo`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RepoBadgeInfo {
    pub branch: String,
    pub added: usize,
    pub modified: usize,
    pub deleted: usize,
    pub loaded: bool,
    /// Top-level relative entry name -> change kind (`'A'`, `'M'`, `'R'`).
    pub entry_changes: Vec<(String, char)>,
}

/// Parses `git status --porcelain=v1` output into `RepoBadgeInfo` counts and
/// per-entry change markers.
pub fn parse_porcelain_status(branch: String, porcelain: &str) -> RepoBadgeInfo {
    let mut info = RepoBadgeInfo {
        branch,
        added: 0,
        modified: 0,
        deleted: 0,
        loaded: true,
        entry_changes: Vec::new(),
    };
    for line in porcelain.lines() {
        let bytes = line.as_bytes();
        if bytes.len() < 4 {
            continue;
        }
        let x = bytes[0] as char;
        let y = bytes[1] as char;
        let path_part = line[3..].trim();
        let entry_path = path_part
            .split(" -> ")
            .last()
            .unwrap_or(path_part)
            .trim_matches('"');
        let top_name = entry_path
            .split(['/', '\\'])
            .next()
            .unwrap_or(entry_path)
            .to_string();

        let kind = if x == '?' && y == '?' {
            info.added += 1;
            'A'
        } else if x == 'A' || y == 'A' {
            info.added += 1;
            'A'
        } else if x == 'D' || y == 'D' {
            info.deleted += 1;
            'D'
        } else if x == 'R' || y == 'R' {
            info.modified += 1;
            'R'
        } else if x != ' ' || y != ' ' {
            info.modified += 1;
            'M'
        } else {
            continue;
        };

        if kind != 'D' && !top_name.is_empty() {
            if let Some(existing) = info.entry_changes.iter_mut().find(|(n, _)| n == &top_name) {
                if existing.1 != 'M' {
                    existing.1 = kind;
                }
            } else {
                info.entry_changes.push((top_name, kind));
            }
        }
    }
    info
}

fn from_gitcore_badge(info: crate::gitcore::RepoBadgeInfo) -> RepoBadgeInfo {
    RepoBadgeInfo {
        branch: info.branch,
        added: info.added,
        modified: info.modified,
        deleted: info.deleted,
        loaded: info.loaded,
        entry_changes: info.entry_changes,
    }
}

/// Fast `.git/HEAD`-only placeholder (`loaded: false`) shown while full status is loading.
pub async fn quick_branch_placeholder(dir: &str) -> Option<RepoBadgeInfo> {
    let info = crate::gitcore::dir_status::quick_branch_placeholder(dir).await?;
    Some(from_gitcore_badge(info))
}

/// Computes live `.git` branch and working-tree change counts strictly asynchronously
/// using the embedded pure-Rust `gitcore` engine (zero external `git` subprocess).
pub async fn repo_badge_info(dir: &str) -> Option<RepoBadgeInfo> {
    let info = crate::gitcore::repo_badge_info(dir).await?;
    Some(from_gitcore_badge(info))
}

/// Cancellable variant of [`repo_badge_info`] for background pane refresh workers.
pub async fn repo_badge_info_cancellable<F: Fn() -> bool>(
    dir: &str,
    is_cancelled: F,
) -> Option<RepoBadgeInfo> {
    let info = crate::gitcore::dir_status::repo_badge_info_cancellable(dir, is_cancelled).await?;
    Some(from_gitcore_badge(info))
}

/// Dispatches `/git [log|status|diff|commit <msg>]` strictly asynchronously.
pub async fn handle_git_command(cwd: &str, arg1: &str, arg2: &str) -> Vec<String> {
    match arg1 {
        "" | "log" => inspect_repo(cwd, 12).await,
        "status" => {
            let mut out = inspect_repo(cwd, 3).await;
            out.push(String::from("--- working tree ---"));
            out.extend(run_git_subcommand(cwd, &["status", "--short", "-b"]).await);
            out
        }
        "diff" => run_git_subcommand(cwd, &["diff", "--stat"]).await,
        "commit" => {
            if arg2.trim().is_empty() {
                vec![String::from("Usage: /git commit <message>")]
            } else {
                run_git_subcommand(cwd, &["commit", "-m", arg2.trim()]).await
            }
        }
        other => vec![format!(
            "Unknown /git subcommand '{other}' (supported: log, status, diff, commit <msg>)"
        )],
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_parse_head_and_reflog() {
        assert_eq!(parse_head_ref("ref: refs/heads/main\n"), "main");
        assert_eq!(
            parse_head_ref("0123456789abcdef0123456789abcdef01234567\n"),
            "0123456789ab"
        );
        let sample = concat!(
            "00000000 111111112222 User <u@x> 1700000000 +0000\tcommit (initial): init\n",
            "11111111 abcdef012345 User <u@x> 1700000100 +0000\tcommit: add rustast\n",
        );
        let log = parse_reflog_lines(sample, 5);
        assert_eq!(
            log,
            vec![
                String::from("abcdef01 commit: add rustast"),
                String::from("11111111 commit (initial): init"),
            ]
        );
    }
}
