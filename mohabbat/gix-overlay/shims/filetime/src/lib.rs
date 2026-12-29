//! Rusticated WASM shim for `filetime` (zero blocking I/O, zero libc).

use std::fmt;
use std::fs;
use std::io;
use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[derive(Eq, PartialEq, Ord, PartialOrd, Debug, Copy, Clone, Hash)]
pub struct FileTime {
    seconds: i64,
    nanos: u32,
}

impl FileTime {
    pub const fn zero() -> FileTime {
        FileTime {
            seconds: 0,
            nanos: 0,
        }
    }

    pub fn now() -> FileTime {
        FileTime::from_system_time(SystemTime::now())
    }

    pub const fn from_unix_time(seconds: i64, nanos: u32) -> FileTime {
        FileTime { seconds, nanos }
    }

    pub fn from_system_time(time: SystemTime) -> FileTime {
        match time.duration_since(UNIX_EPOCH) {
            Ok(d) => FileTime {
                seconds: d.as_secs() as i64,
                nanos: d.subsec_nanos(),
            },
            Err(_) => FileTime::zero(),
        }
    }

    pub fn from_last_modification_time(meta: &fs::Metadata) -> FileTime {
        meta.modified()
            .map(FileTime::from_system_time)
            .unwrap_or_else(|_| FileTime::zero())
    }

    pub fn from_last_access_time(meta: &fs::Metadata) -> FileTime {
        FileTime::from_last_modification_time(meta)
    }

    pub fn from_creation_time(meta: &fs::Metadata) -> Option<FileTime> {
        meta.created().ok().map(FileTime::from_system_time)
    }

    pub const fn seconds(&self) -> i64 {
        self.seconds
    }

    pub const fn unix_seconds(&self) -> i64 {
        self.seconds
    }

    pub const fn nanoseconds(&self) -> u32 {
        self.nanos
    }
}

impl From<SystemTime> for FileTime {
    fn from(time: SystemTime) -> FileTime {
        FileTime::from_system_time(time)
    }
}

impl From<FileTime> for SystemTime {
    fn from(ft: FileTime) -> SystemTime {
        if ft.seconds >= 0 {
            SystemTime(
                (ft.seconds as u64)
                    .saturating_mul(1_000_000_000)
                    .saturating_add(ft.nanos as u64),
            )
        } else {
            UNIX_EPOCH
        }
    }
}

impl fmt::Display for FileTime {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{:09}s", self.seconds, self.nanos)
    }
}

pub fn set_file_times<P: AsRef<Path>>(_p: P, _atime: FileTime, _mtime: FileTime) -> io::Result<()> {
    Ok(())
}

pub fn set_file_mtime<P: AsRef<Path>>(_p: P, _mtime: FileTime) -> io::Result<()> {
    Ok(())
}

pub fn set_file_atime<P: AsRef<Path>>(_p: P, _atime: FileTime) -> io::Result<()> {
    Ok(())
}

pub fn set_file_handle_times(
    _f: &fs::File,
    _atime: Option<FileTime>,
    _mtime: Option<FileTime>,
) -> io::Result<()> {
    Ok(())
}

pub fn set_symlink_file_times<P: AsRef<Path>>(
    _p: P,
    _atime: FileTime,
    _mtime: FileTime,
) -> io::Result<()> {
    Ok(())
}
