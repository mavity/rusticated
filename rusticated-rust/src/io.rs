//! I/O abstractions — owned-buffer async traits, and error types.
//!
//! WARNING: rusticated is strictly async.
//! Do NOT introduce blocking std I/O traits or methods here.
//! ESPECIALLY NOT `Read` / `Write` / `BufRead` / `Seek`
//! These are forbidden in the rusticated at all times, for ANY reasons.

use crate::vec::Vec;

// ─── Error types ─────────────────────────────────────────────────────────────

/// Category of an I/O error.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum ErrorKind {
    /// Unexpected end of file.
    UnexpectedEof,
    /// Invalid input (e.g. a null byte in a path).
    InvalidInput,
    /// Entity not found.
    NotFound,
    /// Permission denied.
    PermissionDenied,
    /// Entity already exists.
    AlreadyExists,
    /// Operation interrupted by a signal.
    Interrupted,
    /// The pipe being written to was closed.
    BrokenPipe,
    /// Invalid data (e.g. non-UTF8 when expected).
    InvalidData,
    /// A writer could not accept any more data.
    WriteZero,
    /// Is a directory.
    IsADirectory,
    /// Operation would block.
    WouldBlock,
    /// Out of memory.
    OutOfMemory,
    /// Address already in use.
    AddrInUse,
    /// Address not available.
    AddrNotAvailable,
    /// Connection refused.
    ConnectionRefused,
    /// Connection reset.
    ConnectionReset,
    /// Connection aborted.
    ConnectionAborted,
    /// Not connected.
    NotConnected,
    /// Operation timed out.
    TimedOut,
    /// Operation unsupported.
    Unsupported,
    /// Directory not empty.
    DirectoryNotEmpty,
    /// Not a directory.
    NotADirectory,
    /// Read-only filesystem.
    ReadOnlyFilesystem,
    /// Other, unclassified error.
    Other,
}

/// An I/O error backed by an OS error code or a static message.
#[derive(Debug)]
pub struct Error {
    kind: ErrorKind,
    /// Raw OS error code; 0 means this is a synthesised error.
    code: i32,
    msg: alloc::borrow::Cow<'static, str>,
}

/// `core::result::Result<T, crate::io::Error>`.
pub type Result<T> = core::result::Result<T, Error>;

pub use crate::traits::{AsyncRead, AsyncWrite};

/// Enumeration of possible methods to seek within an I/O object.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum SeekFrom {
    /// Seek to an absolute byte offset.
    Start(u64),
    /// Seek to an offset relative to the end of the object.
    End(i64),
    /// Seek to an offset relative to the current position.
    Current(i64),
}

/// Standard input stream.
pub struct Stdin;
/// Standard output stream.
pub struct Stdout;
/// Standard error stream.
pub struct Stderr;

/// Handle to the standard input of the process.
pub fn stdin() -> Stdin {
    Stdin
}
/// Handle to the standard output of the process.
pub fn stdout() -> Stdout {
    Stdout
}
/// Handle to the standard error of the process.
pub fn stderr() -> Stderr {
    Stderr
}

impl AsyncRead for Stdin {
    async fn read(&mut self, _buf: Vec<u8>) -> (Result<usize>, Vec<u8>) {
        crate::tty::stdin().read(_buf).await
    }
}

impl AsyncWrite for Stdout {
    async fn write(&mut self, _buf: Vec<u8>) -> (Result<usize>, Vec<u8>) {
        crate::tty::stdout().write(_buf).await
    }
    async fn flush(&mut self) -> Result<()> {
        crate::tty::stdout().flush().await
    }
}

impl AsyncWrite for Stderr {
    async fn write(&mut self, _buf: Vec<u8>) -> (Result<usize>, Vec<u8>) {
        crate::tty::stderr().write(_buf).await
    }
    async fn flush(&mut self) -> Result<()> {
        crate::tty::stderr().flush().await
    }
}

impl IsTerminal for Stdin {
    fn is_terminal(&self) -> bool {
        crate::tty::stdin().is_terminal()
    }
}
impl IsTerminal for Stdout {
    fn is_terminal(&self) -> bool {
        crate::tty::stdout().is_terminal()
    }
}
impl IsTerminal for Stderr {
    fn is_terminal(&self) -> bool {
        crate::tty::stderr().is_terminal()
    }
}

/// Reader end of a redirectable pipe.
pub struct PipeReader;

impl PipeReader {
    /// Clones the pipe reader.
    pub fn try_clone(&self) -> Result<Self> {
        Ok(Self)
    }
}

/// Writer end of a redirectable pipe.
pub struct PipeWriter;

impl PipeWriter {
    /// Clones the pipe writer.
    pub fn try_clone(&self) -> Result<Self> {
        Ok(Self)
    }
}

/// Creates a new anonymous pipe.
pub fn pipe() -> Result<(PipeReader, PipeWriter)> {
    Ok((PipeReader, PipeWriter))
}

