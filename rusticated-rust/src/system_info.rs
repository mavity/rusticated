//! Host-reported system context and change notifications for WASM guests,
//! plus cross-target cached platform queries (`path_sep`, `list_sep`, `os_kind`,
//! `is_case_sensitive`, `user_home_dir`, `hostname`).

#[cfg(target_family = "wasm")]
use crate::abi::AbiPlatformInfo;
#[cfg(target_family = "wasm")]
use core::sync::atomic::{AtomicU8, Ordering};

/// Read the host's current platform and system-context snapshot.
#[cfg(target_family = "wasm")]
pub fn get_platform_info() -> crate::io::Result<AbiPlatformInfo> {
    let mut info = AbiPlatformInfo::default();
    let error = unsafe {
        crate::abi::imports::get_platform_info(
            (&mut info as *mut AbiPlatformInfo).cast(),
            core::mem::size_of::<AbiPlatformInfo>() as u32,
        )
    };
    if error != 0 {
        return Err(crate::io::Error::from_raw_os_error(error as i32));
    }
    Ok(info)
}

#[cfg(target_family = "wasm")]
static CACHED_INIT: AtomicU8 = AtomicU8::new(0);
#[cfg(target_family = "wasm")]
static CACHED_PATH_SEP: AtomicU8 = AtomicU8::new(b'/');
#[cfg(target_family = "wasm")]
static CACHED_LIST_SEP: AtomicU8 = AtomicU8::new(b':');
#[cfg(target_family = "wasm")]
static CACHED_OS_KIND: AtomicU8 = AtomicU8::new(0);
#[cfg(target_family = "wasm")]
static CACHED_CASE_SENSITIVE: AtomicU8 = AtomicU8::new(1);

#[cfg(target_family = "wasm")]
fn ensure_cached_platform() {
    if CACHED_INIT.load(Ordering::Relaxed) != 0 {
        return;
    }
    if let Ok(info) = get_platform_info() {
        if info.path_sep != 0 {
            CACHED_PATH_SEP.store(info.path_sep, Ordering::Relaxed);
        }
        if info.list_sep != 0 {
            CACHED_LIST_SEP.store(info.list_sep, Ordering::Relaxed);
        }
        CACHED_OS_KIND.store(info.os_kind as u8, Ordering::Relaxed);
        CACHED_CASE_SENSITIVE.store((info.flags & 1) as u8, Ordering::Relaxed);
        CACHED_INIT.store(1, Ordering::Relaxed);
    }
}

/// Returns the host platform's primary path separator (`\` on Windows, `/` on Unix).
#[must_use]
pub fn path_sep() -> char {
    #[cfg(target_family = "wasm")]
    {
        ensure_cached_platform();
        CACHED_PATH_SEP.load(Ordering::Relaxed) as char
    }
    #[cfg(all(not(target_family = "wasm"), windows))]
    {
        '\\'
    }
    #[cfg(all(not(target_family = "wasm"), not(windows)))]
    {
        '/'
    }
}

/// Returns the host platform's PATH list separator (`;` on Windows, `:` on Unix).
#[must_use]
pub fn list_sep() -> char {
    #[cfg(target_family = "wasm")]
    {
        ensure_cached_platform();
        CACHED_LIST_SEP.load(Ordering::Relaxed) as char
    }
    #[cfg(all(not(target_family = "wasm"), windows))]
    {
        ';'
    }
    #[cfg(all(not(target_family = "wasm"), not(windows)))]
    {
        ':'
    }
}

/// Returns `true` when running on a Windows host (checked at runtime on `wasm32`).
#[must_use]
pub fn is_windows_host() -> bool {
    #[cfg(target_family = "wasm")]
    {
        ensure_cached_platform();
        CACHED_OS_KIND.load(Ordering::Relaxed) == 1
            || CACHED_PATH_SEP.load(Ordering::Relaxed) == b'\\'
    }
    #[cfg(not(target_family = "wasm"))]
    {
        cfg!(windows)
    }
}

/// Returns `true` when running on a macOS/Darwin host (checked at runtime on `wasm32`).
#[must_use]
pub fn is_darwin_host() -> bool {
    #[cfg(target_family = "wasm")]
    {
        ensure_cached_platform();
        CACHED_OS_KIND.load(Ordering::Relaxed) == 3
    }
    #[cfg(not(target_family = "wasm"))]
    {
        cfg!(target_os = "macos")
    }
}

/// Returns `true` when the host filesystem is case-sensitive (checked at runtime on `wasm32`).
#[must_use]
pub fn is_case_sensitive() -> bool {
    #[cfg(target_family = "wasm")]
    {
        ensure_cached_platform();
        CACHED_CASE_SENSITIVE.load(Ordering::Relaxed) != 0
    }
    #[cfg(not(target_family = "wasm"))]
    {
        !cfg!(any(windows, target_os = "macos"))
    }
}

#[cfg(target_family = "wasm")]
fn fixed_cstr(bytes: &[u8]) -> Option<crate::string::String> {
    let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
    let s = core::str::from_utf8(&bytes[..end]).ok()?.trim();
    if s.is_empty() {
        None
    } else {
        Some(crate::string::String::from(s))
    }
}

/// Returns the host user's home directory from `AbiPlatformInfo` (falling back to `HOME`/`USERPROFILE`).
#[must_use]
pub fn user_home_dir() -> Option<crate::string::String> {
    #[cfg(target_family = "wasm")]
    {
        if let Ok(info) = get_platform_info() {
            if let Some(h) = fixed_cstr(&info.user_home_dir) {
                return Some(h);
            }
        }
    }
    crate::env::var("HOME")
        .or_else(|_| crate::env::var("USERPROFILE"))
        .ok()
        .filter(|s| !s.is_empty())
}

/// Returns the host machine name from `AbiPlatformInfo` (falling back to `HOSTNAME`/`COMPUTERNAME`).
#[must_use]
pub fn hostname() -> Option<crate::string::String> {
    #[cfg(target_family = "wasm")]
    {
        if let Ok(info) = get_platform_info() {
            if let Some(h) = fixed_cstr(&info.hostname) {
                return Some(h);
            }
        }
    }
    crate::env::var("HOSTNAME")
        .or_else(|_| crate::env::var("COMPUTERNAME"))
        .ok()
        .filter(|s| !s.is_empty())
}

/// Wait asynchronously until a host-reported system-context field changes.
///
/// Poll this future in a task before reading the initial snapshot, then repeat
/// that order after each completion to avoid missing a change.
#[cfg(target_family = "wasm")]
pub async fn wait_for_change() -> crate::io::Result<()> {
    let (error, _, _) = crate::rt::wasm::OverlappedFuture::new(|overlapped| unsafe {
        crate::abi::imports::system_info_wait(overlapped)
    })
    .await;
    if error != 0 {
        return Err(crate::io::Error::from_raw_os_error(error as i32));
    }
    Ok(())
}
