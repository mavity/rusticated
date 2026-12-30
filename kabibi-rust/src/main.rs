//! Thin async supervisor wiring `Host<AppWidget>`, strictly async TTY I/O,
//! persistent Hourglass `/bin/sh` session, `rustast` coreutils, live Git status,
//! and the async `rustls` AI client.

use std::cell::{Cell, RefCell};
use std::collections::VecDeque;
use std::future::Future;
use std::io::{AsyncRead, AsyncWrite};
use std::pin::Pin;
use std::rc::Rc;
use std::task::{Context, Poll};
use std::time::{Duration, Instant};
use std::tty::{Tty, disable_raw_mode, enable_raw_mode, size, stderr, stdin, stdout};

mod ai;
mod aux_tools;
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
use ui::{
    AppEffect, AppWidget, BlockKind, BlockStatus, Host, HostHandle, InputDecoder, PaneEntry,
};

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
        CliAction::Prompt(prompt) => {
            let cwd = std::env::current_dir()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_else(|_| String::from("."));
            let cfg_ai = ai::ModelConfig::load_from_disk().await;
            let mut hist = Vec::new();
            let mut jobs = JobTable::new();
            let reply = if cfg.disable_ai {
                String::from("AI is disabled (--disable-ai).\n")
            } else if cfg_ai.can_stream_live() {
                format!(
                    "{}\n",
                    ai::run_agent_turn(&cfg_ai, &prompt, &mut hist, &cwd, &mut jobs).await
                )
            } else {
                format!(
                    "AI not configured ({}). Run /model in interactive mode.\n",
                    cfg_ai.summary()
                )
            };
            let mut out = stdout();
            cli::write_tty_all(&mut out, reply.as_bytes()).await;
            std::process::exit(0);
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

/// Maximum number of recent directories retained in the stale-while-revalidate Git badge LRU.
const GIT_BADGE_LRU_CAP: usize = 8;
/// Cached Git badges younger than this are displayed at full color while refreshing in background;
/// older entries are displayed faded (`COLOR_FADED_*`) until the background refresh settles.
const GIT_BADGE_FRESH_TTL: Duration = Duration::from_secs(2);

struct GitNavLru {
    entries: VecDeque<(String, Instant, ui::git_navigator::GitNavState)>,
}

impl GitNavLru {
    fn new() -> Self {
        Self {
            entries: VecDeque::with_capacity(GIT_BADGE_LRU_CAP),
        }
    }

    fn get(&mut self, dir: &str) -> Option<(ui::git_navigator::GitNavState, bool)> {
        let pos = self.entries.iter().position(|(d, _, _)| d == dir)?;
        let entry = self.entries.remove(pos)?;
        let fresh = entry.1.elapsed() < GIT_BADGE_FRESH_TTL;
        let nav = entry.2.clone();
        self.entries.push_back(entry);
        Some((nav, fresh))
    }

    fn put(&mut self, dir: String, nav: ui::git_navigator::GitNavState) {
        if let Some(pos) = self.entries.iter().position(|(d, _, _)| d == &dir) {
            self.entries.remove(pos);
        }
        self.entries.push_back((dir, Instant::now(), nav));
        while self.entries.len() > GIT_BADGE_LRU_CAP {
            self.entries.pop_front();
        }
    }
}

type AiTurnFuture = Pin<Box<dyn Future<Output = Vec<(String, String)>>>>;

struct ActiveAiTurn {
    block_id: u64,
    fut: AiTurnFuture,
    tokens: Rc<RefCell<VecDeque<String>>>,
}

struct PollAiTurn<'a> {
    slot: &'a mut Option<ActiveAiTurn>,
}

impl Future for PollAiTurn<'_> {
    type Output = Option<Vec<(String, String)>>;
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        let Some(turn) = this.slot.as_mut() else {
            return Poll::Pending;
        };
        if !turn.tokens.borrow().is_empty() {
            return Poll::Ready(None);
        }
        match turn.fut.as_mut().poll(cx) {
            Poll::Ready(new_hist) => Poll::Ready(Some(new_hist)),
            Poll::Pending => {
                if !turn.tokens.borrow().is_empty() {
                    Poll::Ready(None)
                } else {
                    Poll::Pending
                }
            }
        }
    }
}

struct GitBadgeLru {
    entries: VecDeque<(String, Instant, git::RepoBadgeInfo)>,
}

impl GitBadgeLru {
    fn new() -> Self {
        Self {
            entries: VecDeque::with_capacity(GIT_BADGE_LRU_CAP),
        }
    }

    fn get(&mut self, dir: &str) -> Option<(git::RepoBadgeInfo, bool)> {
        let pos = self.entries.iter().position(|(d, _, _)| d == dir)?;
        let entry = self.entries.remove(pos)?;
        let faded = entry.1.elapsed() >= GIT_BADGE_FRESH_TTL;
        let info = entry.2.clone();
        self.entries.push_back(entry);
        Some((info, faded))
    }

    fn put(&mut self, dir: String, info: git::RepoBadgeInfo) {
        if let Some(pos) = self.entries.iter().position(|(d, _, _)| d == &dir) {
            self.entries.remove(pos);
        }
        self.entries.push_back((dir, Instant::now(), info));
        while self.entries.len() > GIT_BADGE_LRU_CAP {
            self.entries.pop_front();
        }
    }
}

enum BgPaneUpdate {
    StatBatch {
        pane: usize,
        gen_id: u64,
        dir: String,
        updates: Vec<ui::filepane::PaneStatUpdate>,
        complete: bool,
    },
    GitBadge {
        pane: usize,
        gen_id: u64,
        dir: String,
        info: git::RepoBadgeInfo,
        loaded: bool,
    },
}

/// Fast directory name scan using a single `std::fs::read_dir` call and zero per-entry `metadata()`.
/// Metadata (size, mode, mtime) is populated asynchronously by the background stat worker.
async fn load_dir_names_fast(dir: &str, show_hidden: bool) -> Vec<PaneEntry> {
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
        if !show_hidden && name.starts_with('.') {
            continue;
        }
        let is_dir = ent.file_type().map(|ft| ft.is_dir()).unwrap_or(false);
        let item = PaneEntry {
            name,
            is_dir,
            is_exec: false,
            size: 0,
            mode: if is_dir { 0o755 } else { 0o644 },
            meta_loaded: false,
            mod_time_str: String::new(),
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

/// Computes 3-tier priority order of entry names to stat:
/// 1. Selected entry first
/// 2. Visible page entries
/// 3. Remaining entries
fn prioritize_stat_names(pane: &ui::filepane::FilePaneWidget) -> Vec<String> {
    let total = pane.items.len();
    if total == 0 {
        return Vec::new();
    }
    let mut seen = vec![false; total];
    let mut out = Vec::with_capacity(total);
    let mut push_idx = |idx: usize| {
        if idx < total && !seen[idx] {
            seen[idx] = true;
            let name = &pane.items[idx].name;
            if name != ".." {
                out.push(name.clone());
            }
        }
    };
    push_idx(pane.selected_idx);
    let grid = ui::filepane::pane_grid_metrics(pane.last_width, pane.last_height, &pane.items);
    let page_start = pane.first_visible_col.saturating_mul(grid.items_per_col);
    let page_len = grid.num_cols.saturating_mul(grid.items_per_col).max(32);
    let page_end = (page_start + page_len).min(total);
    for idx in page_start..page_end {
        push_idx(idx);
    }
    for idx in 0..total {
        push_idx(idx);
    }
    out
}

type PaneWorkerFuture = Pin<Box<dyn Future<Output = ()>>>;
type StdinReadFuture = Pin<Box<dyn Future<Output = (std::io::Result<usize>, Vec<u8>)>>>;

fn next_stdin_read() -> StdinReadFuture {
    Box::pin(async {
        let mut t = stdin();
        t.read(Vec::with_capacity(256)).await
    })
}

/// Yields control once to the outer `run_tui` event loop so incremental UI frames
/// can be flushed and pending stdin events can win before continuing background work.
struct YieldOnce(bool);

impl Future for YieldOnce {
    type Output = ();
    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        if self.0 {
            Poll::Ready(())
        } else {
            self.0 = true;
            cx.waker().wake_by_ref();
            Poll::Pending
        }
    }
}

/// Polls active background pane workers cooperatively inside `std::rt::select`.
struct PollBgWorkers<'a> {
    workers: &'a mut [Option<PaneWorkerFuture>; 2],
    bg_queue: &'a Rc<RefCell<VecDeque<BgPaneUpdate>>>,
}

