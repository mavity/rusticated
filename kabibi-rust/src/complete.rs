//! Cursor-aware command and path completion for `kabibi-rust`.
//!
//! Matches `kabibi/docs/shell.md` §3:
//! - Command-head completion over builtins, shell keywords, and known coreutils.
//! - Async filesystem path completion against the active directory.
//! - Monotonic generation counter (`gen`) so stale results are discarded.
//! - Renders into the single reserved footer row (`H_footer = 1`).

use std::fs::read_dir;

const COMMAND_CANDIDATES: &[&str] = &[
    "alias", "awk", "basename", "bash", "bg", "break", "cat", "cargo", "cd", "cdp", "chmod",
    "chown", "command", "continue", "cp", "curl", "cut", "date", "diff", "dirname", "dirs",
    "echo", "edit", "env", "eval", "exec", "exit", "export", "false", "fg", "find", "git", "go",
    "grep", "gzip", "hash", "head", "help", "id", "jobs", "kabibi", "kill", "ln", "local", "ls",
    "mkdir", "mv", "node", "popd", "printenv", "printf", "pushd", "pwd", "python", "python3",
    "quit", "read", "readlink", "readonly", "rm", "rmdir", "rustc", "sed", "seq", "set", "sh",
    "shift", "sleep", "sort", "source", "stat", "tail", "tar", "tee", "test", "touch", "tr",
    "trap", "true", "type", "umask", "unalias", "uname", "uniq", "unset", "wait", "wc", "web",
    "which", "whoami", "xargs", "yes",
];

/// Result of a completion request tied to a monotonic generation counter.
#[derive(Clone, Debug, Default)]
pub struct CompletionResult {
    /// Generation counter copied from the originating request.
    pub generation: u64,
    /// Start byte offset of the token being completed inside `input`.
    pub replace_start: usize,
    /// End byte offset of the token being completed inside `input`.
    pub replace_end: usize,
    /// Matching candidate strings (sorted).
    pub candidates: Vec<String>,
}

/// Computes completions for `input` at char cursor `cursor_chars` in `cwd`.
pub async fn complete(
    input: &str,
    cursor_chars: usize,
    cwd: &str,
    generation: u64,
) -> CompletionResult {
    let cursor_byte = input
        .char_indices()
        .nth(cursor_chars)
        .map(|(i, _)| i)
        .unwrap_or(input.len());
    let before = &input[..cursor_byte];
    let token_start = before
        .rfind(|c: char| c.is_whitespace() || matches!(c, '|' | '&' | ';'))
        .map(|i| i + before[i..].chars().next().map(char::len_utf8).unwrap_or(1))
        .unwrap_or(0);
    let prefix = &before[token_start..];
    let is_cmd_head = before[..token_start].trim().is_empty()
        || before[..token_start].trim_end().ends_with('|')
        || before[..token_start].trim_end().ends_with("&&")
        || before[..token_start].trim_end().ends_with("||")
        || before[..token_start].trim_end().ends_with(';');

    let mut candidates = Vec::new();
    if is_cmd_head && !prefix.contains('/') && !prefix.contains('\\') {
        for &cmd in COMMAND_CANDIDATES {
            if cmd.starts_with(prefix) {
                candidates.push(cmd.to_string());
            }
        }
    }

    // Complete file/directory paths in `cwd` (or under an explicit parent prefix).
    let (search_dir, dir_prefix, name_prefix) = match prefix.rfind(['/', '\\']) {
        Some(pos) => {
            let parent = &prefix[..=pos];
            let resolved = if parent.starts_with('/') || (parent.len() >= 2 && parent.as_bytes()[1] == b':') {
                parent.to_string()
            } else {
                format!("{}/{}", cwd.trim_end_matches(['/', '\\']), parent)
            };
            (resolved, parent, &prefix[pos + 1..])
        }
        None => (cwd.to_string(), "", prefix),
    };

    if let Ok(entries) = read_dir(&search_dir).await {
        for entry in entries {
            let Ok(entry) = entry else { continue };
            let name = entry.file_name();
            if name.starts_with(name_prefix) {
                let is_dir = entry.metadata().map(|m| m.is_dir()).unwrap_or(false);
                let suffix = if is_dir { "/" } else { "" };
                candidates.push(format!("{dir_prefix}{name}{suffix}"));
            }
        }
    }

    candidates.sort();
    candidates.dedup();

    CompletionResult {
        generation,
        replace_start: token_start,
        replace_end: cursor_byte,
        candidates,
    }
}

/// Formats completion candidates to fit cleanly inside the single reserved footer row.
pub fn format_footer_candidates(candidates: &[String], max_width: usize) -> String {
    if candidates.is_empty() {
        return String::new();
    }
    let mut out = String::from(" ");
    for (i, c) in candidates.iter().enumerate() {
        let sep = if i == 0 { "" } else { "  " };
        if out.chars().count() + sep.len() + c.chars().count() + 1 > max_width {
            if out.len() + 2 <= max_width {
                out.push_str(" …");
            }
            break;
        }
        out.push_str(sep);
        out.push_str(c);
    }
    out
}

/// Computes the longest common prefix of all `candidates`.
pub fn common_prefix(candidates: &[String]) -> String {
    let Some(first) = candidates.first() else {
        return String::new();
    };
    let mut prefix = first.clone();
    for c in &candidates[1..] {
        let mut len = 0usize;
        for (a, b) in prefix.chars().zip(c.chars()) {
            if a == b {
                len += a.len_utf8();
            } else {
                break;
            }
        }
        prefix.truncate(len);
        if prefix.is_empty() {
            break;
        }
    }
    prefix
}
