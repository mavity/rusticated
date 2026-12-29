//! Pre-execution 3-way input classifier matching `kabibi/docs/shell.md`.
//!
//! Routes interactive and piped prompt lines before execution:
//! - `Empty`: whitespace or comment lines only.
//! - `Builtin`: standalone lifecycle builtins (`exit`, `quit`, `help`).
//! - `Incomplete`: syntactically incomplete shell input *with* a shell head
//!   (prose like `What's the largest file?` routes to `Ai`, never shell continuation).
//! - `Shell`: complete POSIX/Bash command, assignment, compound form, or coreutil.
//! - `Ai`: unresolved natural-language input (when AI is enabled).

/// Classification outcome for a prompt buffer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InputRoute {
    /// Whitespace or comments only.
    Empty,
    /// Standalone lifecycle builtin (`exit`, `quit`, `help`).
    Builtin,
    /// Incomplete shell command requiring multiline continuation.
    Incomplete,
    /// Complete shell command / script.
    Shell,
    /// Natural-language request routed to AI.
    Ai,
}

/// Classifies `input` according to the `kabibi/docs/shell.md` decision matrix.
pub fn classify_input(input: &str, disable_ai: bool) -> InputRoute {
    let trimmed = input.trim();
    if trimmed.is_empty() || trimmed.starts_with('#') {
        return InputRoute::Empty;
    }

    let first = first_word(trimmed);
    if matches!(first, "exit" | "quit" | "help")
        && trimmed.split_whitespace().count() == 1
        && !is_incomplete_shell(trimmed)
    {
        return InputRoute::Builtin;
    }

    let shell_head = has_shell_head(trimmed, first);
    if shell_head && is_incomplete_shell(trimmed) {
        return InputRoute::Incomplete;
    }

    if shell_head {
        return InputRoute::Shell;
    }

    if disable_ai {
        InputRoute::Shell
    } else {
        InputRoute::Ai
    }
}

/// Returns `true` if `trimmed` begins with a recognizable shell head:
/// keyword, pure assignment, redirection, builtin, coreutil, path executable,
/// or shell wrapper.
pub fn has_shell_head(trimmed: &str, first: &str) -> bool {
    if first.is_empty() {
        return false;
    }
    if is_shell_keyword(first)
        || is_posix_builtin(first)
        || is_known_coreutil(first)
        || is_assignment(first)
    {
        return true;
    }
    if trimmed.starts_with('/')
        || trimmed.starts_with("./")
        || trimmed.starts_with("../")
        || trimmed.starts_with('$')
        || trimmed.starts_with('(')
        || trimmed.starts_with('{')
        || trimmed.starts_with('[')
        || trimmed.starts_with('!')
        || trimmed.starts_with('>')
        || trimmed.starts_with('<')
    {
        return true;
    }
    if first.contains('/') || first.ends_with(".sh") || first.ends_with(".exe") {
        return true;
    }
    false
}

/// Returns `true` if `input` has unclosed quotes, an unescaped trailing `\`,
/// a trailing pipe/logical operator, or unclosed compound blocks.
pub fn is_incomplete_shell(input: &str) -> bool {
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;
    let mut paren_depth: i32 = 0;
    let mut brace_depth: i32 = 0;
    let mut block_depth: i32 = 0;

    let chars: Vec<char> = input.chars().collect();
    for &ch in &chars {
        if escaped {
            escaped = false;
            continue;
        }
        if ch == '\\' && !in_single {
            escaped = true;
            continue;
        }
        if ch == '\'' && !in_double {
            in_single = !in_single;
            continue;
        }
        if ch == '"' && !in_single {
            in_double = !in_double;
            continue;
        }
        if !in_single && !in_double {
            match ch {
                '(' => paren_depth += 1,
                ')' => paren_depth -= 1,
                '{' => brace_depth += 1,
                '}' => brace_depth -= 1,
                _ => {}
            }
        }
    }

    if in_single || in_double || escaped || paren_depth > 0 || brace_depth > 0 {
        return true;
    }

    let trimmed = input.trim_end();
    if trimmed.ends_with('|')
        || trimmed.ends_with("&&")
        || trimmed.ends_with("||")
        || trimmed.ends_with("then")
        || trimmed.ends_with("do")
        || trimmed.ends_with("else")
        || trimmed.ends_with("elif")
    {
        return true;
    }

    for word in split_shell_words(trimmed) {
        match word {
            "if" | "for" | "while" | "until" | "case" => block_depth += 1,
            "fi" | "done" | "esac" => block_depth -= 1,
            _ => {}
        }
    }
    block_depth > 0
}