impl Future for PollBgWorkers<'_> {
    type Output = ();
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        let this = self.get_mut();
        if !this.bg_queue.borrow().is_empty() {
            return Poll::Ready(());
        }
        let mut any_finished = false;
        for slot in this.workers.iter_mut() {
            if let Some(fut) = slot.as_mut() {
                if fut.as_mut().poll(cx).is_ready() {
                    *slot = None;
                    any_finished = true;
                }
            }
        }
        if any_finished || !this.bg_queue.borrow().is_empty() {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    }
}

/// Paints directory entries immediately from `read_dir` and installs a cancellable background
/// worker future for 3-tier batched metadata stats and stale-while-revalidate Git status refresh.
/// Replacing `pane_workers[pane]` immediately drops and cancels any previous in-flight worker.
async fn schedule_pane_load(
    app: &mut AppWidget,
    pane: usize,
    dir: &str,
    focus_name: Option<&str>,
    git_lru: &mut GitBadgeLru,
    pane_gens: &[Rc<Cell<u64>>; 2],
    pane_workers: &mut [Option<PaneWorkerFuture>; 2],
    bg_queue: &Rc<RefCell<VecDeque<BgPaneUpdate>>>,
    handle: &HostHandle,
) {
    let entries = load_dir_names_fast(dir, app.show_hidden).await;
    let has_git_entry = entries.iter().any(|e| e.name == ".git");
    app.set_pane_entries_focus(pane, dir, entries, focus_name, false);

    let had_lru_hit = if let Some((cached, faded)) = git_lru.get(dir) {
        app.apply_git_badge_styled(dir, &cached, faded);
        true
    } else {
        false
    };

    let ordered_names = if pane == 0 {
        prioritize_stat_names(&app.panels.left)
    } else {
        prioritize_stat_names(&app.panels.right)
    };

    let gen_cell = Rc::clone(&pane_gens[pane]);
    let my_gen = gen_cell.get().wrapping_add(1);
    gen_cell.set(my_gen);

    let queue = Rc::clone(bg_queue);
    let dir_owned = dir.to_string();
    let handle_clone = handle.clone();

    pane_workers[pane] = Some(Box::pin(async move {
        if !had_lru_hit && has_git_entry {
            if let Some(placeholder) = git::quick_branch_placeholder(&dir_owned).await {
                if gen_cell.get() != my_gen {
                    return;
                }
                queue.borrow_mut().push_back(BgPaneUpdate::GitBadge {
                    pane,
                    gen_id: my_gen,
                    dir: dir_owned.clone(),
                    info: placeholder,
                    loaded: false,
                });
                handle_clone.invalidate();
                YieldOnce(false).await;
            }
        }

        const BATCH_SIZE: usize = 16;
        let mut batch = Vec::with_capacity(BATCH_SIZE);
        for name in ordered_names {
            if gen_cell.get() != my_gen {
                return;
            }
            let full = file_ops::join_path(&dir_owned, &name);
            if let Ok(m) = std::fs::metadata(&full).await {
                if gen_cell.get() != my_gen {
                    return;
                }
                let is_dir = m.is_dir();
                let size = if is_dir { 0 } else { m.len() };
                let raw_mode = m.mode();
                let mode = if (raw_mode & 0o777) != 0 {
                    raw_mode & 0o777
                } else if is_dir {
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
                let is_exec = !is_dir && (mode & 0o111) != 0;
                let mod_time_str = format_epoch_ns(m.modified_ns());
                batch.push(ui::filepane::PaneStatUpdate {
                    name,
                    is_dir,
                    is_exec,
                    size,
                    mode,
                    mod_time_str,
                });
                if batch.len() >= BATCH_SIZE {
                    let updates = core::mem::replace(&mut batch, Vec::with_capacity(BATCH_SIZE));
                    queue.borrow_mut().push_back(BgPaneUpdate::StatBatch {
                        pane,
                        gen_id: my_gen,
                        dir: dir_owned.clone(),
                        updates,
                        complete: false,
                    });
                    handle_clone.invalidate();
                    YieldOnce(false).await;
                }
            }
        }
        if gen_cell.get() != my_gen {
            return;
        }
        queue.borrow_mut().push_back(BgPaneUpdate::StatBatch {
            pane,
            gen_id: my_gen,
            dir: dir_owned.clone(),
            updates: batch,
            complete: true,
        });
        handle_clone.invalidate();
        YieldOnce(false).await;

        if let Some(info) =
            git::repo_badge_info_cancellable(&dir_owned, || gen_cell.get() != my_gen).await
        {
            if gen_cell.get() != my_gen {
                return;
            }
            queue.borrow_mut().push_back(BgPaneUpdate::GitBadge {
                pane,
                gen_id: my_gen,
                dir: dir_owned,
                info,
                loaded: true,
            });
            handle_clone.invalidate();
        }
    }));
}

fn drain_bg_pane_updates(
    app: &mut AppWidget,
    git_lru: &mut GitBadgeLru,
    pane_gens: &[Rc<Cell<u64>>; 2],
    bg_queue: &Rc<RefCell<VecDeque<BgPaneUpdate>>>,
) -> bool {
    let mut changed = false;
    loop {
        let next = bg_queue.borrow_mut().pop_front();
        let Some(upd) = next else {
            break;
        };
        match upd {
            BgPaneUpdate::StatBatch {
                pane,
                gen_id,
                dir,
                updates,
                complete,
            } => {
                if pane_gens[pane].get() != gen_id {
                    continue;
                }
                if pane == 0 {
                    app.panels.left.apply_stat_batch(&dir, &updates, complete);
                } else {
                    app.panels.right.apply_stat_batch(&dir, &updates, complete);
                }
                changed = true;
            }
            BgPaneUpdate::GitBadge {
                pane,
                gen_id,
                dir,
                info,
                loaded,
            } => {
                if pane_gens[pane].get() != gen_id {
                    continue;
                }
                if loaded {
                    git_lru.put(dir.clone(), info.clone());
                }
                app.apply_git_badge_styled(&dir, &info, false);
                changed = true;
            }
        }
    }
    changed
}

async fn create_dir_all_async(path: &str) -> std::io::Result<()> {
    let mut cur = String::new();
    let normalized = path.replace('\\', "/");
    if normalized.starts_with('/') {
        cur.push('/');
    }
    for part in normalized.split('/').filter(|s| !s.is_empty()) {
        if !cur.is_empty() && !cur.ends_with('/') {
            cur.push('/');
        }
        cur.push_str(part);
        // Skip bare Windows drive root like `C:`
        if cur.len() == 2 && cur.as_bytes()[1] == b':' {
            continue;
        }
        match std::fs::metadata(&cur).await {
            Ok(m) if m.is_dir() => continue,
            _ => match std::fs::create_dir(&cur).await {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(e) => return Err(e),
            },
        }
    }
    Ok(())
}

async fn run_find_files(
    root: &str,
    path_glob: &str,
    content_query: &str,
    max_results: usize,
) -> Vec<String> {
    let mut out = Vec::new();
    let mut stack = vec![root.to_string()];
    let query_lower = content_query.to_lowercase();
    while let Some(dir) = stack.pop() {
        if out.len() >= max_results {
            break;
        }
        let Ok(mut rd) = std::fs::read_dir(&dir).await else {
            continue;
        };
        let mut subdirs = Vec::new();
        while let Some(Ok(ent)) = rd.next() {
            if out.len() >= max_results {
                break;
            }
            let name = ent.file_name().to_string();
            if name == "." || name == ".." || name == ".git" {
                continue;
            }
            let full = file_ops::join_path(&dir, &name);
            let is_dir = match std::fs::metadata(&full).await {
                Ok(m) => m.is_dir(),
                Err(_) => false,
            };
            if is_dir {
                subdirs.push(full);
                continue;
            }
            if !ui::filepane::glob_match_ci(path_glob, &name) {
                continue;
            }
            if !query_lower.is_empty() {
                let Ok(text) = std::fs::read_to_string(&full).await else {
                    continue;
                };
                if !text.to_lowercase().contains(&query_lower) {
                    continue;
                }
            }
            out.push(full);
        }
        subdirs.reverse();
        stack.extend(subdirs);
    }
    out
}

fn build_coreutil_env(cwd: &str, cols: usize, rows: usize) -> std::collections::HashMap<String, String> {
    let mut env = std::collections::HashMap::new();
    for key in [
        "PATH",
        "HOME",
        "USER",
        "USERNAME",
        "USERPROFILE",
        "SHELL",
        "TERM",
        "COLORTERM",
        "NO_COLOR",
        "LS_COLORS",
        "LANG",
        "LC_ALL",
        "TMPDIR",
        "TEMP",
        "TMP",
        "EDITOR",
        "VISUAL",
        "PAGER",
        "GIT_AUTHOR_NAME",
        "GIT_AUTHOR_EMAIL",
        "GIT_COMMITTER_NAME",
        "GIT_COMMITTER_EMAIL",
    ] {
        if let Ok(val) = std::env::var(key) {
            env.insert(String::from(key), val);
        }
    }
    env.insert(String::from("PWD"), cwd.to_string());
    env.entry(String::from("TERM"))
        .or_insert_with(|| String::from("xterm-256color"));
    env.entry(String::from("COLORTERM"))
        .or_insert_with(|| String::from("truecolor"));
    env.insert(String::from("COLUMNS"), cols.max(1).to_string());
    env.insert(String::from("LINES"), rows.max(1).to_string());
    env
}

#[derive(Default)]
struct ModelWizardDraft {
    provider: String,
    model: String,
    endpoint: String,
    api_key: String,
}

impl ModelWizardDraft {
    fn default_model(provider: &str) -> &'static str {
        match provider {
            "openai" => "gpt-4o",
            "anthropic" => "claude-3-7-sonnet-latest",
            "ollama" => "llama3.2",
            _ => "gemini-2.5-flash",
        }
    }

    fn default_endpoint(provider: &str) -> &'static str {
        match provider {
            "openai" => "https://api.openai.com/v1",
            "anthropic" => "https://api.anthropic.com/v1",
            "ollama" => "http://127.0.0.1:11434/v1",
            _ => "https://generativelanguage.googleapis.com/v1beta",
        }
    }

    fn env_key_hint(provider: &str) -> &'static str {
        match provider {
            "openai" => "Leave empty to use OPENAI_API_KEY",
            "anthropic" => "Leave empty to use ANTHROPIC_API_KEY",
            "ollama" => "Optional for local Ollama (press Enter to skip)",
            _ => "Leave empty to use GEMINI_API_KEY",
        }
    }

    fn completed_rows(&self, include_key: bool) -> Vec<(String, String)> {
        let mut rows = Vec::new();
        if !self.provider.is_empty() {
            rows.push((String::from("Provider"), self.provider.clone()));
        }
        if !self.model.is_empty() {
            rows.push((String::from("Model"), self.model.clone()));
        }
        if !self.endpoint.is_empty() {
            rows.push((String::from("Endpoint"), self.endpoint.clone()));
        }
        if include_key {
            rows.push((
                String::from("API Key"),
                ui::wizard::mask_secret(&self.api_key),
            ));
        }
        rows
    }

    fn format_transcript(&self, include_key: bool, footer: &str) -> String {
        let mut out = String::new();
        for (k, v) in self.completed_rows(include_key) {
            out.push_str(&format!("\x1b[32m✓\x1b[0m {k:<9}: {v}\n"));
        }
        out.push_str(footer);
        out.push('\n');
        out
    }

    fn clear(&mut self) {
        self.provider.clear();
        self.model.clear();
        self.endpoint.clear();
        self.api_key.clear();
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum FileOpKind {
    Copy,
    Move,
    Delete,
}

struct FileOpStep {
    src: String,
    dst: String,
    is_dir_cleanup: bool,
}

struct FileOpTask {
    kind: FileOpKind,
    items: Vec<FileOpStep>,
    index: usize,
    done_bytes: u64,
    started_at: Instant,
    skip_all: bool,
    overwrite_all: bool,
    waiting_collision: bool,
}

impl FileOpTask {
    fn title(&self) -> &'static str {
        match self.kind {
            FileOpKind::Copy => "Copy Progress",
            FileOpKind::Move => "Move Progress",
            FileOpKind::Delete => "Delete Progress",
        }
    }

    fn bytes_per_sec(&self) -> u64 {
        let ms = self.started_at.elapsed().as_millis().max(1) as u64;
        self.done_bytes.saturating_mul(1000) / ms
    }
}

