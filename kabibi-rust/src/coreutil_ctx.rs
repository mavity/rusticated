//! Live in-process coreutils execution bridge backed by `rustast`-rewritten
//! `kabibi-coreutils` (`&CoreutilCtx` + typed `CoreutilExit`).

#[allow(unused_imports)]
pub use kabibi_coreutils::{CoreutilCtx, CoreutilExit, SUPPORTED_COMMANDS, dispatch};

/// Executes a `rustast`-coloured in-process coreutil against `ctx`, catching typed
/// `CoreutilExit(code)` returns without terminating the host process.
pub async fn run_in_process(ctx: &CoreutilCtx, name: &str, argv: &[String]) -> Option<i32> {
    match dispatch(ctx, name, argv).await {
        Ok(code) => code,
        Err(CoreutilExit(code)) => Some(code),
    }
}

/// Result of executing an in-process coreutils/`git_builtin` pipeline or redirection.
#[derive(Clone, Debug)]
pub struct PipelineOutcome {
    pub stdout: String,
    pub stderr: String,
    pub exit_code: i32,
    pub mutated_fs: bool,
    pub page_output: bool,
}

#[derive(Clone, Debug)]
enum RedirOut {
    None,
    Truncate(String),
    Append(String),
}

fn split_simple_words(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut quote: Option<char> = None;
    for ch in s.chars() {
        if let Some(q) = quote {
            if ch == q {
                quote = None;
            } else {
                cur.push(ch);
            }
        } else if ch == '\'' || ch == '"' {
            quote = Some(ch);
        } else if ch.is_whitespace() {
            if !cur.is_empty() {
                out.push(core::mem::take(&mut cur));
            }
        } else {
            cur.push(ch);
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

/// Attempts to execute a pipeline (`a | b | c`) or redirection (`< in`, `> out`, `>> out`)
/// entirely in-process when every stage is a supported coreutil, `git`, or `more`.
/// Returns `None` if the line uses unsupported shell constructs (`;`, `&`, `$`, `` ` ``, `(`)
/// or external binaries, so `/bin/sh` handles it instead.
pub async fn try_run_in_process_pipeline(
    line: &str,
    cwd: &str,
    env: &std::collections::HashMap<String, String>,
    term_cols: usize,
    term_rows: usize,
    is_tty: bool,
) -> Option<PipelineOutcome> {
    if line.contains([';', '&', '$', '`', '(', ')', '*', '?']) {
        return None;
    }
    let raw_stages: Vec<&str> = line.split('|').map(|s| s.trim()).collect();
    if raw_stages.is_empty() || raw_stages.iter().any(|s| s.is_empty()) {
        return None;
    }

    // Parse each stage's words and optional `<`, `>`, `>>` redirections.
    let mut stages: Vec<(String, Vec<String>, Option<String>, RedirOut)> = Vec::new();
    let mut page_output = false;
    for (idx, raw) in raw_stages.iter().enumerate() {
        let words = split_simple_words(raw);
        if words.is_empty() {
            return None;
        }
        let mut argv = Vec::new();
        let mut redir_in: Option<String> = None;
        let mut redir_out = RedirOut::None;
        let mut i = 0usize;
        while i < words.len() {
            match words[i].as_str() {
                "<" if i + 1 < words.len() => {
                    redir_in = Some(words[i + 1].clone());
                    i += 2;
                }
                ">" if i + 1 < words.len() => {
                    redir_out = RedirOut::Truncate(words[i + 1].clone());
                    i += 2;
                }
                ">>" if i + 1 < words.len() => {
                    redir_out = RedirOut::Append(words[i + 1].clone());
                    i += 2;
                }
                _ => {
                    argv.push(words[i].clone());
                    i += 1;
                }
            }
        }
        if argv.is_empty() {
            return None;
        }
        let cmd = argv.remove(0);
        if cmd == "more" && idx + 1 == raw_stages.len() {
            page_output = true;
            if !argv.is_empty() {
                // `more <file>` -> treat as `cat <file>` with `page_output = true`
                stages.push((String::from("cat"), argv, redir_in, redir_out));
            }
            continue;
        }
        if cmd != "git" && !SUPPORTED_COMMANDS.contains(&cmd.as_str()) {
            return None;
        }
        stages.push((cmd, argv, redir_in, redir_out));
    }

    if stages.is_empty() {
        return None;
    }

    let mut pipe_bytes: Vec<u8> = Vec::new();
    let mut stderr_all = String::new();
    let mut exit_code = 0i32;
    let mut mutated_fs = false;
    let total = stages.len();

    for (idx, (cmd, argv, redir_in, redir_out)) in stages.into_iter().enumerate() {
        let is_last = idx + 1 == total;
        let stdout_tty = is_tty && is_last && matches!(redir_out, RedirOut::None);
        if let Some(in_path) = redir_in {
            let full = resolve_rel(cwd, &in_path);
            match std::fs::read(&full).await {
                Ok(b) => pipe_bytes = b,
                Err(e) => {
                    stderr_all.push_str(&format!("{in_path}: {e}\n"));
                    return Some(PipelineOutcome {
                        stdout: String::new(),
                        stderr: stderr_all,
                        exit_code: 1,
                        mutated_fs,
                        page_output: false,
                    });
                }
            }
        }

        let (stage_out, stage_err, code) = if cmd == "git" {
            let res = crate::git_builtin::run_git(cwd, &argv).await;
            let colorize = stdout_tty
                && env.get("NO_COLOR").map(|v| v.is_empty()).unwrap_or(true)
                && env.get("TERM").map(|v| v != "dumb").unwrap_or(true);
            let out = if colorize {
                let sub = argv.first().map(|s| s.as_str()).unwrap_or("");
                crate::git_builtin::colorize_git_output(sub, &res.stdout)
            } else {
                res.stdout
            };
            mutated_fs = true;
            (out.into_bytes(), res.stderr, res.exit_code)
        } else {
            if matches!(cmd.as_str(), "mkdir" | "rm" | "cp" | "mv" | "touch") {
                mutated_fs = true;
            }
            let ctx = CoreutilCtx::new(argv.clone(), cwd, env.clone()).with_tty(
                is_tty && idx == 0 && pipe_bytes.is_empty(),
                stdout_tty,
                is_tty,
                term_cols,
                term_rows,
            );
            if !pipe_bytes.is_empty() {
                ctx.set_stdin(core::mem::take(&mut pipe_bytes));
            }
            let code = run_in_process(&ctx, &cmd, &argv).await.unwrap_or(127);
            let err_s = String::from_utf8_lossy(&ctx.take_stderr()).into_owned();
            (ctx.take_stdout(), err_s, code)
        };

        stderr_all.push_str(&stage_err);
        exit_code = code;

        match redir_out {
            RedirOut::None => {
                pipe_bytes = stage_out;
            }
            RedirOut::Truncate(path) => {
                let full = resolve_rel(cwd, &path);
                if let Err(e) = std::fs::write(&full, &stage_out).await {
                    stderr_all.push_str(&format!("{path}: {e}\n"));
                    exit_code = 1;
                }
                mutated_fs = true;
                pipe_bytes = Vec::new();
            }
            RedirOut::Append(path) => {
                let full = resolve_rel(cwd, &path);
                let mut existing = std::fs::read(&full).await.unwrap_or_default();
                existing.extend_from_slice(&stage_out);
                if let Err(e) = std::fs::write(&full, &existing).await {
                    stderr_all.push_str(&format!("{path}: {e}\n"));
                    exit_code = 1;
                }
                mutated_fs = true;
                pipe_bytes = Vec::new();
            }
        }
    }

    Some(PipelineOutcome {
        stdout: String::from_utf8_lossy(&pipe_bytes).into_owned(),
        stderr: stderr_all,
        exit_code,
        mutated_fs,
        page_output,
    })
}

fn resolve_rel(cwd: &str, path: &str) -> String {
    if path.starts_with('/') || path.starts_with('\\') || (path.len() >= 2 && path.as_bytes()[1] == b':') {
        path.to_string()
    } else {
        crate::file_ops::join_path(cwd, path)
    }
}

/// If `cmd` is a simple, shell-metacharacter-free invocation of a supported in-process
/// coreutil, returns `(cmd_name, args)`. Otherwise returns `None` so Hourglass `/bin/sh`
/// handles pipelines, redirections, quoting, and variable expansion.
pub fn parse_simple_coreutil(cmd: &str) -> Option<(String, Vec<String>)> {
    if cmd.contains(['|', '>', '<', ';', '&', '$', '`', '"', '\'', '\\', '(', ')', '*', '?']) {
        return None;
    }
    let mut parts = cmd.split_whitespace();
    let name = parts.next()?;
    if !SUPPORTED_COMMANDS.contains(&name) {
        return None;
    }
    let args: Vec<String> = parts.map(ToString::to_string).collect();
    Some((name.to_string(), args))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    #[test]
    fn test_coreutils_double_invocation_subshell_isolation_and_typed_exit() {
        std::spawn!(async {
            let mut env = HashMap::new();
            env.insert(String::from("GREETING"), String::from("hello"));
            let parent = CoreutilCtx::new(Vec::new(), "/workspace", env);

            // Double invocation: echo twice with distinct args must not leak state.
            let c1 = run_in_process(&parent, "echo", &[String::from("alpha"), String::from("beta")]).await;
            assert_eq!(c1, Some(0));
            assert_eq!(String::from_utf8_lossy(&parent.take_stdout()), "alpha beta\n");

            let c2 = run_in_process(&parent, "echo", &[String::from("-n"), String::from("gamma")]).await;
            assert_eq!(c2, Some(0));
            assert_eq!(String::from_utf8_lossy(&parent.take_stdout()), "gamma");

            // Subshell isolation: child mutates cwd & env without touching parent.
            let child = parent.fork_snapshot(Vec::new());
            let _ = child.set_current_dir("/workspace/sub");
            child.set_var("GREETING", "subshell");

            assert_eq!(run_in_process(&child, "pwd", &[]).await, Some(0));
            assert_eq!(String::from_utf8_lossy(&child.take_stdout()), "/workspace/sub\n");

            assert_eq!(run_in_process(&parent, "pwd", &[]).await, Some(0));
            assert_eq!(String::from_utf8_lossy(&parent.take_stdout()), "/workspace\n");

            assert_eq!(run_in_process(&child, "env", &[String::from("GREETING")]).await, Some(0));
            assert_eq!(String::from_utf8_lossy(&child.take_stdout()), "subshell\n");

            assert_eq!(run_in_process(&parent, "env", &[String::from("GREETING")]).await, Some(0));
            assert_eq!(String::from_utf8_lossy(&parent.take_stdout()), "hello\n");

            // Typed CoreutilExit: `std::process::exit(1)` inside `env MISSING` returns `Some(1)`
            // cleanly without aborting the process.
            assert_eq!(
                run_in_process(&parent, "env", &[String::from("NO_SUCH_VAR")]).await,
                Some(1)
            );

            // Pure string utilities rewritten via rustast.
            assert_eq!(
                run_in_process(&parent, "tr", &[String::from("abc"), String::from("XYZ"), String::from("cab")]).await,
                Some(0)
            );
            assert_eq!(String::from_utf8_lossy(&parent.take_stdout()), "ZXY\n");

            assert_eq!(
                run_in_process(&parent, "basename", &[String::from("/a/b/file.rs"), String::from(".rs")]).await,
                Some(0)
            );
            assert_eq!(String::from_utf8_lossy(&parent.take_stdout()), "file\n");

            assert_eq!(
                run_in_process(&parent, "dirname", &[String::from("/a/b/file.rs")]).await,
                Some(0)
            );
            assert_eq!(String::from_utf8_lossy(&parent.take_stdout()), "/a/b\n");

            // TTY detection: non-TTY vs attached TTY
            assert_eq!(run_in_process(&parent, "tty", &[]).await, Some(1));
            assert_eq!(String::from_utf8_lossy(&parent.take_stdout()), "not a tty\n");

            let tty_ctx = CoreutilCtx::new(Vec::new(), "/workspace", HashMap::new())
                .with_tty(true, true, true, 100, 30);
            assert_eq!(run_in_process(&tty_ctx, "tty", &[]).await, Some(0));
            assert_eq!(String::from_utf8_lossy(&tty_ctx.take_stdout()), "/dev/tty\n");

            // Stdin fallback: cat, wc, tr, and colorized grep on TTY vs plain when piped
            tty_ctx.set_stdin(b"hello world\nfoo bar\n".to_vec());
            assert_eq!(run_in_process(&tty_ctx, "cat", &[]).await, Some(0));
            assert_eq!(
                String::from_utf8_lossy(&tty_ctx.take_stdout()),
                "hello world\nfoo bar\n"
            );

            tty_ctx.set_stdin(b"alpha\nbeta match\ngamma\n".to_vec());
            assert_eq!(
                run_in_process(&tty_ctx, "grep", &[String::from("match")]).await,
                Some(0)
            );
            let grep_tty_out = String::from_utf8_lossy(&tty_ctx.take_stdout()).into_owned();
            assert!(
                grep_tty_out.contains("\x1b[1;31mmatch\x1b[0m"),
                "expected ANSI highlight on TTY grep, got: {grep_tty_out:?}"
            );

            parent.set_stdin(b"alpha\nbeta match\ngamma\n".to_vec());
            assert_eq!(
                run_in_process(&parent, "grep", &[String::from("match")]).await,
                Some(0)
            );
            assert_eq!(
                String::from_utf8_lossy(&parent.take_stdout()),
                "beta match\n"
            );

            parent.set_stdin(b"cab".to_vec());
            assert_eq!(
                run_in_process(&parent, "tr", &[String::from("abc"), String::from("XYZ")]).await,
                Some(0)
            );
            assert_eq!(String::from_utf8_lossy(&parent.take_stdout()), "ZXY");

            // Expanded coreutils: sed, which, xargs, readlink
            parent.set_stdin(b"foo bar foo\n".to_vec());
            assert_eq!(
                run_in_process(&parent, "sed", &[String::from("s/foo/baz/g")]).await,
                Some(0)
            );
            assert_eq!(
                String::from_utf8_lossy(&parent.take_stdout()),
                "baz bar baz\n"
            );

            assert_eq!(
                run_in_process(&parent, "which", &[String::from("ls")]).await,
                Some(0)
            );
            assert_eq!(
                String::from_utf8_lossy(&parent.take_stdout()),
                "kabibi-builtin:ls\n"
            );

            parent.set_stdin(b"one two three".to_vec());
            assert_eq!(
                run_in_process(&parent, "xargs", &[String::from("-n"), String::from("2"), String::from("echo")]).await,
                Some(0)
            );
            assert_eq!(
                String::from_utf8_lossy(&parent.take_stdout()),
                "one two\nthree\n"
            );

            assert_eq!(
                run_in_process(&parent, "readlink", &[String::from("-f"), String::from("a/../b")]).await,
                Some(0)
            );
            assert_eq!(
                String::from_utf8_lossy(&parent.take_stdout()),
                "/workspace/b\n"
            );
        });
    }
}
