//! Isolated execution context (`CoreutilCtx`) and typed exit signal (`CoreutilExit`)
//! used by `rustast`-coloured in-process coreutils.

use std::cell::RefCell;
use std::collections::HashMap;
use std::fmt;
use std::io;
use std::path::PathBuf;

/// Typed exit signal produced by `rustast`-rewritten `std::process::exit(code)` sites.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CoreutilExit(pub i32);

impl CoreutilExit {
    /// Returns the numeric process exit code.
    pub const fn code(self) -> i32 {
        self.0
    }
}

impl fmt::Display for CoreutilExit {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "coreutil exited with code {}", self.0)
    }
}

/// Environment lookup error returned by [`CoreutilCtx::var`], mirroring `std::env::VarError`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum VarError {
    /// The variable was not present in this context's environment map.
    NotPresent,
    /// The variable was not valid UTF-8.
    NotUnicode(String),
}

impl fmt::Display for VarError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotPresent => f.write_str("environment variable not found"),
            Self::NotUnicode(s) => write!(f, "environment variable was not valid unicode: {s}"),
        }
    }
}

/// Asynchronous handle to a [`CoreutilCtx`]'s isolated stdin stream.
pub struct CtxStdin<'a>(&'a CoreutilCtx);

/// Asynchronous handle to a [`CoreutilCtx`]'s isolated stdout stream.
pub struct CtxStdout<'a>(&'a CoreutilCtx);

/// Asynchronous handle to a [`CoreutilCtx`]'s isolated stderr stream.
pub struct CtxStderr<'a>(&'a CoreutilCtx);

#[cfg(target_family = "wasm")]
impl std::io::AsyncRead for CtxStdin<'_> {
    async fn read(&mut self, mut buf: Vec<u8>) -> (io::Result<usize>, Vec<u8>) {
        let mut src = self.0.stdin_buf.borrow_mut();
        if src.is_empty() {
            return (Ok(0), buf);
        }
        let n = src.len();
        buf.extend_from_slice(&src);
        src.clear();
        (Ok(n), buf)
    }
}

#[cfg(target_family = "wasm")]
impl std::io::AsyncWrite for CtxStdout<'_> {
    async fn write(&mut self, buf: Vec<u8>) -> (io::Result<usize>, Vec<u8>) {
        let n = buf.len();
        self.0.stdout_buf.borrow_mut().extend_from_slice(&buf);
        (Ok(n), buf)
    }

    async fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[cfg(target_family = "wasm")]
impl std::io::AsyncWrite for CtxStderr<'_> {
    async fn write(&mut self, buf: Vec<u8>) -> (io::Result<usize>, Vec<u8>) {
        let n = buf.len();
        self.0.stderr_buf.borrow_mut().extend_from_slice(&buf);
        (Ok(n), buf)
    }

    async fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Captured environment, working directory, arguments, TTY metadata, and stdio streams
/// for a single concurrent coreutil or subshell invocation.
#[derive(Debug, Default)]
pub struct CoreutilCtx {
    args: Vec<String>,
    cwd: RefCell<PathBuf>,
    env: RefCell<HashMap<String, String>>,
    stdin_buf: RefCell<Vec<u8>>,
    stdout_buf: RefCell<Vec<u8>>,
    stderr_buf: RefCell<Vec<u8>>,
    stdin_is_tty: bool,
    stdout_is_tty: bool,
    stderr_is_tty: bool,
    term_cols: usize,
    term_rows: usize,
}

impl CoreutilCtx {
    /// Creates a new isolated context with explicit `args`, `cwd`, and `env`.
    pub fn new(args: Vec<String>, cwd: impl Into<PathBuf>, env: HashMap<String, String>) -> Self {
        Self {
            args,
            cwd: RefCell::new(cwd.into()),
            env: RefCell::new(env),
            stdin_buf: RefCell::new(Vec::new()),
            stdout_buf: RefCell::new(Vec::new()),
            stderr_buf: RefCell::new(Vec::new()),
            stdin_is_tty: false,
            stdout_is_tty: false,
            stderr_is_tty: false,
            term_cols: 80,
            term_rows: 24,
        }
    }

    /// Attaches logical TTY flags and terminal dimensions (mirroring Go `CommandTerminal` + `core.IO`).
    pub fn with_tty(
        mut self,
        stdin_is_tty: bool,
        stdout_is_tty: bool,
        stderr_is_tty: bool,
        term_cols: usize,
        term_rows: usize,
    ) -> Self {
        self.stdin_is_tty = stdin_is_tty;
        self.stdout_is_tty = stdout_is_tty;
        self.stderr_is_tty = stderr_is_tty;
        self.term_cols = term_cols.max(1);
        self.term_rows = term_rows.max(1);
        self
    }

    pub const fn stdin_is_tty(&self) -> bool {
        self.stdin_is_tty
    }

    pub const fn stdout_is_tty(&self) -> bool {
        self.stdout_is_tty
    }

    pub const fn stderr_is_tty(&self) -> bool {
        self.stderr_is_tty
    }

    pub const fn term_cols(&self) -> usize {
        if self.term_cols == 0 { 80 } else { self.term_cols }
    }

    pub const fn term_rows(&self) -> usize {
        if self.term_rows == 0 { 24 } else { self.term_rows }
    }