async fn expand_copy_move_items(
    sources: Vec<String>,
    dest: &str,
    remove_src_dirs: bool,
) -> Vec<FileOpStep> {
    let dest_is_dir = std::fs::metadata(dest)
        .await
        .map(|m| m.is_dir())
        .unwrap_or(false);
    let treat_as_dir = dest_is_dir || sources.len() > 1;
    let mut steps = Vec::new();
    let mut cleanup_dirs = Vec::new();

    for root_src in sources {
        let root_dst = if treat_as_dir {
            let name = ui::filepane::dir_title_name(&root_src);
            file_ops::join_path(dest, &name)
        } else {
            dest.to_string()
        };
        let mut stack = vec![(root_src, root_dst)];
        while let Some((src, dst)) = stack.pop() {
            let is_dir = std::fs::metadata(&src)
                .await
                .map(|m| m.is_dir())
                .unwrap_or(false);
            if is_dir {
                let _ = create_dir_all_async(&dst).await;
                if remove_src_dirs {
                    cleanup_dirs.push(src.clone());
                }
                if let Ok(mut rd) = std::fs::read_dir(&src).await {
                    let mut children = Vec::new();
                    while let Some(Ok(ent)) = rd.next() {
                        let name = ent.file_name().to_string();
                        if name == "." || name == ".." {
                            continue;
                        }
                        children.push((
                            file_ops::join_path(&src, &name),
                            file_ops::join_path(&dst, &name),
                        ));
                    }
                    children.reverse();
                    stack.extend(children);
                }
            } else {
                steps.push(FileOpStep {
                    src,
                    dst,
                    is_dir_cleanup: false,
                });
            }
        }
    }

    for dir in cleanup_dirs.into_iter().rev() {
        steps.push(FileOpStep {
            src: dir,
            dst: String::new(),
            is_dir_cleanup: true,
        });
    }
    steps
}

async fn expand_delete_items(targets: Vec<String>) -> Vec<FileOpStep> {
    let mut steps = Vec::new();
    let mut dirs_post = Vec::new();
    for root in targets {
        let mut stack = vec![root];
        while let Some(path) = stack.pop() {
            let is_dir = std::fs::metadata(&path)
                .await
                .map(|m| m.is_dir())
                .unwrap_or(false);
            if is_dir {
                dirs_post.push(path.clone());
                if let Ok(mut rd) = std::fs::read_dir(&path).await {
                    let mut children = Vec::new();
                    while let Some(Ok(ent)) = rd.next() {
                        let name = ent.file_name().to_string();
                        if name == "." || name == ".." {
                            continue;
                        }
                        children.push(file_ops::join_path(&path, &name));
                    }
                    children.reverse();
                    stack.extend(children);
                }
            } else {
                steps.push(FileOpStep {
                    src: path,
                    dst: String::new(),
                    is_dir_cleanup: false,
                });
            }
        }
    }
    for dir in dirs_post.into_iter().rev() {
        steps.push(FileOpStep {
            src: dir,
            dst: String::new(),
            is_dir_cleanup: true,
        });
    }
    steps
}

