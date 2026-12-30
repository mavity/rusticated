use std::io::{AsyncRead, AsyncWrite};
use std::process::{Child, ChildStderr, ChildStdin, ChildStdout, Command, Stdio};

#[derive(Clone, Debug)]
pub struct CommandBlock {
    pub id: u64,
    pub command: String,
    pub cwd: String,
    pub lines: Vec<String>,
    pub exit_code: Option<i32>,
}

impl CommandBlock {
    pub fn render_lines(&self) -> Vec<String> {
        let mut out = Vec::new();
        let status = match self.exit_code {
            Some(0) => String::new(),
            Some(code) => format!(" [exit {}]", code),
            None => String::from(" [running]"),
        };
        out.push(format!("$ {}{}", self.command, status));
        for line in &self.lines {
            out.push(format!("  {}", line));
        }
        out
    }
}

pub struct CommandResult {
    pub lines: Vec<String>,
    pub exit_code: i32,
    pub cwd: Option<String>,
}

pub enum ShellStep {
    Output,
    Done { exit_code: i32, cwd: Option<String> },
    Eof,
}

pub struct LiveShell {
    _child: Child,
    stdin: ChildStdin,
    stdout: ChildStdout,
    stderr: Option<ChildStderr>,
    stdout_buf: Vec<u8>,
    stderr_buf: Vec<u8>,
}

impl std::fmt::Debug for LiveShell {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("LiveShell").finish_non_exhaustive()
    }
}

/// Persistent asynchronous interactive `/bin/sh` session preserving variables,
/// exports, functions, and working directory across prompt commands.
pub struct ShellSession {
    live: Option<LiveShell>,
    seq: u64,
    last_cwd: String,
    term_cols: usize,
    term_rows: usize,
}

impl ShellSession {
    pub fn new() -> Self {
        Self {
            live: None,
            seq: 0,
            last_cwd: String::new(),
            term_cols: 80,
            term_rows: 24,
        }
    }

    /// Updates logical terminal dimensions propagated via `COLUMNS`/`LINES` to `/bin/sh`.
    pub fn set_terminal_size(&mut self, cols: usize, rows: usize) {
        self.term_cols = cols.max(1);
        self.term_rows = rows.max(1);
    }

    /// Sends `Ctrl+C` (`\x03`) interrupt to the running child process's stdin,
    /// dropping the child handle if the stdin pipe is already closed.
    pub async fn send_sigint(&mut self) -> bool {
        let ok = if let Some(live) = self.live.as_mut() {
            write_all_stdin(&mut live.stdin, b"\x03").await.is_ok()
        } else {
            return false;
        };
        if !ok {
            self.live = None;
        }
        true
    }

    /// Forwards raw interactive input bytes to the running shell's stdin pipe.
    pub async fn send_input(&mut self, bytes: &[u8]) -> bool {
        let Some(live) = self.live.as_mut() else {
            return false;
        };
        write_all_stdin(&mut live.stdin, bytes).await.is_ok()
    }