impl AsyncRead for PipeReader {
    async fn read(&mut self, _buf: Vec<u8>) -> (Result<usize>, Vec<u8>) {
        (Err(Error::other("pipereader read not implemented")), _buf)
    }
}

impl AsyncWrite for PipeWriter {
    async fn write(&mut self, _buf: Vec<u8>) -> (Result<usize>, Vec<u8>) {
        (Err(Error::other("pipewriter write not implemented")), _buf)
    }
    async fn flush(&mut self) -> Result<()> {
        Ok(())
    }
}

impl Error {
    /// Returns the last OS-level error (reads `errno` on Unix, `GetLastError` on Windows).
    #[inline]
    pub fn last_os_error() -> Self {
        Self::from_raw_os_error(last_error_code())
    }

    /// Constructs an error from a raw OS / PAL ABI error code.
    #[inline]
    pub fn from_raw_os_error(code: i32) -> Self {
        Self {
            kind: decode_error_kind(code),
            code,
            msg: alloc::borrow::Cow::Borrowed(""),
        }
    }

    /// Returns a reference to the inner error payload, if any.
    #[inline]
    pub fn get_ref(&self) -> Option<&(dyn core::error::Error + Send + Sync + 'static)> {
        None
    }

    /// Constructs a synthesised error from any displayable object.
    pub fn error<T: core::fmt::Display>(msg: T) -> Self {
        Self {
            kind: ErrorKind::Other,
            code: 0,
            msg: alloc::borrow::Cow::Owned(alloc::format!("{}", msg)),
        }
    }

    /// Alias for error (consistent with std::io::Error::other)
    pub fn other<T: core::fmt::Display>(msg: T) -> Self {
        Self::error(msg)
    }

    /// Constructs a synthesised error with the specified kind and message.
    #[inline]
    pub fn new<E: core::fmt::Display>(kind: ErrorKind, msg: E) -> Self {
        Self {
            kind,
            code: 0,
            msg: alloc::borrow::Cow::Owned(alloc::format!("{msg}")),
        }
    }

    /// Returns the raw OS error code if this is an OS-level error.
    #[inline]
    pub fn raw_os_error(&self) -> Option<i32> {
        if self.code != 0 {
            Some(self.code)
        } else {
            None
        }
    }

    /// Returns the error kind.
    #[inline]
    pub fn kind(&self) -> ErrorKind {
        self.kind
    }
}

impl core::fmt::Display for Error {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        if self.code != 0 {
            write!(f, "os error {}", self.code)
        } else {
            f.write_str(&self.msg)
        }
    }
}

impl core::error::Error for Error {}

impl From<ErrorKind> for Error {
    fn from(kind: ErrorKind) -> Self {
        Self {
            kind,
            code: 0,
            msg: alloc::borrow::Cow::Borrowed(""),
        }
    }
}

// ─── Platform errno / GetLastError ───────────────────────────────────────────

#[cfg(all(
    any(target_os = "linux", rusticated_linux),
    not(target_family = "wasm")
))]
pub(crate) static mut ERRNO: i32 = 0;

#[cfg(all(
    any(target_os = "linux", rusticated_linux),
    not(target_family = "wasm")
))]
fn last_error_code() -> i32 {
    unsafe { ERRNO }
}

#[cfg(all(
    any(
        target_os = "macos",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd",
    ),
    not(target_family = "wasm"),
))]
fn last_error_code() -> i32 {
    unsafe extern "C" {
        fn __error() -> *mut i32;
    }
    // SAFETY: `__error` returns a valid thread-local pointer.
    unsafe { *__error() }
}

#[cfg(all(windows, not(target_family = "wasm")))]
fn last_error_code() -> i32 {
    #[link(name = "kernel32", kind = "raw-dylib")]
    unsafe extern "system" {
        fn GetLastError() -> u32;
    }
    // SAFETY: `GetLastError` has no preconditions.
    unsafe { GetLastError() as i32 }
}

#[cfg(target_family = "wasm")]
fn last_error_code() -> i32 {
    0
}

#[cfg(target_family = "wasm")]
fn decode_error_kind(code: i32) -> ErrorKind {
    // Mohabbat PAL ABI returns WASI preview1 errno values in `Overlapped.error`.
    match code {
        2 | 63 => ErrorKind::PermissionDenied,   // EACCES | EPERM
        3 => ErrorKind::AddrInUse,               // EADDRINUSE
        4 => ErrorKind::AddrNotAvailable,        // EADDRNOTAVAIL
        6 => ErrorKind::WouldBlock,              // EAGAIN / EWOULDBLOCK
        13 => ErrorKind::ConnectionAborted,      // ECONNABORTED
        14 => ErrorKind::ConnectionRefused,      // ECONNREFUSED
        15 => ErrorKind::ConnectionReset,        // ECONNRESET
        20 => ErrorKind::AlreadyExists,          // EEXIST
        27 => ErrorKind::Interrupted,            // EINTR
        28 => ErrorKind::InvalidInput,           // EINVAL
        31 => ErrorKind::IsADirectory,           // EISDIR
        44 => ErrorKind::NotFound,               // ENOENT
        48 => ErrorKind::OutOfMemory,            // ENOMEM
        52 | 58 => ErrorKind::Unsupported,       // ENOSYS | ENOTSUP
        53 => ErrorKind::NotConnected,           // ENOTCONN
        54 => ErrorKind::NotADirectory,          // ENOTDIR
        55 => ErrorKind::DirectoryNotEmpty,      // ENOTEMPTY
        64 => ErrorKind::BrokenPipe,             // EPIPE
        69 => ErrorKind::ReadOnlyFilesystem,     // EROFS
        73 => ErrorKind::TimedOut,               // ETIMEDOUT
        _ => ErrorKind::Other,
    }
}

