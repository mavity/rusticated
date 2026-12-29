//! Thin async supervisor wiring `Host<AppWidget>`, strictly async TTY I/O,
//! persistent Hourglass `/bin/sh` session, `rustast` coreutils, live Git status,
//! and the async `rustls` AI client.

use std::io::{AsyncRead, AsyncWrite};
use std::tty::{Tty, disable_raw_mode, enable_raw_mode, size, stderr, stdin, stdout};

mod ai;
mod classifier;
mod cli;
mod complete;
mod coreutil_ctx;
mod editor;
mod file_ops;
mod git;
mod git_builtin;
mod gitcore;
mod shell;
mod ui;

use classifier::{InputRoute, classify_input};
use cli::CliAction;
use editor::Editor;
use shell::{JobTable, ShellSession, ShellStep};
use ui::{AppEffect, AppWidget, BlockKind, BlockStatus, Host, HostHandle, PaneEntry, decode_events};

struct RawModeGuard;

impl RawModeGuard {
    fn new() -> Self {
        let _ = enable_raw_mode();
        Self
    }
}

impl Drop for RawModeGuard {
    fn drop(&mut self) {
        let _ = disable_raw_mode();
    }
}

fn main() {
    std::spawn!(async_main());
}

async fn async_main() {
    let args: Vec<String> = std::env::args().collect();
    let cfg = match cli::parse_args(&args) {
        Ok(c) => c,
        Err(msg) => {
            let mut err = stderr();
            let line = format!("kabibi-rust: {msg}\n");
            cli::write_tty_all(&mut err, line.as_bytes()).await;
            std::process::exit(2);
        }
    };

    if cfg.verbose {
        let mut err = stderr();
        let msg = format!("[kabibi-rust] CLI parse begin: {:?}\n", cfg.action);
        cli::write_tty_all(&mut err, msg.as_bytes()).await;
    }

    match cfg.action {
        CliAction::Version => {
            let mut out = stdout();
            let line = format!("Kabibi {} (rust)\n", cli::VERSION);
            cli::write_tty_all(&mut out, line.as_bytes()).await;
            std::process::exit(0);
        }
        CliAction::Help => {
            let mut out = stdout();
            cli::write_tty_all(&mut out, cli::help_text().as_bytes()).await;
            std::process::exit(0);
        }
        CliAction::Command(cmd) => {
            let code = cli::run_command_batch(&cmd).await;
            std::process::exit(code);
        }
        CliAction::Script(script) => {
            let code = cli::run_command_batch(&script).await;
            std::process::exit(code);
        }
        CliAction::Piped => {
            let code = cli::run_piped_stdin(cfg.verbose, cfg.disable_ai).await;
            std::process::exit(code);
        }
        CliAction::Edit(path) => {
            run_tui(cfg.disable_ai, Some(path)).await;
            std::process::exit(0);
        }
        CliAction::Tui => {
            run_tui(cfg.disable_ai, None).await;
            std::process::exit(0);
        }
    }
}

async fn write_all(out: &mut Tty, data: &[u8]) {
    let mut off = 0usize;
    while off < data.len() {
        let chunk = data[off..].to_vec();
        let (res, _) = out.write(chunk).await;
        match res {
            Ok(0) | Err(_) => break,
            Ok(n) => off += n,
        }
    }
}

/// Formats a Unix epoch timestamp in nanoseconds as `DD.MM.YYYY HH:MM:SS` (UTC).
fn format_epoch_ns(ns: i64) -> String {
    if ns <= 0 {
        return String::new();
    }
    let total_secs = (ns / 1_000_000_000) as i64;
    let days = total_secs.div_euclid(86_400);
    let secs_of_day = total_secs.rem_euclid(86_400);
    let hour = secs_of_day / 3_600;
    let minute = (secs_of_day % 3_600) / 60;
    let second = secs_of_day % 60;
    // Howard Hinnant's civil_from_days algorithm (exact Gregorian calendar math).
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{d:02}.{m:02}.{year:04} {hour:02}:{minute:02}:{second:02}")
}