    async fn ensure_started(&mut self, initial_cwd: &str) -> Result<&mut LiveShell, String> {
        if self.live.is_none() {
            let mut cmd = Command::new("/bin/sh");
            if !initial_cwd.is_empty() {
                cmd.current_dir(initial_cwd);
            }
            cmd.env("TERM", "xterm-256color")
                .env("COLORTERM", "truecolor")
                .env("COLUMNS", self.term_cols.to_string())
                .env("LINES", self.term_rows.to_string());
            cmd.stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped());
            let mut child = cmd.spawn().await.map_err(|e| format!("sh: {:?}", e))?;
            let stdin = child
                .stdin
                .take()
                .ok_or_else(|| String::from("sh: missing stdin pipe"))?;
            let stdout = child
                .stdout
                .take()
                .ok_or_else(|| String::from("sh: missing stdout pipe"))?;
            let stderr = child.stderr.take();
            self.last_cwd = initial_cwd.to_string();
            self.live = Some(LiveShell {
                _child: child,
                stdin,
                stdout,
                stderr,
                stdout_buf: Vec::new(),
                stderr_buf: Vec::new(),
            });
        }
        Ok(self.live.as_mut().unwrap())
    }

    /// Terminates the current persistent `/bin/sh` child (used for `Ctrl+C` cancellation).
    /// The next command automatically respawns a fresh shell in the active directory.
    pub fn abort(&mut self) {
        self.live = None;
        self.last_cwd.clear();
    }

    /// Detaches the running `/bin/sh` child without killing it so it can continue running
    /// in the background inside `JobTable` (live `^B` / timeout ejection).
    pub fn detach_live(&mut self) -> Option<LiveShell> {
        self.last_cwd.clear();
        self.live.take()
    }

    /// Starts a command asynchronously on the persistent `/bin/sh` session and returns
    /// the unique OSC-777 sideband frame prefix to pass to `poll_output`.
    pub async fn start_command(&mut self, command: &str, current_cwd: &str) -> Result<String, String> {
        self.seq = self.seq.saturating_add(1);
        let token_id = self.seq;
        let frame_prefix = format!("\x1b]777;kabibi;done;{token_id};");

        self.ensure_started(current_cwd).await?;

        let mut payload = String::new();
        if !current_cwd.is_empty() && current_cwd != self.last_cwd {
            payload.push_str("cd '");
            payload.push_str(&current_cwd.replace('\'', "'\\''"));
            payload.push_str("'\n");
        }
        payload.push_str(command);
        payload.push_str(&format!(
            "\n__ks=$?; printf '\\033]777;kabibi;done;{token_id};%d;%s\\007\\n' \"$__ks\" \"$PWD\"\n"
        ));

        let live = self.live.as_mut().unwrap();
        if write_all_stdin(&mut live.stdin, payload.as_bytes()).await.is_err() {
            self.live = None;
            return Err(String::from("sh: broken stdin pipe"));
        }
        Ok(frame_prefix)
    }

    /// Polls one async chunk of raw stdout/stderr bytes from a running command,
    /// preserving `\r` progress bars, partial lines, and ANSI sequences for live VT rendering
    /// while cleanly stripping the OSC-777 completion sentinel.
    pub async fn poll_raw_chunk(
        &mut self,
        sentinel_prefix: &str,
        out_chunk: &mut String,
    ) -> ShellStep {
        let Some(live) = self.live.as_mut() else {
            return ShellStep::Eof;
        };

        if let Some((code, pwd)) = drain_raw_until_sentinel(&mut live.stdout_buf, sentinel_prefix, out_chunk) {
            drain_raw_stderr(&mut live.stderr_buf, out_chunk);
            if let Some(ref p) = pwd {
                self.last_cwd = p.clone();
            }
            return ShellStep::Done {
                exit_code: code,
                cwd: pwd,
            };
        }
        drain_raw_stderr(&mut live.stderr_buf, out_chunk);

        let mut eof = false;
        if let Some(ref mut err_pipe) = live.stderr {
            match std::rt::select(
                live.stdout.read(Vec::with_capacity(4096)),
                err_pipe.read(Vec::with_capacity(4096)),
            )
            .await
            {
                std::rt::Either::Left((res, chunk)) => match res {
                    Ok(0) | Err(_) => eof = true,
                    Ok(n) => live.stdout_buf.extend_from_slice(&chunk[..n]),
                },
                std::rt::Either::Right((res, chunk)) => match res {
                    Ok(0) | Err(_) => live.stderr = None,
                    Ok(n) => live.stderr_buf.extend_from_slice(&chunk[..n]),
                },
            }
        } else {
            let (res, chunk) = live.stdout.read(Vec::with_capacity(4096)).await;
            match res {
                Ok(0) | Err(_) => eof = true,
                Ok(n) => live.stdout_buf.extend_from_slice(&chunk[..n]),
            }
        }

        if let Some((code, pwd)) = drain_raw_until_sentinel(&mut live.stdout_buf, sentinel_prefix, out_chunk) {
            drain_raw_stderr(&mut live.stderr_buf, out_chunk);
            if let Some(ref p) = pwd {
                self.last_cwd = p.clone();
            }
            return ShellStep::Done {
                exit_code: code,
                cwd: pwd,
            };
        }
        drain_raw_stderr(&mut live.stderr_buf, out_chunk);

        if eof {
            if let Some(live) = self.live.take() {
                if !live.stdout_buf.is_empty() {
                    out_chunk.push_str(&String::from_utf8_lossy(&live.stdout_buf));
                }
                if !live.stderr_buf.is_empty() {
                    out_chunk.push_str(&String::from_utf8_lossy(&live.stderr_buf));
                }
            }
            return ShellStep::Eof;
        }

        ShellStep::Output
    }

    /// Polls one async chunk of stdout/stderr from a running command, appending complete
    /// lines to `out_lines` for live streaming rendering.
    #[allow(dead_code)]
    pub async fn poll_output(&mut self, sentinel_prefix: &str, out_lines: &mut Vec<String>) -> ShellStep {
        let Some(live) = self.live.as_mut() else {
            return ShellStep::Eof;
        };

        if let Some((code, pwd)) = drain_complete_lines(&mut live.stdout_buf, sentinel_prefix, out_lines) {
            drain_stderr_lines(&mut live.stderr_buf, out_lines, true);
            if let Some(ref p) = pwd {
                self.last_cwd = p.clone();
            }
            return ShellStep::Done {
                exit_code: code,
                cwd: pwd,
            };
        }
        drain_stderr_lines(&mut live.stderr_buf, out_lines, false);

        let mut eof = false;
        if let Some(ref mut err_pipe) = live.stderr {
            match std::rt::select(
                live.stdout.read(Vec::with_capacity(4096)),
                err_pipe.read(Vec::with_capacity(4096)),
            )
            .await
            {
                std::rt::Either::Left((res, chunk)) => match res {
                    Ok(0) | Err(_) => eof = true,
                    Ok(n) => live.stdout_buf.extend_from_slice(&chunk[..n]),
                },
                std::rt::Either::Right((res, chunk)) => match res {
                    Ok(0) | Err(_) => live.stderr = None,
                    Ok(n) => live.stderr_buf.extend_from_slice(&chunk[..n]),
                },
            }
        } else {
            let (res, chunk) = live.stdout.read(Vec::with_capacity(4096)).await;
            match res {
                Ok(0) | Err(_) => eof = true,
                Ok(n) => live.stdout_buf.extend_from_slice(&chunk[..n]),
            }
        }

        if let Some((code, pwd)) = drain_complete_lines(&mut live.stdout_buf, sentinel_prefix, out_lines) {
            drain_stderr_lines(&mut live.stderr_buf, out_lines, true);
            if let Some(ref p) = pwd {
                self.last_cwd = p.clone();
            }
            return ShellStep::Done {
                exit_code: code,
                cwd: pwd,
            };
        }
        drain_stderr_lines(&mut live.stderr_buf, out_lines, false);

        if eof {
            if let Some(live) = self.live.take() {
                if !live.stdout_buf.is_empty() {
                    let tail = String::from_utf8_lossy(&live.stdout_buf);
                    for l in tail.lines() {
                        out_lines.push(l.to_string());
                    }
                }
                if !live.stderr_buf.is_empty() {
                    let tail = String::from_utf8_lossy(&live.stderr_buf);
                    for l in tail.lines() {
                        out_lines.push(l.to_string());
                    }
                }
            }
            return ShellStep::Eof;
        }

        ShellStep::Output
    }

    #[allow(dead_code)]
    pub async fn execute(&mut self, command: &str, current_cwd: &str) -> CommandResult {
        let sentinel_prefix = match self.start_command(command, current_cwd).await {
            Ok(s) => s,
            Err(msg) => {
                return CommandResult {
                    lines: vec![msg],
                    exit_code: 127,
                    cwd: None,
                };
            }
        };
        let mut lines = Vec::new();
        loop {
            match self.poll_output(&sentinel_prefix, &mut lines).await {
                ShellStep::Output => {}
                ShellStep::Done { exit_code, cwd } => {
                    return CommandResult {
                        lines,
                        exit_code,
                        cwd,
                    };
                }
                ShellStep::Eof => {
                    return CommandResult {
                        lines,
                        exit_code: 0,
                        cwd: None,
                    };
                }
            }
        }
    }
}