#[cfg(all(windows, not(target_family = "wasm")))]
fn decode_error_kind(code: i32) -> ErrorKind {
    match code {
        2 | 3 => ErrorKind::NotFound,
        5 => ErrorKind::PermissionDenied,
        8 | 14 => ErrorKind::OutOfMemory,
        80 | 183 => ErrorKind::AlreadyExists,
        87 => ErrorKind::InvalidInput,
        109 | 232 => ErrorKind::BrokenPipe,
        145 => ErrorKind::DirectoryNotEmpty,
        267 => ErrorKind::NotADirectory,
        10035 => ErrorKind::WouldBlock,
        10048 => ErrorKind::AddrInUse,
        10049 => ErrorKind::AddrNotAvailable,
        10053 => ErrorKind::ConnectionAborted,
        10054 => ErrorKind::ConnectionReset,
        10057 => ErrorKind::NotConnected,
        10060 => ErrorKind::TimedOut,
        10061 => ErrorKind::ConnectionRefused,
        _ => ErrorKind::Other,
    }
}

#[cfg(all(
    any(target_os = "linux", rusticated_linux),
    not(target_family = "wasm")
))]
fn decode_error_kind(code: i32) -> ErrorKind {
    match code {
        1 | 13 => ErrorKind::PermissionDenied,
        2 => ErrorKind::NotFound,
        4 => ErrorKind::Interrupted,
        11 => ErrorKind::WouldBlock,
        12 => ErrorKind::OutOfMemory,
        17 => ErrorKind::AlreadyExists,
        20 => ErrorKind::NotADirectory,
        21 => ErrorKind::IsADirectory,
        22 => ErrorKind::InvalidInput,
        30 => ErrorKind::ReadOnlyFilesystem,
        32 => ErrorKind::BrokenPipe,
        38 | 95 => ErrorKind::Unsupported,
        39 => ErrorKind::DirectoryNotEmpty,
        98 => ErrorKind::AddrInUse,
        99 => ErrorKind::AddrNotAvailable,
        103 => ErrorKind::ConnectionAborted,
        104 => ErrorKind::ConnectionReset,
        107 => ErrorKind::NotConnected,
        110 => ErrorKind::TimedOut,
        111 => ErrorKind::ConnectionRefused,
        _ => ErrorKind::Other,
    }
}

#[cfg(all(
    any(
        target_os = "macos",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd",
    ),
    not(target_family = "wasm"),
))]
fn decode_error_kind(code: i32) -> ErrorKind {
    match code {
        1 | 13 => ErrorKind::PermissionDenied,
        2 => ErrorKind::NotFound,
        4 => ErrorKind::Interrupted,
        12 => ErrorKind::OutOfMemory,
        17 => ErrorKind::AlreadyExists,
        20 => ErrorKind::NotADirectory,
        21 => ErrorKind::IsADirectory,
        22 => ErrorKind::InvalidInput,
        30 => ErrorKind::ReadOnlyFilesystem,
        32 => ErrorKind::BrokenPipe,
        35 => ErrorKind::WouldBlock,
        45 | 78 => ErrorKind::Unsupported,
        48 => ErrorKind::AddrInUse,
        49 => ErrorKind::AddrNotAvailable,
        53 => ErrorKind::ConnectionAborted,
        54 => ErrorKind::ConnectionReset,
        57 => ErrorKind::NotConnected,
        60 => ErrorKind::TimedOut,
        61 => ErrorKind::ConnectionRefused,
        66 => ErrorKind::DirectoryNotEmpty,
        _ => ErrorKind::Other,
    }
}

#[cfg(not(any(
    target_family = "wasm",
    windows,
    target_os = "linux",
    rusticated_linux,
    target_os = "macos",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
)))]
fn decode_error_kind(_code: i32) -> ErrorKind {
    ErrorKind::Other
}

// ─── Async traits ────────────────────────────────────────────────────────────

/// Types that can report whether they are connected to a terminal.
pub trait IsTerminal {
    /// Returns `true` if this instance is connected to a terminal (TTY).
    fn is_terminal(&self) -> bool;
}
