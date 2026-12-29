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
        });
    }
}