async fn write_all_stdin(stdin: &mut ChildStdin, bytes: &[u8]) -> Result<(), ()> {
    let mut buf = bytes.to_vec();
    while !buf.is_empty() {
        let (res, mut returned) = stdin.write(buf).await;
        match res {
            Ok(0) | Err(_) => return Err(()),
            Ok(written) => {
                buf = returned.split_off(written);
            }
        }
    }
    Ok(())
}

fn drain_complete_lines(
    buf: &mut Vec<u8>,
    frame_prefix: &str,
    out_lines: &mut Vec<String>,
) -> Option<(i32, Option<String>)> {
    while let Some(nl) = buf.iter().position(|&b| b == b'\n') {
        let raw_line: Vec<u8> = buf.drain(..=nl).collect();
        let trimmed = raw_line
            .strip_suffix(b"\n")
            .unwrap_or(&raw_line)
            .strip_suffix(b"\r")
            .unwrap_or_else(|| raw_line.strip_suffix(b"\n").unwrap_or(&raw_line));
        let line = String::from_utf8_lossy(trimmed);
        if let Some(pos) = line.find(frame_prefix) {
            let rest = &line[pos + frame_prefix.len()..];
            if let Some(bel) = rest.find('\x07') {
                let inner = &rest[..bel];
                if let Some((code_str, pwd_str)) = inner.split_once(';') {
                    if pos > 0 {
                        out_lines.push(line[..pos].to_string());
                    }
                    let code = code_str.parse::<i32>().unwrap_or(0);
                    let pwd = if pwd_str.is_empty() {
                        None
                    } else {
                        Some(pwd_str.to_string())
                    };
                    return Some((code, pwd));
                }
            }
        }
        out_lines.push(line.into_owned());
    }
    None
}