/// Loads directory entries strictly asynchronously using `std::fs::read_dir` + `metadata`
/// (real `mode()` and `modified_ns()` timestamps).
async fn load_dir_entries(dir: &str) -> Vec<PaneEntry> {
    let mut entries = vec![PaneEntry::parent_dir()];
    let Ok(mut rd) = std::fs::read_dir(dir).await else {
        return entries;
    };
    let mut dirs = Vec::new();
    let mut files = Vec::new();
    while let Some(Ok(ent)) = rd.next() {
        let name = ent.file_name().to_string();
        if name == "." || name == ".." {
            continue;
        }
        let full = file_ops::join_path(dir, &name);
        let (is_dir, size, mode, mod_time_str, meta_loaded) = match std::fs::metadata(&full).await {
            Ok(m) => {
                let d = m.is_dir();
                let sz = if d { 0 } else { m.len() };
                let raw_mode = m.mode();
                let perm = if (raw_mode & 0o777) != 0 {
                    raw_mode & 0o777
                } else if d {
                    0o755
                } else if name.ends_with(".sh")
                    || name.ends_with(".exe")
                    || name.ends_with(".bat")
                    || name.ends_with(".cmd")
                {
                    0o755
                } else {
                    0o644
                };
                let ts = format_epoch_ns(m.modified_ns());
                (d, sz, perm, ts, true)
            }
            Err(_) => {
                let d = ent.file_type().map(|ft| ft.is_dir()).unwrap_or(false);
                (d, 0, if d { 0o755 } else { 0o644 }, String::new(), false)
            }
        };
        let is_exec = !is_dir && (mode & 0o111) != 0;
        let item = PaneEntry {
            name,
            is_dir,
            is_exec,
            size,
            mode,
            meta_loaded,
            mod_time_str,
            selected: false,
            git_change: None,
            git_badge: None,
        };
        if is_dir {
            dirs.push(item);
        } else {
            files.push(item);
        }
    }
    dirs.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    files.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    entries.extend(dirs);
    entries.extend(files);
    entries
}

async fn refresh_pane_and_git(app: &mut AppWidget, pane: usize, dir: &str) {
    let entries = load_dir_entries(dir).await;
    app.set_pane_entries(pane, dir, entries);
    if let Some(info) = git::repo_badge_info(dir).await {
        app.apply_git_badge(dir, &info);
    }
}