/// Advances an active `FileOpTask` by **one item** per call so `run_tui` can flush
/// live progress + throughput stats and stay immediately responsive to `Cancel`/`Esc`.
async fn step_file_op_once(
    host: &mut Host<AppWidget>,
    op_slot: &mut Option<FileOpTask>,
    git_lru: &mut GitBadgeLru,
    pane_gens: &[Rc<Cell<u64>>; 2],
    pane_workers: &mut [Option<PaneWorkerFuture>; 2],
    bg_queue: &Rc<RefCell<VecDeque<BgPaneUpdate>>>,
) {
    let Some(op) = op_slot.as_mut() else {
        return;
    };
    if op.waiting_collision {
        return;
    }
    if op.index >= op.items.len() {
        *op_slot = None;
        host.root.dialog = None;
        let ld = host.root.panels.left.dir.clone();
        let rd = host.root.panels.right.dir.clone();
        let lf = host.root.panels.left.refresh_focus_name();
        let rf = host.root.panels.right.refresh_focus_name();
        schedule_pane_load(&mut host.root, 0, &ld, lf.as_deref(), git_lru, pane_gens, pane_workers, bg_queue, &host.handle).await;
        schedule_pane_load(&mut host.root, 1, &rd, rf.as_deref(), git_lru, pane_gens, pane_workers, bg_queue, &host.handle).await;
        return;
    }
    let step_item = &op.items[op.index];
    let src = step_item.src.clone();
    let dst = step_item.dst.clone();
    let is_dir_cleanup = step_item.is_dir_cleanup;
    let title = op.title();
    let done_items = op.index;
    let total_items = op.items.len();
    let done_bytes = op.done_bytes;
    let bps = op.bytes_per_sec();
    host.root.dialog = Some(ui::dialog::ModalDialog::progress_with_stats(
        title,
        &src,
        done_items,
        total_items,
        done_bytes,
        bps,
    ));

    if is_dir_cleanup {
        let _ = std::fs::remove_dir(&src).await;
        op.index += 1;
        host.handle.invalidate();
        return;
    }

    match op.kind {
        FileOpKind::Copy | FileOpKind::Move => {
            if src == dst {
                op.index += 1;
                host.handle.invalidate();
                return;
            }
            if !op.overwrite_all && std::fs::metadata(&dst).await.is_ok() {
                if op.skip_all {
                    op.index += 1;
                    host.handle.invalidate();
                    return;
                }
                op.waiting_collision = true;
                if let Some(dlg) = host.root.dialog.as_mut() {
                    dlg.set_collision(&dst);
                }
                return;
            }
            if let Some((parent, _)) = dst.rsplit_once('/') {
                if !parent.is_empty() {
                    let _ = create_dir_all_async(parent).await;
                }
            }
            let copied_bytes = std::fs::metadata(&src).await.map(|m| m.len()).unwrap_or(0);
            let res = match op.kind {
                FileOpKind::Copy => std::fs::copy(&src, &dst).await.map(|_| ()),
                FileOpKind::Move => match std::fs::rename(&src, &dst).await {
                    Ok(()) => Ok(()),
                    Err(_) => match std::fs::copy(&src, &dst).await {
                        Ok(_) => std::fs::remove_file(&src).await,
                        Err(e) => Err(e),
                    },
                },
                FileOpKind::Delete => Ok(()),
            };
            if let Err(e) = res {
                *op_slot = None;
                host.root
                    .show_error("File Operation Failed", format!("{src} -> {dst}: {e}"));
                let ld = host.root.panels.left.dir.clone();
                let rd = host.root.panels.right.dir.clone();
                schedule_pane_load(&mut host.root, 0, &ld, None, git_lru, pane_gens, pane_workers, bg_queue, &host.handle).await;
                schedule_pane_load(&mut host.root, 1, &rd, None, git_lru, pane_gens, pane_workers, bg_queue, &host.handle).await;
                return;
            }
            op.done_bytes = op.done_bytes.saturating_add(copied_bytes);
        }
        FileOpKind::Delete => {
            if let Err(e) = std::fs::remove_file(&src).await {
                *op_slot = None;
                host.root.show_error("Delete Failed", format!("{src}: {e}"));
                let ld = host.root.panels.left.dir.clone();
                let rd = host.root.panels.right.dir.clone();
                schedule_pane_load(&mut host.root, 0, &ld, None, git_lru, pane_gens, pane_workers, bg_queue, &host.handle).await;
                schedule_pane_load(&mut host.root, 1, &rd, None, git_lru, pane_gens, pane_workers, bg_queue, &host.handle).await;
                return;
            }
        }
    }
    op.index += 1;
    host.handle.invalidate();
}