fn drain_raw_stderr(buf: &mut Vec<u8>, out_chunk: &mut String) {
    if !buf.is_empty() {
        out_chunk.push_str(&String::from_utf8_lossy(buf));
        buf.clear();
    }
}

fn drain_raw_until_sentinel(
    buf: &mut Vec<u8>,
    sentinel_prefix: &str,
    out_chunk: &mut String,
) -> Option<(i32, Option<String>)> {
    let needle = sentinel_prefix.as_bytes();
    if needle.is_empty() {
        return None;
    }
    if let Some(pos) = buf.windows(needle.len()).position(|w| w == needle) {
        if pos > 0 {
            out_chunk.push_str(&String::from_utf8_lossy(&buf[..pos]));
        }
        // Look for BEL (`\x07`) terminator of the OSC-777 frame.
        let after_prefix = &buf[pos + needle.len()..];
        if let Some(bel_rel) = after_prefix.iter().position(|&b| b == 0x07) {
            let payload = String::from_utf8_lossy(&after_prefix[..bel_rel]);
            let mut parts = payload.splitn(2, ';');
            let code = parts
                .next()
                .and_then(|s| s.parse::<i32>().ok())
                .unwrap_or(0);
            let pwd = parts
                .next()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let mut consume = pos + needle.len() + bel_rel + 1;
            if buf.get(consume) == Some(&b'\r') {
                consume += 1;
            }
            if buf.get(consume) == Some(&b'\n') {
                consume += 1;
            }
            buf.drain(..consume);
            return Some((code, pwd));
        }
        // Incomplete OSC-777 frame: keep from `pos` onward until BEL arrives.
        buf.drain(..pos);
        return None;
    }

    // Hold back at most the longest suffix of `buf` that is a prefix of `needle`.
    let max_hold = (needle.len() - 1).min(buf.len());
    let mut hold = 0usize;
    for k in (1..=max_hold).rev() {
        if buf[buf.len() - k..] == needle[..k] {
            hold = k;
            break;
        }
    }
    let emit_len = buf.len() - hold;
    if emit_len > 0 {
        out_chunk.push_str(&String::from_utf8_lossy(&buf[..emit_len]));
        buf.drain(..emit_len);
    }
    None
}