async fn run_tui(disable_ai: bool, initial_edit_path: Option<String>) {
    let _raw_guard = RawModeGuard::new();

    let mut out = stdout();
    let mut input = stdin();
    let mut size_stream = size();

    let (mut width, mut height) = size_stream.next().await;
    let cwd = std::env::current_dir()
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|_| String::from("."));

    let handle = HostHandle::new();
    let mut app_widget = AppWidget::new(&cwd, disable_ai, false, None);
    if let Some(path) = initial_edit_path {
        app_widget.editor = Some(Editor::open(path, true).await);
    } else {
        refresh_pane_and_git(&mut app_widget, 0, &cwd).await;
        let left_clone = app_widget.panels.left.items.clone();
        app_widget.set_pane_entries(1, &cwd, left_clone);
    }

    let mut host = Host::new(app_widget, handle);
    let mut shell_session = ShellSession::new();
    let mut jobs = JobTable::new();
    let mut active_block_id: Option<u64> = None;
    let mut active_sentinel = String::new();
    let mut active_cmd_text = String::new();
    let mut ai_config = ai::ModelConfig::default();
    let mut ai_history: Vec<(String, String)> = Vec::new();
    let mut completion_gen: u64 = 0;

    // Emit startup terminal modes + initial humble-stack frame.
    let mut init_bytes = String::from(host.startup_sequence());
    init_bytes.push_str(&host.run_frame(width as usize, height as usize));
    write_all(&mut out, init_bytes.as_bytes()).await;

    let mut should_quit = false;
    while !should_quit && !host.handle.is_stopped() {
        let mut needs_redraw = false;

        if let Some(block_id) = active_block_id {
            // Active shell command running: race stdin and streaming shell output.
            let mut line_buf: Vec<String> = Vec::new();
            let in_buf = Vec::with_capacity(256);
            let step = std::rt::select(
                input.read(in_buf),
                shell_session.poll_output(&active_sentinel, &mut line_buf),
            )
            .await;

            match step {
                std::rt::Either::Left((Ok(0), _)) | std::rt::Either::Left((Err(_), _)) => break,
                std::rt::Either::Left((Ok(n), buf)) => {
                    for ev in decode_events(&buf[..n]) {
                        if host.handle_event(&ev) {
                            needs_redraw = true;
                        }
                    }
                }
                std::rt::Either::Right(ShellStep::Output) => {
                    for line in line_buf {
                        host.root.shell.append_output(block_id, &line);
                        host.root.shell.append_output(block_id, "\n");
                    }
                    needs_redraw = true;
                }
                std::rt::Either::Right(ShellStep::Done {
                    exit_code,
                    cwd: new_cwd,
                }) => {
                    for line in line_buf {
                        host.root.shell.append_output(block_id, &line);
                        host.root.shell.append_output(block_id, "\n");
                    }
                    host.root.shell.finish_block(block_id, exit_code);
                    host.root.shell.running = false;
                    active_block_id = None;
                    active_sentinel.clear();
                    if let Some(nc) = new_cwd {
                        host.root.shell.set_cwd(&nc);
                        let active_pane = host.root.panels.active_pane;
                        refresh_pane_and_git(&mut host.root, active_pane, &nc).await;
                    }
                    needs_redraw = true;
                }
                std::rt::Either::Right(ShellStep::Eof) => {
                    host.root.shell.finish_block(block_id, 1);
                    host.root.shell.running = false;
                    active_block_id = None;
                    active_sentinel.clear();
                    needs_redraw = true;
                }
            }
        } else {
            // Idle: race stdin and resize.
            let in_buf = Vec::with_capacity(256);
            let res = std::rt::select(input.read(in_buf), size_stream.next()).await;

            match res {
                std::rt::Either::Left((Ok(0), _)) | std::rt::Either::Left((Err(_), _)) => break,
                std::rt::Either::Left((Ok(n), buf)) => {
                    for ev in decode_events(&buf[..n]) {
                        if host.handle_event(&ev) {
                            needs_redraw = true;
                        }
                    }
                }
                std::rt::Either::Right((nw, nh)) => {
                    width = nw;
                    height = nh;
                    needs_redraw = true;
                }
            }
        }

        // Process pending AppEffects emitted by the widget tree.
        let effects = host.root.drain_effects();
        for effect in effects {
            needs_redraw = true;
            match effect {
                AppEffect::Exit => {
                    should_quit = true;
                }
                AppEffect::InterruptShell => {
                    if let Some(bid) = active_block_id.take() {
                        shell_session = ShellSession::new();
                        active_sentinel.clear();
                        host.root.shell.append_output(bid, "^C\n");
                        host.root.shell.finish_block(bid, 130);
                        host.root.shell.running = false;
                    } else {
                        host.root.shell.input.reset();
                    }
                }
                AppEffect::EjectShellBackground => {
                    if let Some(bid) = active_block_id.take() {
                        let jid = jobs.eject(
                            active_cmd_text.clone(),
                            host.root.shell.cwd.clone(),
                            Vec::new(),
                        );
                        active_sentinel.clear();
                        host.root.shell.append_output(
                            bid,
                            &format!("[ejected to background job #{jid} — use /job {jid}]\n"),
                        );
                        host.root.shell.finish_block(bid, 0);
                        host.root.shell.running = false;
                    }
                }
                AppEffect::RequestCompletion => {
                    completion_gen += 1;
                    let val = host.root.shell.input.value();
                    let cur = host.root.shell.input.cursor_pos();
                    let cwd_now = host.root.shell.cwd.clone();
                    let res = complete::complete(&val, cur, &cwd_now, completion_gen).await;
                    if res.candidates.len() == 1 {
                        let mut new_val = String::new();
                        new_val.push_str(&val[..res.replace_start]);
                        new_val.push_str(&res.candidates[0]);
                        new_val.push_str(&val[res.replace_end..]);
                        host.root.shell.input.set_value(&new_val);
                        host.root.shell.footer_hint.clear();
                    } else if !res.candidates.is_empty() {
                        let preview: Vec<&str> =
                            res.candidates.iter().take(6).map(|s| s.as_str()).collect();
                        host.root.shell.footer_hint = format!("  {}", preview.join("  "));
                    } else {
                        host.root.shell.footer_hint.clear();
                    }
                }
                AppEffect::LoadPaneDir { pane, dir } => {
                    refresh_pane_and_git(&mut host.root, pane, &dir).await;
                }
                AppEffect::OpenEditor { path } => {
                    host.root.editor = Some(Editor::open(path, false).await);
                }
                AppEffect::SaveEditor => {
                    if let Some(ed) = host.root.editor.as_mut() {
                        ed.save().await;
                    }
                }
                AppEffect::InspectGit { dir } => {
                    let bid = host.root.shell.push_block(
                        BlockKind::Command,
                        "/git",
                        BlockStatus::Active,
                    );
                    let lines = git::inspect_repo(&dir, 12).await;
                    for l in lines {
                        host.root.shell.append_output(bid, &l);
                        host.root.shell.append_output(bid, "\n");
                    }
                    host.root.shell.finish_block(bid, 0);
                }
                AppEffect::Mkdir { dir, name } => {
                    let target = file_ops::join_path(&dir, &name);
                    let _ = std::fs::create_dir(&target).await;
                    let active_pane = host.root.panels.active_pane;
                    refresh_pane_and_git(&mut host.root, active_pane, &dir).await;
                }
                AppEffect::Copy { sources, dest } => {
                    for src in &sources {
                        let name = ui::filepane::dir_title_name(src);
                        let dst = file_ops::join_path(&dest, &name);
                        let _ = file_ops::copy_entry_checked(src, &dst, true).await;
                    }
                    let ld = host.root.panels.left.dir.clone();
                    let rd = host.root.panels.right.dir.clone();
                    refresh_pane_and_git(&mut host.root, 0, &ld).await;
                    refresh_pane_and_git(&mut host.root, 1, &rd).await;
                }
                AppEffect::Move { sources, dest } => {
                    for src in &sources {
                        let name = ui::filepane::dir_title_name(src);
                        let dst = file_ops::join_path(&dest, &name);
                        let _ = std::fs::rename(src, &dst).await;
                    }
                    let ld = host.root.panels.left.dir.clone();
                    let rd = host.root.panels.right.dir.clone();
                    refresh_pane_and_git(&mut host.root, 0, &ld).await;
                    refresh_pane_and_git(&mut host.root, 1, &rd).await;
                }
                AppEffect::Delete { targets } => {
                    for t in &targets {
                        let _ = file_ops::delete_entry(t).await;
                    }
                    let ld = host.root.panels.left.dir.clone();
                    let rd = host.root.panels.right.dir.clone();
                    refresh_pane_and_git(&mut host.root, 0, &ld).await;
                    refresh_pane_and_git(&mut host.root, 1, &rd).await;
                }
                AppEffect::RunShellLine(line) => {
                    host.root.shell.footer_hint.clear();
                    let cwd_now = host.root.shell.cwd.clone();

                    // Slash commands: /git, /model, /jobs
                    if line.starts_with("/git") {
                        let mut parts = line.splitn(3, ' ');
                        let _ = parts.next();
                        let sub = parts.next().unwrap_or("");
                        let arg = parts.next().unwrap_or("");
                        let bid = host
                            .root
                            .shell
                            .push_block(BlockKind::Command, &line, BlockStatus::Active);
                        let out_lines = git::handle_git_command(&cwd_now, sub, arg).await;
                        for l in out_lines {
                            host.root.shell.append_output(bid, &l);
                            host.root.shell.append_output(bid, "\n");
                        }
                        host.root.shell.finish_block(bid, 0);
                        continue;
                    }
                    if line.starts_with("/model") {
                        let bid = host
                            .root
                            .shell
                            .push_block(BlockKind::Command, &line, BlockStatus::Active);
                        let args = line.strip_prefix("/model").unwrap_or("").trim();
                        let reply = if args.is_empty() {
                            format!("Current model: {}", ai_config.summary())
                        } else {
                            match ai::ModelConfig::parse_command(args) {
                                Ok(cfg) => {
                                    ai_config = cfg;
                                    format!("Model updated: {}", ai_config.summary())
                                }
                                Err(e) => e,
                            }
                        };
                        host.root.shell.append_output(bid, &reply);
                        host.root.shell.append_output(bid, "\n");
                        host.root.shell.finish_block(bid, 0);
                        continue;
                    }
                    if line == "/jobs" {
                        let bid = host
                            .root
                            .shell
                            .push_block(BlockKind::Command, &line, BlockStatus::Active);
                        if jobs.list().is_empty() {
                            host.root.shell.append_output(bid, "(no background jobs)\n");
                        } else {
                            for j in jobs.list() {
                                let st = match j.exit_code {
                                    Some(c) => format!("exit {c}"),
                                    None => String::from("running"),
                                };
                                host.root.shell.append_output(
                                    bid,
                                    &format!("#{} [{}] {} ({})\n", j.id, st, j.command, j.cwd),
                                );
                            }
                        }
                        host.root.shell.finish_block(bid, 0);
                        continue;
                    }

                    // 0. Try in-process lifted `gitoxide` (`git_builtin`) for simple `git ...` invocations.
                    if let Some(git_args) = parse_simple_git_command(&line) {
                        let bid = host.root.shell.push_block(
                            BlockKind::Command,
                            &line,
                            BlockStatus::Active,
                        );
                        let res = git_builtin::run_git(&cwd_now, &git_args).await;
                        if !res.stdout.is_empty() {
                            host.root.shell.append_output(bid, &res.stdout);
                        }
                        if !res.stderr.is_empty() {
                            host.root.shell.append_output(bid, &res.stderr);
                        }
                        host.root.shell.finish_block(bid, res.exit_code);
                        let ld = host.root.panels.left.dir.clone();
                        let rd = host.root.panels.right.dir.clone();
                        refresh_pane_and_git(&mut host.root, 0, &ld).await;
                        refresh_pane_and_git(&mut host.root, 1, &rd).await;
                        continue;
                    }

                    // 1. Try in-process `rustast`-rewritten async coreutils first for simple commands.
                    if let Some((name, args)) = coreutil_ctx::parse_simple_coreutil(&line) {
                        let mut env = std::collections::HashMap::new();
                        env.insert(String::from("PWD"), cwd_now.clone());
                        let ctx =
                            coreutil_ctx::CoreutilCtx::new(Vec::new(), cwd_now.clone(), env);
                        if let Some(code) =
                            coreutil_ctx::run_in_process(&ctx, &name, &args).await
                        {
                            let bid = host.root.shell.push_block(
                                BlockKind::Command,
                                &line,
                                BlockStatus::Active,
                            );
                            let stdout_str =
                                String::from_utf8_lossy(&ctx.take_stdout()).into_owned();
                            let stderr_str =
                                String::from_utf8_lossy(&ctx.take_stderr()).into_owned();
                            if !stdout_str.is_empty() {
                                host.root.shell.append_output(bid, &stdout_str);
                            }
                            if !stderr_str.is_empty() {
                                host.root.shell.append_output(bid, &stderr_str);
                            }
                            host.root.shell.finish_block(bid, code);
                            continue;
                        }
                    }

                    // 2. Route via 3-way classifier: AI vs persistent `/bin/sh`.
                    match classify_input(&line, disable_ai) {
                        InputRoute::Ai if !disable_ai => {
                            let bid = host.root.shell.push_block(
                                BlockKind::AiTurn,
                                &line,
                                BlockStatus::Active,
                            );
                            let reply = if let Some(tool) = ai::parse_tool_call(&line) {
                                ai::execute_tool(tool, &cwd_now, &mut jobs).await
                            } else if ai_config.can_stream_live() {
                                ai_history.push((String::from("user"), line.clone()));
                                match ai::stream_llm_reply(&ai_config, &line).await {
                                    Ok(text) => {
                                        ai_history.push((String::from("assistant"), text.clone()));
                                        text
                                    }
                                    Err(e) => format!("[ai error: {e}]"),
                                }
                            } else {
                                format!(
                                    "AI not configured ({}). Run /model <provider> <model> [endpoint] [api_key]",
                                    ai_config.summary()
                                )
                            };
                            host.root.shell.append_output(bid, &reply);
                            host.root.shell.append_output(bid, "\n");
                            host.root.shell.finish_block(bid, 0);
                        }
                        _ => {
                            let bid = host.root.shell.push_block(
                                BlockKind::Command,
                                &line,
                                BlockStatus::Active,
                            );
                            match shell_session.start_command(&line, &cwd_now).await {
                                Ok(sentinel) => {
                                    host.root.shell.running = true;
                                    active_block_id = Some(bid);
                                    active_sentinel = sentinel;
                                    active_cmd_text = line;
                                }
                                Err(msg) => {
                                    host.root.shell.append_output(bid, &format!("{msg}\n"));
                                    host.root.shell.finish_block(bid, 127);
                                }
                            }
                        }
                    }
                }
            }
        }

        if host.drain_dispatches() {
            needs_redraw = true;
        }
        if needs_redraw && !should_quit {
            let ansi = host.run_frame(width as usize, height as usize);
            if !ansi.is_empty() {
                write_all(&mut out, ansi.as_bytes()).await;
            }
        }
    }

    let exit_seq = host.finish_exit();
    write_all(&mut out, exit_seq.as_bytes()).await;
}