fn first_word(s: &str) -> &str {
    s.split(|c: char| c.is_whitespace() || c == ';' || c == '|' || c == '&')
        .next()
        .unwrap_or("")
}

fn split_shell_words(s: &str) -> impl Iterator<Item = &str> {
    s.split(|c: char| c.is_whitespace() || matches!(c, ';' | '|' | '&' | '(' | ')'))
        .filter(|w| !w.is_empty())
}

fn is_assignment(word: &str) -> bool {
    let Some((lhs, _)) = word.split_once('=') else {
        return false;
    };
    !lhs.is_empty()
        && lhs
            .chars()
            .next()
            .map(|c| c.is_ascii_alphabetic() || c == '_')
            .unwrap_or(false)
        && lhs.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
}

fn is_shell_keyword(word: &str) -> bool {
    matches!(
        word,
        "if" | "for"
            | "while"
            | "until"
            | "case"
            | "select"
            | "function"
            | "time"
            | "coproc"
            | "[["
            | "(("
    )
}

fn is_posix_builtin(word: &str) -> bool {
    matches!(
        word,
        "cd" | "pwd"
            | "echo"
            | "printf"
            | "export"
            | "unset"
            | "local"
            | "readonly"
            | "set"
            | "shift"
            | "source"
            | "."
            | "eval"
            | "exec"
            | "return"
            | "break"
            | "continue"
            | "test"
            | "["
            | "true"
            | "false"
            | "read"
            | "alias"
            | "unalias"
            | "type"
            | "which"
            | "command"
            | "trap"
            | "umask"
            | "wait"
            | "kill"
            | "jobs"
            | "bg"
            | "fg"
            | "pushd"
            | "popd"
            | "dirs"
            | "hash"
            | "sh"
            | "bash"
            | "kabibi"
    )
}

fn is_known_coreutil(word: &str) -> bool {
    matches!(
        word,
        "ls" | "cat"
            | "cp"
            | "mv"
            | "rm"
            | "mkdir"
            | "rmdir"
            | "touch"
            | "ln"
            | "chmod"
            | "chown"
            | "stat"
            | "readlink"
            | "dirname"
            | "basename"
            | "head"
            | "tail"
            | "wc"
            | "grep"
            | "sed"
            | "awk"
            | "find"
            | "sort"
            | "uniq"
            | "tr"
            | "cut"
            | "tee"
            | "xargs"
            | "env"
            | "printenv"
            | "date"
            | "sleep"
            | "seq"
            | "yes"
            | "uname"
            | "id"
            | "whoami"
            | "git"
            | "cargo"
            | "rustc"
            | "go"
            | "node"
            | "python"
            | "python3"
            | "web"
            | "cdp"
            | "ai"
            | "edit"
            | "curl"
            | "tar"
            | "gzip"
            | "diff"
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_classify_routes() {
        assert_eq!(classify_input("", false), InputRoute::Empty);
        assert_eq!(classify_input("   # comment", false), InputRoute::Empty);
        assert_eq!(classify_input("exit", false), InputRoute::Builtin);
        assert_eq!(classify_input("quit", false), InputRoute::Builtin);
        assert_eq!(classify_input("ls -la", false), InputRoute::Shell);
        assert_eq!(classify_input("FOO=bar", false), InputRoute::Shell);
        assert_eq!(classify_input("./script.sh", false), InputRoute::Shell);
        assert_eq!(classify_input("echo \"hello", false), InputRoute::Incomplete);
        assert_eq!(classify_input("if true; then", false), InputRoute::Incomplete);
        assert_eq!(classify_input("ls |", false), InputRoute::Incomplete);
        assert_eq!(classify_input("echo hi \\", false), InputRoute::Incomplete);
        // Natural-language prose with apostrophe must route to AI, NOT shell continuation.
        assert_eq!(
            classify_input("What's the largest file?", false),
            InputRoute::Ai
        );
        assert_eq!(
            classify_input("Name a bridge in Paris", false),
            InputRoute::Ai
        );
        assert_eq!(
            classify_input("Name a bridge in Paris", true),
            InputRoute::Shell
        );
    }
}