fn drain_stderr_lines(buf: &mut Vec<u8>, out_lines: &mut Vec<String>, flush_partial: bool) {
    while let Some(nl) = buf.iter().position(|&b| b == b'\n') {
        let raw_line: Vec<u8> = buf.drain(..=nl).collect();
        let trimmed = raw_line
            .strip_suffix(b"\n")
            .unwrap_or(&raw_line)
            .strip_suffix(b"\r")
            .unwrap_or_else(|| raw_line.strip_suffix(b"\n").unwrap_or(&raw_line));
        out_lines.push(String::from_utf8_lossy(trimmed).into_owned());
    }
    if flush_partial && !buf.is_empty() {
        let rest: Vec<u8> = buf.drain(..).collect();
        out_lines.push(String::from_utf8_lossy(&rest).into_owned());
    }
}

/// An isolated background command ejected from the foreground shell (`run` timeout or `^B`),
/// addressable by `id` for `run_read` / `run_send` inspection.
#[derive(Debug)]
pub struct EjectedJob {
    pub id: u64,
    pub command: String,
    pub cwd: String,
    pub output: Vec<String>,
    pub stdin_queue: Vec<String>,
    pub exit_code: Option<i32>,
    live: Option<LiveShell>,
    sentinel: String,
}

/// Registry of ejected background jobs supporting `run_read` and `run_send`.
#[derive(Default, Debug)]
pub struct JobTable {
    next_id: u64,
    jobs: Vec<EjectedJob>,
}

impl JobTable {
    pub fn new() -> Self {
        Self {
            next_id: 1,
            jobs: Vec::new(),
        }
    }

    /// Ejects a running command into the background table and returns its assigned job ID.
    pub fn eject(&mut self, command: String, cwd: String, initial_output: Vec<String>) -> u64 {
        let id = self.next_id;
        self.next_id = self.next_id.saturating_add(1);
        self.jobs.push(EjectedJob {
            id,
            command,
            cwd,
            output: initial_output,
            stdin_queue: Vec::new(),
            exit_code: None,
            live: None,
            sentinel: String::new(),
        });
        id
    }

    /// Ejects a **live** running `LiveShell` into the background table without killing it,
    /// so it continues executing, streaming output, and accepting `send_input_async`.
    pub fn eject_live(
        &mut self,
        command: String,
        cwd: String,
        initial_output: Vec<String>,
        live: LiveShell,
        sentinel: String,
    ) -> u64 {
        let id = self.next_id;
        self.next_id = self.next_id.saturating_add(1);
        self.jobs.push(EjectedJob {
            id,
            command,
            cwd,
            output: initial_output,
            stdin_queue: Vec::new(),
            exit_code: None,
            live: Some(live),
            sentinel,
        });
        id
    }

    /// Writes `text` directly to a live ejected job's stdin (and records it in `stdin_queue`).
    pub async fn send_input_live(&mut self, id: u64, text: String) -> bool {
        let Some(job) = self
            .jobs
            .iter_mut()
            .find(|j| j.id == id && j.exit_code.is_none())
        else {
            return false;
        };
        job.stdin_queue.push(text.clone());
        if let Some(ref mut live) = job.live {
            return write_all_stdin(&mut live.stdin, text.as_bytes()).await.is_ok();
        }
        true
    }

    /// Drains any buffered output lines or completion status from a live ejected job.
    pub fn drain_live_buffered(&mut self, id: u64) {
        let Some(job) = self.jobs.iter_mut().find(|j| j.id == id) else {
            return;
        };
        if let Some(ref mut live) = job.live {
            if let Some((code, _)) =
                drain_complete_lines(&mut live.stdout_buf, &job.sentinel, &mut job.output)
            {
                drain_stderr_lines(&mut live.stderr_buf, &mut job.output, true);
                job.exit_code = Some(code);
                job.live = None;
            } else {
                drain_stderr_lines(&mut live.stderr_buf, &mut job.output, false);
            }
        }
    }

    /// Appends streamed output lines to an ejected job.
    #[allow(dead_code)]
    pub fn push_output(&mut self, id: u64, lines: Vec<String>) -> bool {
        if let Some(job) = self.jobs.iter_mut().find(|j| j.id == id) {
            job.output.extend(lines);
            return true;
        }
        false
    }