    /// Returns `true` when stdout is a TTY and neither `NO_COLOR` nor `TERM=dumb` disables color.
    pub fn should_colorize(&self) -> bool {
        if !self.stdout_is_tty {
            return false;
        }
        let env = self.env.borrow();
        if env.get("NO_COLOR").is_some_and(|v| !v.is_empty()) {
            return false;
        }
        if env.get("TERM").is_some_and(|v| v == "dumb") {
            return false;
        }
        true
    }

    /// Creates an isolated child/subshell clone with independent mutable state.
    pub fn fork_snapshot(&self, new_args: Vec<String>) -> Self {
        Self {
            args: new_args,
            cwd: RefCell::new(self.cwd.borrow().clone()),
            env: RefCell::new(self.env.borrow().clone()),
            stdin_buf: RefCell::new(Vec::new()),
            stdout_buf: RefCell::new(Vec::new()),
            stderr_buf: RefCell::new(Vec::new()),
            stdin_is_tty: self.stdin_is_tty,
            stdout_is_tty: self.stdout_is_tty,
            stderr_is_tty: self.stderr_is_tty,
            term_cols: self.term_cols,
            term_rows: self.term_rows,
        }
    }

    /// Returns an isolated stdin handle.
    pub const fn stdin(&self) -> CtxStdin<'_> {
        CtxStdin(self)
    }

    /// Returns an isolated stdout handle.
    pub const fn stdout(&self) -> CtxStdout<'_> {
        CtxStdout(self)
    }

    /// Returns an isolated stderr handle.
    pub const fn stderr(&self) -> CtxStderr<'_> {
        CtxStderr(self)
    }

    /// Replaces the buffered stdin bytes for this invocation.
    pub fn set_stdin(&self, bytes: Vec<u8>) {
        *self.stdin_buf.borrow_mut() = bytes;
    }

    /// Reads the buffered stdin bytes as UTF-8 (lossy) for coreutils consuming stdin.
    pub fn read_stdin_string(&self) -> String {
        let bytes = core::mem::take(&mut *self.stdin_buf.borrow_mut());
        String::from_utf8_lossy(&bytes).into_owned()
    }

    /// Takes the accumulated stdout bytes produced by this invocation.
    pub fn take_stdout(&self) -> Vec<u8> {
        core::mem::take(&mut *self.stdout_buf.borrow_mut())
    }

    /// Takes the accumulated stderr bytes produced by this invocation.
    pub fn take_stderr(&self) -> Vec<u8> {
        core::mem::take(&mut *self.stderr_buf.borrow_mut())
    }

    /// Returns an owned iterator over this invocation's CLI arguments.
    pub fn args(&self) -> std::vec::IntoIter<String> {
        self.args.clone().into_iter()
    }

    /// Looks up an environment variable in this context's isolated map.
    pub fn var(&self, key: &str) -> Result<String, VarError> {
        self.env.borrow().get(key).cloned().ok_or(VarError::NotPresent)
    }

    /// Looks up an environment variable returning `Option<String>`.
    pub fn var_os(&self, key: &str) -> Option<String> {
        self.env.borrow().get(key).cloned()
    }

    /// Returns a snapshot of all environment variables in this context.
    pub fn vars(&self) -> std::vec::IntoIter<(String, String)> {
        let items: Vec<(String, String)> = self
            .env
            .borrow()
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        items.into_iter()
    }

    /// Sets an environment variable in this context without mutating global state.
    pub fn set_var(&self, key: impl Into<String>, value: impl Into<String>) {
        self.env.borrow_mut().insert(key.into(), value.into());
    }

    /// Removes an environment variable from this context.
    pub fn remove_var(&self, key: &str) {
        self.env.borrow_mut().remove(key);
    }

    /// Returns this context's isolated current working directory as a `PathBuf`.
    pub fn current_dir(&self) -> io::Result<PathBuf> {
        Ok(self.cwd.borrow().clone())
    }

    /// Updates this context's isolated current working directory.
    pub fn set_current_dir(&self, path: impl Into<PathBuf>) -> io::Result<()> {
        *self.cwd.borrow_mut() = path.into();
        Ok(())
    }

    /// Writes formatted text to this context's stdout buffer asynchronously.
    pub async fn print(&self, args: fmt::Arguments<'_>) {
        let text = format!("{args}");
        self.stdout_buf.borrow_mut().extend_from_slice(text.as_bytes());
    }

    /// Writes formatted text followed by a newline to this context's stdout buffer.
    pub async fn println(&self, args: fmt::Arguments<'_>) {
        let text = format!("{args}\n");
        self.stdout_buf.borrow_mut().extend_from_slice(text.as_bytes());
    }

    /// Writes formatted text to this context's stderr buffer asynchronously.
    pub async fn eprint(&self, args: fmt::Arguments<'_>) {
        let text = format!("{args}");
        self.stderr_buf.borrow_mut().extend_from_slice(text.as_bytes());
    }

    /// Writes formatted text followed by a newline to this context's stderr buffer.
    pub async fn eprintln(&self, args: fmt::Arguments<'_>) {
        let text = format!("{args}\n");
        self.stderr_buf.borrow_mut().extend_from_slice(text.as_bytes());
    }
}
