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

struct LiveShell {
    _child: Child,
    stdin: ChildStdin,
    stdout: ChildStdout,
    stderr: Option<ChildStderr>,
    stdout_buf: Vec<u8>,
    stderr_buf: Vec<u8>,
}

/// Persistent asynchronous interactive `/bin/sh` session preserving variables,
/// exports, functions, and working directory across prompt commands.
pub struct ShellSession {
    live: Option<LiveShell>,
    seq: u64,
    last_cwd: String,
}

impl ShellSession {
    pub fn new() -> Self {
        Self {
            live: None,
            seq: 0,
            last_cwd: String::new(),
        }
    }

    async fn ensure_started(&mut self, initial_cwd: &str) -> Result<&mut LiveShell, String> {
        if self.live.is_none() {
            let mut cmd = Command::new("/bin/sh");
            if !initial_cwd.is_empty() {
                cmd.current_dir(initial_cwd);
            }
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

    /// Starts a command asynchronously on the persistent `/bin/sh` session and returns
    /// the unique sentinel prefix to pass to `poll_output`.
    pub async fn start_command(&mut self, command: &str, current_cwd: &str) -> Result<String, String> {
        self.seq = self.seq.saturating_add(1);
        let token_id = self.seq;
        let sentinel_prefix = format!("__KABIBI_DONE_{}_", token_id);

        self.ensure_started(current_cwd).await?;

        let mut payload = String::new();
        if !current_cwd.is_empty() && current_cwd != self.last_cwd {
            payload.push_str("cd '");
            payload.push_str(&current_cwd.replace('\'', "'\\''"));
            payload.push_str("'\n");
        }
        payload.push_str(command);
        payload.push_str("\necho \"");
        payload.push_str(&sentinel_prefix);
        payload.push_str("$?_$PWD__\"\n");

        let live = self.live.as_mut().unwrap();
        if write_all_stdin(&mut live.stdin, payload.as_bytes()).await.is_err() {
            self.live = None;
            return Err(String::from("sh: broken stdin pipe"));
        }
        Ok(sentinel_prefix)
    }

    /// Polls one async chunk of stdout/stderr from a running command, appending complete
    /// lines to `out_lines` for live streaming rendering.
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
    sentinel_prefix: &str,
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
        if let Some(pos) = line.find(sentinel_prefix) {
            let rest = &line[pos + sentinel_prefix.len()..];
            if let Some(inner) = rest.strip_suffix("__") {
                if let Some((code_str, pwd_str)) = inner.split_once('_') {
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