    /// Drains and returns buffered output lines for `run_read(id)`.
    pub fn read_output(&mut self, id: u64) -> Option<(Vec<String>, Option<i32>)> {
        let job = self.jobs.iter_mut().find(|j| j.id == id)?;
        let drained = core::mem::take(&mut job.output);
        Some((drained, job.exit_code))
    }

    /// Queues input text for `run_send(id, text)`.
    pub fn send_input(&mut self, id: u64, text: String) -> bool {
        if let Some(job) = self.jobs.iter_mut().find(|j| j.id == id && j.exit_code.is_none()) {
            job.stdin_queue.push(text);
            return true;
        }
        false
    }

    /// Marks an ejected job completed with `exit_code`.
    #[allow(dead_code)]
    pub fn mark_done(&mut self, id: u64, exit_code: i32) -> bool {
        if let Some(job) = self.jobs.iter_mut().find(|j| j.id == id) {
            job.exit_code = Some(exit_code);
            return true;
        }
        false
    }

    /// Lists all active and recently completed ejected jobs.
    pub fn list(&self) -> &[EjectedJob] {
        &self.jobs
    }
}

const COMPLETION_COMMANDS: &[&str] = &[
    "/clear", "/git", "/help", "/job", "/jobs", "/model", "/send", "basename", "cat", "cd", "cp",
    "cut", "dirname", "echo", "env", "exit", "export", "git", "grep", "head", "ls", "mkdir", "mv",
    "pwd", "rm", "sort", "tail", "touch", "tr", "uniq", "wc",
];

/// Computes deterministic completion candidates for the token at the end of `prompt`.
pub fn complete_input(prompt: &str, dir_entries: &[String]) -> Vec<String> {
    let trimmed_start = prompt.trim_start();
    if trimmed_start.is_empty() {
        return Vec::new();
    }
    let has_space = trimmed_start.contains(' ');
    let token = trimmed_start
        .rsplit(|c: char| c.is_ascii_whitespace())
        .next()
        .unwrap_or("");
    if token.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::new();
    if !has_space {
        for &cmd in COMPLETION_COMMANDS {
            if cmd.starts_with(token) && cmd != token {
                out.push(cmd.to_string());
            }
        }
    }
    for entry in dir_entries {
        if entry != ".." && entry.starts_with(token) && entry != token {
            out.push(entry.clone());
        }
    }
    out.sort();
    out.dedup();
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_osc_sideband_frame_parsing() {
        let mut buf = b"hello_world\npartial\x1b]777;kabibi;done;7;42;/my/dir_with_underscores\x07\n"
            .to_vec();
        let mut lines = Vec::new();
        let res = drain_complete_lines(&mut buf, "\x1b]777;kabibi;done;7;", &mut lines);
        assert_eq!(res, Some((42, Some(String::from("/my/dir_with_underscores")))));
        assert_eq!(lines, vec![String::from("hello_world"), String::from("partial")]);
    }

    #[test]
    fn test_complete_input_commands_and_files() {
        let files = vec![
            String::from(".."),
            String::from("Cargo.toml"),
            String::from("src"),
        ];
        assert_eq!(complete_input("ec", &files), vec![String::from("echo")]);
        assert_eq!(
            complete_input("cat Car", &files),
            vec![String::from("Cargo.toml")]
        );
        assert_eq!(
            complete_input("/jo", &files),
            vec![String::from("/job"), String::from("/jobs")]
        );
    }

    #[test]
    fn test_job_table_eject_read_send_and_done() {
        let mut table = JobTable::new();
        let id = table.eject(
            String::from("sleep 10"),
            String::from("/work"),
            vec![String::from("started")],
        );
        assert_eq!(id, 1);
        assert!(table.send_input(id, String::from("ping\n")));
        assert!(table.push_output(id, vec![String::from("pong")]));

        let (lines, status) = table.read_output(id).expect("job exists");
        assert_eq!(lines, vec![String::from("started"), String::from("pong")]);
        assert_eq!(status, None);

        assert!(table.mark_done(id, 0));
        assert!(!table.send_input(id, String::from("late\n")));
        let (lines2, status2) = table.read_output(id).expect("job exists");
        assert!(lines2.is_empty());
        assert_eq!(status2, Some(0));
    }
}