/// Parses a shell-operator-free `git ...` command (supporting quoted args like
/// `git commit -m "hello world"`) for in-process execution via `git_builtin`.
fn parse_simple_git_command(line: &str) -> Option<Vec<String>> {
    let trimmed = line.trim();
    if trimmed != "git" && !trimmed.starts_with("git ") && !trimmed.starts_with("git\t") {
        return None;
    }
    if trimmed.contains(['|', '>', '<', ';', '&', '$', '`', '(', ')', '*', '?']) {
        return None;
    }
    let mut tokens = Vec::new();
    let mut cur = String::new();
    let mut quote: Option<char> = None;
    let mut chars = trimmed.chars();
    while let Some(c) = chars.next() {
        if let Some(q) = quote {
            if c == q {
                quote = None;
            } else if c == '\\' && q == '"' {
                if let Some(esc) = chars.next() {
                    cur.push(esc);
                }
            } else {
                cur.push(c);
            }
        } else if c == '"' || c == '\'' {
            quote = Some(c);
        } else if c.is_whitespace() {
            if !cur.is_empty() {
                tokens.push(std::mem::take(&mut cur));
            }
        } else {
            cur.push(c);
        }
    }
    if quote.is_some() {
        return None;
    }
    if !cur.is_empty() {
        tokens.push(cur);
    }
    if tokens.first().map(String::as_str) != Some("git") {
        return None;
    }
    Some(tokens.into_iter().skip(1).collect())
}