async fn run_tui(disable_ai: bool, initial_edit_path: Option<String>) {
    let _raw_guard = RawModeGuard::new();

    let mut out = stdout();
    let mut stdin_fut = next_stdin_read();
    let mut input_decoder = InputDecoder::new();
    let mut size_stream = size();

    let (mut width, mut height) = size_stream.next().await;
    let cwd = std::env::current_dir()
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|_| String::from("."));

    let handle = HostHandle::new();
    let mut app_widget = AppWidget::new(&cwd, disable_ai, false, None);
    let standalone_edit = initial_edit_path.is_some();
    if let Some(path) = initial_edit_path {
        app_widget.editor = Some(Editor::open(path, true).await);
    }

    let mut host = Host::new(app_widget, handle);
    let mut git_lru = GitBadgeLru::new();
    let mut git_nav_lru = GitNavLru::new();
    let mut active_ai_turn: Option<ActiveAiTurn> = None;
    let pane_gens: [Rc<Cell<u64>>; 2] = [Rc::new(Cell::new(0)), Rc::new(Cell::new(0))];
    let mut pane_workers: [Option<PaneWorkerFuture>; 2] = [None, None];
    let bg_queue: Rc<RefCell<VecDeque<BgPaneUpdate>>> = Rc::new(RefCell::new(VecDeque::new()));
    let mut shell_session = ShellSession::new();
    shell_session.set_terminal_size(width as usize, height as usize);
    let mut jobs = JobTable::new();
    let mut active_block_id: Option<u64> = None;
    let mut active_sentinel = String::new();
    let mut active_cmd_text = String::new();
    let mut interrupt_sent = false;
    let mut ai_config = ai::ModelConfig::load_from_disk().await;
    let mut model_wizard = ModelWizardDraft::default();
    let mut pending_rebase_todo: Option<(String, String, String)> = None; // (cwd, onto, todo_path)
    let mut ai_history: Vec<(String, String)> = Vec::new();
    let mut completion_gen: u64 = 0;
    let mut spinner_tick: usize = 0;
    let mut active_file_op: Option<FileOpTask> = None;

    // Emit startup terminal modes + initial humble-stack frame immediately (zero blocking on dir/git scan).
    let mut init_bytes = String::from(host.startup_sequence());
    init_bytes.push_str(&host.run_frame(width as usize, height as usize));
    write_all(&mut out, init_bytes.as_bytes()).await;

    // Kick off non-blocking background directory + Git badge loads after frame 1 is on screen.
    if !standalone_edit {
        schedule_pane_load(
            &mut host.root,
            0,
            &cwd,
            None,
            &mut git_lru,
            &pane_gens,
            &mut pane_workers,
            &bg_queue,
            &host.handle,
        )
        .await;
        schedule_pane_load(
            &mut host.root,
            1,
            &cwd,
            None,
            &mut git_lru,
            &pane_gens,
            &mut pane_workers,
            &bg_queue,
            &host.handle,
        )
        .await;
    }

    let mut should_quit = false;
    while !should_quit && !host.handle.is_stopped() {
        let mut needs_redraw = false;

        if let Some(block_id) = active_block_id {
            // Active shell command running: race persistent stdin_fut, live resize, host wakeup/bg workers, and raw streaming output.
            let mut raw_chunk = String::new();
            let step = std::rt::select(
                std::rt::select(
                    std::rt::select(&mut stdin_fut, size_stream.next()),
                    std::rt::select(
                        host.handle.notified(),
                        PollBgWorkers {
                            workers: &mut pane_workers,
                            bg_queue: &bg_queue,
                        },
                    ),
                ),
                shell_session.poll_raw_chunk(&active_sentinel, &mut raw_chunk),
            )
            .await;

            match step {
                std::rt::Either::Left(std::rt::Either::Left(std::rt::Either::Left((Ok(0), _))))
                | std::rt::Either::Left(std::rt::Either::Left(std::rt::Either::Left((Err(_), _)))) => break,
                std::rt::Either::Left(std::rt::Either::Left(std::rt::Either::Left((Ok(n), buf)))) => {
                    stdin_fut = next_stdin_read();
                    let raw_slice = &buf[..n];
                    let events = input_decoder.feed(raw_slice);
                    let mut intercepted = false;
                    for ev in &events {
                        if let ui::Event::OscTheme { .. } = ev {
                            if host.handle_event(ev) {
                                needs_redraw = true;
                            }
                            intercepted = true;
                            continue;
                        }
                        if let ui::Event::Key(ke) = ev {
                            if ke.mods.ctrl
                                && !ke.mods.alt
                                && matches!(ke.code, ui::KeyCode::Char('c' | 'b' | 'q'))
                            {
                                if host.handle_event(ev) {
                                    needs_redraw = true;
                                }
                                intercepted = true;
                            }
                        }
                    }
                    if !intercepted {
                        let _ = shell_session.send_input(raw_slice).await;
                    }
                }
                std::rt::Either::Left(std::rt::Either::Left(std::rt::Either::Right((nw, nh)))) => {
                    width = nw;
                    height = nh;
                    shell_session.set_terminal_size(width as usize, height as usize);
                    needs_redraw = true;
                }
                std::rt::Either::Left(std::rt::Either::Right(_)) => {
                    needs_redraw = true;
                }
                std::rt::Either::Right(ShellStep::Output) => {
                    spinner_tick = spinner_tick.wrapping_add(1);
                    if !raw_chunk.is_empty() {
                        host.root.shell.append_output(block_id, &raw_chunk);
                    }
                    host.root.shell.set_spinner(block_id, spinner_tick, "running…");
                    needs_redraw = true;
                }
                std::rt::Either::Right(ShellStep::Done {
                    exit_code,
                    cwd: new_cwd,
                }) => {
                    if !raw_chunk.is_empty() {
                        host.root.shell.append_output(block_id, &raw_chunk);
                    }
                    host.root.shell.finish_block(block_id, exit_code);
                    host.root.shell.running = false;
                    active_block_id = None;
                    active_sentinel.clear();
                    if let Some(nc) = new_cwd {
                        host.root.shell.set_cwd(&nc);
                        let active_pane = host.root.panels.active_pane;
                        schedule_pane_load(
                            &mut host.root,
                            active_pane,
                            &nc,
                            None,
                            &mut git_lru,
                            &pane_gens,
                            &mut pane_workers,
                            &bg_queue,
                            &host.handle,
                        )
                        .await;
                    }
                    host.root.on_shell_command_finished();
                    needs_redraw = true;
                }
                std::rt::Either::Right(ShellStep::Eof) => {
                    if !raw_chunk.is_empty() {
                        host.root.shell.append_output(block_id, &raw_chunk);
                    }
                    host.root.shell.finish_block(block_id, 1);
                    host.root.shell.running = false;
                    active_block_id = None;
                    active_sentinel.clear();
                    host.root.on_shell_command_finished();
                    needs_redraw = true;
                }
            }
        } else {
            // Idle (or live-streaming AI turn): race persistent stdin_fut, resize, HostHandle wakeup,
            // cooperative background pane workers, and any active non-blocking AI SSE stream.
            let res = std::rt::select(
                std::rt::select(&mut stdin_fut, size_stream.next()),
                std::rt::select(
                    std::rt::select(
                        host.handle.notified(),
                        PollBgWorkers {
                            workers: &mut pane_workers,
                            bg_queue: &bg_queue,
                        },
                    ),
                    PollAiTurn {
                        slot: &mut active_ai_turn,
                    },
                ),
            )
            .await;

            match res {
                std::rt::Either::Left(std::rt::Either::Left((Ok(0), _)))
                | std::rt::Either::Left(std::rt::Either::Left((Err(_), _))) => break,
                std::rt::Either::Left(std::rt::Either::Left((Ok(n), buf))) => {
                    stdin_fut = next_stdin_read();
                    for ev in input_decoder.feed(&buf[..n]) {
                        if host.handle_event(&ev) {
                            needs_redraw = true;
                        }
                    }
                }
                std::rt::Either::Left(std::rt::Either::Right((nw, nh))) => {
                    width = nw;
                    height = nh;
                    shell_session.set_terminal_size(width as usize, height as usize);
                    needs_redraw = true;
                }
                std::rt::Either::Right(std::rt::Either::Left(_)) => {
                    needs_redraw = true;
                }
                std::rt::Either::Right(std::rt::Either::Right(completed_hist)) => {
                    if let Some(turn) = active_ai_turn.as_ref() {
                        let bid = turn.block_id;
                        let mut q = turn.tokens.borrow_mut();
                        while let Some(tok) = q.pop_front() {
                            host.root.shell.append_output(bid, &tok);
                            needs_redraw = true;
                        }
                    }
                    if let Some(new_hist) = completed_hist {
                        if let Some(turn) = active_ai_turn.take() {
                            host.root.shell.append_output(turn.block_id, "\n");
                            host.root.shell.finish_block(turn.block_id, 0);
                            host.root.shell.running = false;
                            host.root.on_shell_command_finished();
                        }
                        ai_history = new_hist;
                        needs_redraw = true;
                    }
                }
            }
        }

        if drain_bg_pane_updates(&mut host.root, &mut git_lru, &pane_gens, &bg_queue) {
            needs_redraw = true;
        }
        if active_file_op
            .as_ref()
            .is_some_and(|op| !op.waiting_collision)
        {
            step_file_op_once(
                &mut host,
                &mut active_file_op,
                &mut git_lru,
                &pane_gens,
                &mut pane_workers,
                &bg_queue,
            )
            .await;
            needs_redraw = true;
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
                    if let Some(turn) = active_ai_turn.take() {
                        // Dropping `turn.fut` immediately cancels any in-flight TCP/TLS read.
                        host.root.shell.append_output(turn.block_id, "\n^C [cancelled]\n");
                        host.root.shell.finish_block(turn.block_id, 130);
                        host.root.shell.running = false;
                        host.root.on_shell_command_finished();
                    } else if let Some(bid) = active_block_id {
                        if !interrupt_sent && shell_session.send_sigint().await {
                            interrupt_sent = true;
                            host.root.shell.append_output(bid, "^C\n");
                        } else {
                            active_block_id = None;
                            interrupt_sent = false;
                            shell_session = ShellSession::new();
                            shell_session.set_terminal_size(width as usize, height as usize);
                            active_sentinel.clear();
                            host.root.shell.append_output(bid, "^C [terminated]\n");
                            host.root.shell.finish_block(bid, 130);
                            host.root.shell.running = false;
                            host.root.on_shell_command_finished();
                        }
                    } else {
                        host.root.shell.input.reset();
                    }
                }
                AppEffect::EjectShellBackground => {
                    if let Some(bid) = active_block_id.take() {
                        interrupt_sent = false;
                        let captured: Vec<String> = host
                            .root
                            .shell
                            .blocks
                            .iter()
                            .find(|b| b.id == bid)
                            .map(|b| b.output.lines().map(ToString::to_string).collect())
                            .unwrap_or_default();
                        let detached = shell_session.detach_live();
                        let sentinel_owned = core::mem::take(&mut active_sentinel);
                        let jid = if let Some(live) = detached {
                            jobs.eject_live(
                                active_cmd_text.clone(),
                                host.root.shell.cwd.clone(),
                                captured,
                                live,
                                sentinel_owned,
                            )
                        } else {
                            jobs.eject(
                                active_cmd_text.clone(),
                                host.root.shell.cwd.clone(),
                                captured,
                            )
                        };
                        shell_session = ShellSession::new();
                        shell_session.set_terminal_size(width as usize, height as usize);
                        host.root.shell.append_output(
                            bid,
                            &format!("[ejected live to background job #{jid} — use /job {jid}]\n"),
                        );
                        host.root.shell.finish_block(bid, 0);
                        host.root.shell.running = false;
                        host.root.on_shell_command_finished();
                    }
                }
                AppEffect::WizardCompleted { tag, value } => {
                    match tag.as_str() {
                        "model_provider" => {
                            model_wizard.clear();
                            model_wizard.provider = value.to_lowercase();
                            let default_model = ModelWizardDraft::default_model(&model_wizard.provider);
                            host.root.wizard = Some(
                                ui::wizard::WizardWidget::text(
                                    "model_name",
                                    "AI Model Setup — Model",
                                    format!("Model name for {}:", model_wizard.provider),
                                    default_model,
                                    default_model,
                                )
                                .with_completed(model_wizard.completed_rows(false)),
                            );
                        }
                        "model_name" => {
                            let trimmed = value.trim();
                            model_wizard.model = if trimmed.is_empty() {
                                ModelWizardDraft::default_model(&model_wizard.provider).to_string()
                            } else {
                                trimmed.to_string()
                            };
                            let default_ep = ModelWizardDraft::default_endpoint(&model_wizard.provider);
                            host.root.wizard = Some(
                                ui::wizard::WizardWidget::text(
                                    "model_endpoint",
                                    "AI Model Setup — Endpoint",
                                    format!("API base URL for {}:", model_wizard.provider),
                                    default_ep,
                                    default_ep,
                                )
                                .with_completed(model_wizard.completed_rows(false)),
                            );
                        }
                        "model_endpoint" => {
                            let trimmed = value.trim();
                            model_wizard.endpoint = if trimmed.is_empty() {
                                ModelWizardDraft::default_endpoint(&model_wizard.provider).to_string()
                            } else {
                                trimmed.to_string()
                            };
                            let hint = ModelWizardDraft::env_key_hint(&model_wizard.provider);
                            host.root.wizard = Some(
                                ui::wizard::WizardWidget::secret(
                                    "model_apikey",
                                    "AI Model Setup — API Key",
                                    format!("API key for {}/{}:", model_wizard.provider, model_wizard.model),
                                    hint,
                                )
                                .with_completed(model_wizard.completed_rows(false)),
                            );
                        }
                        "model_apikey" => {
                            model_wizard.api_key = value.trim().to_string();
                            host.root.wizard = Some(
                                ui::wizard::WizardWidget::confirm(
                                    "model_confirm",
                                    "AI Model Setup — Confirm",
                                    "Save this configuration to ~/.kabibi/config.json?",
                                    true,
                                )
                                .with_completed(model_wizard.completed_rows(true)),
                            );
                        }
                        "model_confirm" => {
                            let bid = host.root.shell.push_block(
                                BlockKind::Command,
                                "/model",
                                BlockStatus::Active,
                            );
                            if value == "yes" {
                                let cfg = ai::ModelConfig {
                                    provider: model_wizard.provider.clone(),
                                    model: model_wizard.model.clone(),
                                    endpoint: model_wizard.endpoint.clone(),
                                    api_key: model_wizard.api_key.clone(),
                                };
                                ai_config = cfg;
                                let footer = match ai_config.save_to_disk().await {
                                    Ok(p) => format!("\x1b[32m✓\x1b[0m Saved    : {p}"),
                                    Err(e) => format!("\x1b[33m!\x1b[0m Active in session (not saved: {e})"),
                                };
                                let summary = model_wizard.format_transcript(true, &footer);
                                host.root.shell.append_output(bid, &summary);
                                host.root.shell.finish_block(bid, 0);
                            } else {
                                let footer = format!(
                                    "\x1b[33m✗\x1b[0m Cancelled — kept {}",
                                    ai_config.summary()
                                );
                                let summary = model_wizard.format_transcript(true, &footer);
                                host.root.shell.append_output(bid, &summary);
                                host.root.shell.finish_block(bid, 1);
                            }
                            model_wizard.clear();
                            host.root.on_shell_command_finished();
                        }
                        _ => {}
                    }
                }
                AppEffect::WizardCancelled { tag } => {
                    if tag.starts_with("model_") {
                        let bid = host.root.shell.push_block(
                            BlockKind::Command,
                            "/model",
                            BlockStatus::Active,
                        );
                        let include_key = tag == "model_confirm";
                        let footer = format!(
                            "\x1b[33m✗\x1b[0m Cancelled — kept {}",
                            ai_config.summary()
                        );
                        let summary = model_wizard.format_transcript(include_key, &footer);
                        host.root.shell.append_output(bid, &summary);
                        host.root.shell.finish_block(bid, 1);
                        model_wizard.clear();
                    }
                    host.root.on_shell_command_finished();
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
                        host.root.shell.clear_completions();
                        host.root.shell.footer_hint.clear();
                    } else if !res.candidates.is_empty() {
                        host.root.shell.set_completions(
                            res.candidates,
                            res.replace_start,
                            res.replace_end,
                        );
                    } else {
                        host.root.shell.clear_completions();
                        host.root.shell.footer_hint.clear();
                    }
                }
                AppEffect::LoadPaneDir {
                    pane,
                    dir,
                    focus_name,
                } => {
                    schedule_pane_load(
                        &mut host.root,
                        pane,
                        &dir,
                        focus_name.as_deref(),
                        &mut git_lru,
                        &pane_gens,
                        &mut pane_workers,
                        &bg_queue,
                        &host.handle,
                    )
                    .await;
                }
                AppEffect::RefreshBothPanes => {
                    let ld = host.root.panels.left.dir.clone();
                    let rd = host.root.panels.right.dir.clone();
                    let lf = host.root.panels.left.refresh_focus_name();
                    let rf = host.root.panels.right.refresh_focus_name();
                    schedule_pane_load(&mut host.root, 0, &ld, lf.as_deref(), &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue, &host.handle).await;
                    schedule_pane_load(&mut host.root, 1, &rd, rf.as_deref(), &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue, &host.handle).await;
                }
                AppEffect::OpenEditor { path } => {
                    let mut ed = Editor::open(path.clone(), false).await;
                    if let Some(head_bytes) =
                        gitcore::dir_status::head_blob_for_file(&path).await
                    {
                        let (head_lines, _) = ui::editor::encoding::decode_bytes(
                            &head_bytes,
                            ui::editor::encoding::detect_encoding(&head_bytes),
                        );
                        ed.set_diff_sides(head_lines, "HEAD", "working");
                    }
                    host.root.editor = Some(ed);
                }
                AppEffect::OpenGitNav { pane, dir } => {
                    if let Some((cached_nav, true)) = git_nav_lru.get(&dir) {
                        if pane == 0 {
                            host.root.panels.left.enter_git_nav(cached_nav);
                        } else {
                            host.root.panels.right.enter_git_nav(cached_nav);
                        }
                    } else {
                        let nav_limit = (height as usize).saturating_mul(2).max(200);
                        match ui::git_navigator::load_git_nav_state(&dir, nav_limit).await {
                            Ok(nav) => {
                                git_nav_lru.put(dir.clone(), nav.clone());
                                if pane == 0 {
                                    host.root.panels.left.enter_git_nav(nav);
                                } else {
                                    host.root.panels.right.enter_git_nav(nav);
                                }
                            }
                            Err(e) => {
                                host.root.show_error("Git Navigator", e);
                            }
                        }
                    }
                }
                AppEffect::OpenGitSnapshot {
                    pane,
                    repo_dir,
                    commit_oid,
                    commit_summary,
                    sub_path,
                } => {
                    match ui::git_navigator::load_snapshot_entries(&repo_dir, &commit_oid, &sub_path)
                        .await
                    {
                        Ok((parent_oid, entries)) => {
                            let snap = ui::git_navigator::GitSnapshotState {
                                repo_dir,
                                commit_oid,
                                parent_oid,
                                commit_summary,
                                sub_path,
                                entries,
                            };
                            if pane == 0 {
                                host.root.panels.left.enter_git_snapshot(snap);
                            } else {
                                host.root.panels.right.enter_git_snapshot(snap);
                            }
                        }
                        Err(e) => {
                            host.root.show_error("Git Snapshot", e);
                        }
                    }
                }
                AppEffect::OpenGitFileDiff {
                    repo_dir,
                    commit_oid,
                    parent_oid,
                    file_path,
                } => {
                    let cur_bytes =
                        ui::git_navigator::read_commit_blob(&repo_dir, &commit_oid, &file_path)
                            .await
                            .unwrap_or_default();
                    let short_cur = &commit_oid[..commit_oid.len().min(7)];
                    let mut ed = Editor::open_read_only_content(
                        format!("{file_path} @{short_cur}"),
                        cur_bytes,
                    );
                    if let Some(p_oid) = parent_oid {
                        let parent_bytes =
                            ui::git_navigator::read_commit_blob(&repo_dir, &p_oid, &file_path)
                                .await
                                .unwrap_or_default();
                        let (parent_lines, _) = ui::editor::encoding::decode_bytes(
                            &parent_bytes,
                            ui::editor::encoding::detect_encoding(&parent_bytes),
                        );
                        let short_p = &p_oid[..p_oid.len().min(7)];
                        ed.set_diff_sides(parent_lines, short_p, short_cur);
                        ed.diff_mode = true;
                    }
                    host.root.editor = Some(ed);
                }
                AppEffect::OpenCommitEditor {
                    pane,
                    repo_dir,
                    commit_oid,
                } => {
                    let nav_opt = if pane == 0 {
                        host.root.panels.left.git_nav.as_ref()
                    } else {
                        host.root.panels.right.git_nav.as_ref()
                    };
                    let found = nav_opt.and_then(|nav| {
                        nav.commits
                            .iter()
                            .enumerate()
                            .find(|(_, c)| c.oid_hex == commit_oid)
                            .map(|(idx, c)| (idx, c.clone()))
                    });
                    if let Some((idx, mut commit_copy)) = found {
                        if commit_copy.added.is_empty()
                            && commit_copy.updated.is_empty()
                            && commit_copy.deleted.is_empty()
                        {
                            if let Ok((a, u, d)) =
                                ui::git_navigator::load_commit_diff_on_demand(&repo_dir, &commit_oid)
                                    .await
                            {
                                commit_copy.added = a;
                                commit_copy.updated = u;
                                commit_copy.deleted = d;
                            }
                        }
                        host.root.commit_editor =
                            Some(ui::git_commit_editor::GitCommitEditor::from_commit(
                                repo_dir,
                                &commit_copy,
                                idx == 0,
                                idx + 1,
                            ));
                    }
                }
                AppEffect::SaveCommitEditor => {
                    if let Some(ce) = host.root.commit_editor.as_mut() {
                        match ce.save_rewrite().await {
                            Ok(_) => {
                                let repo_dir = ce.repo_dir.clone();
                                let active_pane = host.root.panels.active_pane;
                                let nav_limit = (height as usize).saturating_mul(2).max(200);
                                if let Ok(nav) =
                                    ui::git_navigator::load_git_nav_state(&repo_dir, nav_limit).await
                                {
                                    if active_pane == 0 {
                                        host.root.panels.left.enter_git_nav(nav);
                                    } else {
                                        host.root.panels.right.enter_git_nav(nav);
                                    }
                                }
                            }
                            Err(e) => {
                                ce.status_msg = format!("Error: {e}");
                            }
                        }
                    }
                }
                AppEffect::SaveAndCloseCommitEditor => {
                    let mut saved_repo = None;
                    if let Some(ce) = host.root.commit_editor.as_mut() {
                        match ce.save_rewrite().await {
                            Ok(_) => {
                                saved_repo = Some(ce.repo_dir.clone());
                            }
                            Err(e) => {
                                ce.status_msg = format!("Error: {e}");
                            }
                        }
                    }
                    if let Some(repo_dir) = saved_repo {
                        host.root.commit_editor = None;
                        let active_pane = host.root.panels.active_pane;
                        let nav_limit = (height as usize).saturating_mul(2).max(200);
                        if let Ok(nav) =
                            ui::git_navigator::load_git_nav_state(&repo_dir, nav_limit).await
                        {
                            if active_pane == 0 {
                                host.root.panels.left.enter_git_nav(nav);
                            } else {
                                host.root.panels.right.enter_git_nav(nav);
                            }
                        }
                    }
                }
                AppEffect::SaveEditor => {
                    if let Some(ed) = host.root.editor.as_mut() {
                        ed.save().await;
                    }
                }
                AppEffect::SaveAndCloseEditor => {
                    let mut was_standalone = false;
                    if let Some(ed) = host.root.editor.as_mut() {
                        ed.save().await;
                        was_standalone = ed.standalone;
                    }
                    host.root.editor = None;
                    if let Some((rcwd, onto, todo_path)) = pending_rebase_todo.take() {
                        let todo_text = std::fs::read_to_string(&todo_path)
                            .await
                            .unwrap_or_default();
                        let args = vec![
                            String::from("rebase"),
                            String::from("-i"),
                            String::from("--todo"),
                            todo_text,
                            onto,
                        ];
                        let res = git_builtin::run_git(&rcwd, &args).await;
                        let bid = host.root.shell.push_block(
                            BlockKind::Command,
                            "git rebase -i",
                            BlockStatus::Active,
                        );
                        if !res.stdout.is_empty() {
                            host.root.shell.append_output(bid, &res.stdout);
                        }
                        if !res.stderr.is_empty() {
                            host.root.shell.append_output(bid, &res.stderr);
                        }
                        host.root.shell.finish_block(bid, res.exit_code);
                        let ld = host.root.panels.left.dir.clone();
                        let rd = host.root.panels.right.dir.clone();
                        schedule_pane_load(&mut host.root, 0, &ld, None, &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue, &host.handle).await;
                        schedule_pane_load(&mut host.root, 1, &rd, None, &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue, &host.handle).await;
                        host.root.on_shell_command_finished();
                    }
                    if was_standalone {
                        should_quit = true;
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
                    let target = if name.starts_with('/')
                        || (name.len() >= 2 && name.as_bytes()[1] == b':')
                    {
                        name
                    } else {
                        file_ops::join_path(&dir, &name)
                    };
                    if let Err(e) = create_dir_all_async(&target).await {
                        host.root
                            .show_error("Make Directory Failed", format!("{target}: {e}"));
                    }
                    let active_pane = host.root.panels.active_pane;
                    schedule_pane_load(&mut host.root, active_pane, &dir, None, &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue, &host.handle).await;
                }
                AppEffect::CopyToClipboard(text) => {
                    host.handle.copy_to_clipboard(text);
                }
                AppEffect::CancelFileOp => {
                    active_file_op = None;
                    let ld = host.root.panels.left.dir.clone();
                    let rd = host.root.panels.right.dir.clone();
                    schedule_pane_load(&mut host.root, 0, &ld, None, &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue, &host.handle).await;
                    schedule_pane_load(&mut host.root, 1, &rd, None, &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue, &host.handle).await;
                }
                AppEffect::FileOpCollision { action } => {
                    use ui::dialog::CollisionAction;
                    if let Some(op) = active_file_op.as_mut() {
                        op.waiting_collision = false;
                        match action {
                            CollisionAction::Cancel => {
                                active_file_op = None;
                                host.root.dialog = None;
                                let ld = host.root.panels.left.dir.clone();
                                let rd = host.root.panels.right.dir.clone();
                                schedule_pane_load(&mut host.root, 0, &ld, None, &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue, &host.handle).await;
                                schedule_pane_load(&mut host.root, 1, &rd, None, &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue, &host.handle).await;
                                continue;
                            }
                            CollisionAction::Skip => {
                                op.index += 1;
                            }
                            CollisionAction::SkipAll => {
                                op.skip_all = true;
                                op.index += 1;
                            }
                            CollisionAction::Overwrite => {
                                let src = op.items[op.index].src.clone();
                                let dst = op.items[op.index].dst.clone();
                                let res = match op.kind {
                                    FileOpKind::Copy => std::fs::copy(&src, &dst).await.map(|_| ()),
                                    FileOpKind::Move => match std::fs::rename(&src, &dst).await {
                                        Ok(()) => Ok(()),
                                        Err(_) => match std::fs::copy(&src, &dst).await {
                                            Ok(_) => std::fs::remove_file(&src).await,
                                            Err(e) => Err(e),
                                        },
                                    },
                                    FileOpKind::Delete => Ok(()),
                                };
                                if let Err(e) = res {
                                    active_file_op = None;
                                    host.root.show_error(
                                        "File Operation Failed",
                                        format!("{src} -> {dst}: {e}"),
                                    );
                                    continue;
                                }
                                op.index += 1;
                            }
                            CollisionAction::OverwriteAll => {
                                op.overwrite_all = true;
                            }
                        }
                        step_file_op_once(&mut host, &mut active_file_op, &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue).await;
                    }
                }
                AppEffect::Copy { sources, dest } => {
                    let items = expand_copy_move_items(sources, &dest, false).await;
                    active_file_op = Some(FileOpTask {
                        kind: FileOpKind::Copy,
                        items,
                        index: 0,
                        done_bytes: 0,
                        started_at: Instant::now(),
                        skip_all: false,
                        overwrite_all: false,
                        waiting_collision: false,
                    });
                    step_file_op_once(&mut host, &mut active_file_op, &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue).await;
                }
                AppEffect::Move { sources, dest } => {
                    let items = expand_copy_move_items(sources, &dest, true).await;
                    active_file_op = Some(FileOpTask {
                        kind: FileOpKind::Move,
                        items,
                        index: 0,
                        done_bytes: 0,
                        started_at: Instant::now(),
                        skip_all: false,
                        overwrite_all: false,
                        waiting_collision: false,
                    });
                    step_file_op_once(&mut host, &mut active_file_op, &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue).await;
                }
                AppEffect::Delete { targets } => {
                    let items = expand_delete_items(targets).await;
                    active_file_op = Some(FileOpTask {
                        kind: FileOpKind::Delete,
                        items,
                        index: 0,
                        done_bytes: 0,
                        started_at: Instant::now(),
                        skip_all: false,
                        overwrite_all: false,
                        waiting_collision: false,
                    });
                    step_file_op_once(&mut host, &mut active_file_op, &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue).await;
                }
                AppEffect::FindFiles {
                    dir,
                    path_glob,
                    content_query,
                    max_results,
                } => {
                    let label = if content_query.is_empty() {
                        format!("find {path_glob}")
                    } else {
                        format!("find {path_glob} ~ {content_query}")
                    };
                    let bid = host
                        .root
                        .shell
                        .push_block(BlockKind::Command, &label, BlockStatus::Active);
                    let matches = run_find_files(&dir, &path_glob, &content_query, max_results).await;
                    if matches.is_empty() {
                        host.root.shell.append_output(bid, "(no matches)\n");
                    } else {
                        for m in &matches {
                            host.root.shell.append_output(bid, m);
                            host.root.shell.append_output(bid, "\n");
                        }
                        if matches.len() >= max_results {
                            host.root.shell.append_output(
                                bid,
                                &format!("(stopped at {max_results} matches)\n"),
                            );
                        }
                    }
                    host.root.shell.finish_block(bid, 0);
                    host.root.on_shell_command_finished();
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
                        host.root.on_shell_command_finished();
                        continue;
                    }
                    if line.starts_with("/model") {
                        let args = line.strip_prefix("/model").unwrap_or("").trim();
                        if args.is_empty() {
                            model_wizard.clear();
                            host.root.wizard = Some(ui::wizard::WizardWidget::choose(
                                "model_provider",
                                "AI Model Setup — Provider",
                                format!("Current: {} — choose provider:", ai_config.summary()),
                                vec![
                                    String::from("Gemini"),
                                    String::from("OpenAI"),
                                    String::from("Anthropic"),
                                    String::from("Ollama"),
                                ],
                            ));
                            continue;
                        }
                        let bid = host
                            .root
                            .shell
                            .push_block(BlockKind::Command, &line, BlockStatus::Active);
                        let reply = match ai::ModelConfig::parse_command(args) {
                            Ok(cfg) => {
                                ai_config = cfg;
                                let saved_note = match ai_config.save_to_disk().await {
                                    Ok(p) => format!(" (saved to {p})"),
                                    Err(_) => String::new(),
                                };
                                format!("Model updated: {}{saved_note}", ai_config.summary())
                            }
                            Err(e) => e,
                        };
                        host.root.shell.append_output(bid, &reply);
                        host.root.shell.append_output(bid, "\n");
                        host.root.shell.finish_block(bid, 0);
                        host.root.on_shell_command_finished();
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
                        host.root.on_shell_command_finished();
                        continue;
                    }
                    if let Some(rest) = line.strip_prefix("/job ") {
                        let bid = host
                            .root
                            .shell
                            .push_block(BlockKind::Command, &line, BlockStatus::Active);
                        if let Ok(jid) = rest.trim().parse::<u64>() {
                            jobs.drain_live_buffered(jid);
                            match jobs.read_output(jid) {
                                Some((lines, status)) => {
                                    let st = match status {
                                        Some(c) => format!("exit {c}"),
                                        None => String::from("running"),
                                    };
                                    host.root.shell.append_output(bid, &format!("[job #{jid} {st}]\n"));
                                    for l in lines {
                                        host.root.shell.append_output(bid, &l);
                                        host.root.shell.append_output(bid, "\n");
                                    }
                                }
                                None => host.root.shell.append_output(bid, &format!("unknown job #{jid}\n")),
                            }
                        } else {
                            host.root.shell.append_output(bid, "usage: /job <id>\n");
                        }
                        host.root.shell.finish_block(bid, 0);
                        host.root.on_shell_command_finished();
                        continue;
                    }
                    if line == "/mount" || line.starts_with("/mount ") {
                        let bid = host
                            .root
                            .shell
                            .push_block(BlockKind::Command, &line, BlockStatus::Active);
                        host.root.shell.append_output(
                            bid,
                            &format!("Workspace root mounted at {cwd_now} (strictly async PAL/VFS)\n"),
                        );
                        host.root.shell.finish_block(bid, 0);
                        host.root.on_shell_command_finished();
                        continue;
                    }
                    if line == "/download" || line.starts_with("/download ") {
                        let bid = host
                            .root
                            .shell
                            .push_block(BlockKind::Command, &line, BlockStatus::Active);
                        host.root.shell.append_output(
                            bid,
                            &format!("Kabibi v{} (rust vegetable) — self-contained cross-platform binary.\n", cli::VERSION),
                        );
                        host.root.shell.finish_block(bid, 0);
                        host.root.on_shell_command_finished();
                        continue;
                    }
                    if line == "/update" {
                        let bid = host
                            .root
                            .shell
                            .push_block(BlockKind::Command, &line, BlockStatus::Active);
                        host.root.shell.append_output(
                            bid,
                            &format!("Kabibi v{} (rust) is up to date.\n", cli::VERSION),
                        );
                        host.root.shell.finish_block(bid, 0);
                        host.root.on_shell_command_finished();
                        continue;
                    }

                    // Interactive `git rebase -i <onto>`: open todo script in Kabibi's built-in Editor.
                    if let Some(rest) = line.strip_prefix("git rebase -i") {
                        let onto = rest.trim();
                        if !onto.is_empty() && !onto.contains("--todo") {
                            let log_res = git_builtin::run_git(
                                &cwd_now,
                                &[String::from("log"), String::from("--oneline"), String::from("-n"), String::from("12")],
                            )
                            .await;
                            let mut todo = format!(
                                "# Interactive rebase onto {onto}\n# Commands: pick, reword, squash, fixup, drop\n"
                            );
                            for l in log_res.stdout.lines().rev() {
                                if !l.trim().is_empty() {
                                    todo.push_str(&format!("pick {l}\n"));
                                }
                            }
                            let todo_path = file_ops::join_path(&cwd_now, ".git/KABIBI_REBASE_TODO");
                            if std::fs::write(&todo_path, todo.as_bytes()).await.is_ok() {
                                pending_rebase_todo = Some((cwd_now.clone(), onto.to_string(), todo_path.clone()));
                                host.root.editor = Some(Editor::open(todo_path, false).await);
                                continue;
                            }
                        }
                    }

                    // 0+1. Unified in-process pipeline runner for coreutils, `git_builtin`, and `more` pager.
                    let env = build_coreutil_env(&cwd_now, width as usize, height as usize);
                    if let Some(outcome) = coreutil_ctx::try_run_in_process_pipeline(
                        &line,
                        &cwd_now,
                        &env,
                        width as usize,
                        height as usize,
                        true,
                    )
                    .await
                    {
                        if outcome.page_output {
                            host.root.pager = Some(ui::pager::PagerWidget::new(
                                line.clone(),
                                outcome.stdout,
                            ));
                        } else {
                            let bid = host.root.shell.push_block(
                                BlockKind::Command,
                                &line,
                                BlockStatus::Active,
                            );
                            if !outcome.stdout.is_empty() {
                                host.root.shell.append_output(bid, &outcome.stdout);
                            }
                            if !outcome.stderr.is_empty() {
                                host.root.shell.append_output(bid, &outcome.stderr);
                            }
                            host.root.shell.finish_block(bid, outcome.exit_code);
                        }
                        if outcome.mutated_fs {
                            let ld = host.root.panels.left.dir.clone();
                            let rd = host.root.panels.right.dir.clone();
                            schedule_pane_load(&mut host.root, 0, &ld, None, &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue, &host.handle).await;
                            schedule_pane_load(&mut host.root, 1, &rd, None, &mut git_lru, &pane_gens, &mut pane_workers, &bg_queue, &host.handle).await;
                        }
                        host.root.on_shell_command_finished();
                        continue;
                    }

                    // 2. Route via 3-way classifier: AI vs persistent `/bin/sh`.
                    match classify_input(&line, disable_ai) {
                        InputRoute::Ai if !disable_ai => {
                            let bid = host.root.shell.push_block(
                                BlockKind::AiTurn,
                                &line,
                                BlockStatus::Active,
                            );
                            if let Some(tool) = ai::parse_tool_call(&line) {
                                let reply = ai::execute_tool(tool, &cwd_now, &mut jobs).await;
                                host.root.shell.append_output(bid, &reply);
                                host.root.shell.append_output(bid, "\n");
                                host.root.shell.finish_block(bid, 0);
                                host.root.on_shell_command_finished();
                            } else if ai_config.can_stream_live() {
                                // Run live token-by-token SSE streaming cooperatively off the UI loop
                                // so tokens render as they arrive and Ctrl+C cancels immediately.
                                let cfg_clone = ai_config.clone();
                                let line_owned = line.clone();
                                let cwd_owned = cwd_now.clone();
                                let mut hist_owned = ai_history.clone();
                                let tokens = Rc::new(RefCell::new(VecDeque::new()));
                                let tokens_tx = Rc::clone(&tokens);
                                let h_tx = host.handle.clone();
                                host.root.shell.running = true;
                                host.root.shell.set_spinner(bid, 0, "thinking…");
                                active_ai_turn = Some(ActiveAiTurn {
                                    block_id: bid,
                                    tokens,
                                    fut: Box::pin(async move {
                                        let mut local_jobs = JobTable::new();
                                        let _ = ai::run_agent_turn_streaming(
                                            &cfg_clone,
                                            &line_owned,
                                            &mut hist_owned,
                                            &cwd_owned,
                                            &mut local_jobs,
                                            |chunk| {
                                                tokens_tx.borrow_mut().push_back(chunk.to_string());
                                                h_tx.invalidate();
                                            },
                                        )
                                        .await;
                                        hist_owned
                                    }),
                                });
                            } else {
                                let reply = format!(
                                    "AI not configured ({}). Run /model <provider> <model> [endpoint] [api_key]",
                                    ai_config.summary()
                                );
                                host.root.shell.append_output(bid, &reply);
                                host.root.shell.append_output(bid, "\n");
                                host.root.shell.finish_block(bid, 0);
                                host.root.on_shell_command_finished();
                            }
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

    // Clean exit teardown: close any open panels or fullscreen overlays and render a final
    // shell-only frame before `finish_exit()` so exiting never leaves blue panels on screen.
    if host.root.panels_visible
        || host.root.editor.is_some()
        || host.root.commit_editor.is_some()
        || host.root.pager.is_some()
        || host.root.dialog.is_some()
        || host.root.wizard.is_some()
    {
        host.root.editor = None;
        host.root.commit_editor = None;
        host.root.pager = None;
        host.root.dialog = None;
        host.root.wizard = None;
        host.root.set_panels_visible(false);
        let cleanup_ansi = host.run_frame(width as usize, height as usize);
        if !cleanup_ansi.is_empty() {
            write_all(&mut out, cleanup_ansi.as_bytes()).await;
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
