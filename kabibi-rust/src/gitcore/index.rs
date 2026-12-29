//! Pure-Rust Git index (`DIRC`) v2/v3/v4 parser.

use crate::gitcore::oid::Oid;
use std::collections::HashMap;

/// One stage-0 (normal) entry from `.git/index`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct IndexEntry {
    pub path: String,
    pub oid: Oid,
    pub mode: u32,
    pub size: u32,
    pub mtime_sec: u32,
    pub stage: u8,
}

/// Parsed `.git/index` keyed by forward-slash repo-relative path.
#[derive(Clone, Debug, Default)]
pub struct Index {
    pub entries: HashMap<String, IndexEntry>,
}

impl Index {
    /// Parses raw `.git/index` bytes (versions 2, 3, and 4).
    pub fn parse(data: &[u8]) -> Option<Self> {
        if data.len() < 12 || &data[0..4] != b"DIRC" {
            return None;
        }
        let version = read_u32_be(data, 4)?;
        if !(2..=4).contains(&version) {
            return None;
        }
        let count = read_u32_be(data, 8)? as usize;
        let mut entries = HashMap::with_capacity(count);
        let mut off = 12usize;
        let mut prev_path = String::new();

        for _ in 0..count {
            let entry_start = off;
            if off + 62 > data.len() {
                break;
            }
            let _ctime_sec = read_u32_be(data, off)?;
            let _ctime_nsec = read_u32_be(data, off + 4)?;
            let mtime_sec = read_u32_be(data, off + 8)?;
            let _mtime_nsec = read_u32_be(data, off + 12)?;
            let _dev = read_u32_be(data, off + 16)?;
            let _ino = read_u32_be(data, off + 20)?;
            let mode = read_u32_be(data, off + 24)?;
            let _uid = read_u32_be(data, off + 28)?;
            let _gid = read_u32_be(data, off + 32)?;
            let size = read_u32_be(data, off + 36)?;
            let mut oid_bytes = [0u8; 20];
            oid_bytes.copy_from_slice(&data[off + 40..off + 60]);
            let flags = read_u16_be(data, off + 60)?;
            let stage = ((flags >> 12) & 0x3) as u8;
            let extended = (flags & 0x4000) != 0;
            off += 62;

            if version >= 3 && extended {
                if off + 2 > data.len() {
                    break;
                }
                off += 2; // skip extended flags
            }

            let path = if version == 4 {
                let (strip_len, next_off) = read_varint_v4(data, off)?;
                off = next_off;
                let nul = data[off..].iter().position(|&b| b == 0)?;
                let suffix = core::str::from_utf8(&data[off..off + nul]).ok()?;
                off += nul + 1;
                let keep = prev_path.len().saturating_sub(strip_len);
                let mut full = String::with_capacity(keep + suffix.len());
                full.push_str(&prev_path[..keep]);
                full.push_str(suffix);
                prev_path = full.clone();
                full
            } else {
                let nul = data[off..].iter().position(|&b| b == 0)?;
                let p = core::str::from_utf8(&data[off..off + nul]).ok()?.to_string();
                off += nul + 1;
                // v2/v3 pad entry length to an 8-byte multiple
                let consumed = off - entry_start;
                let pad = (8 - (consumed % 8)) % 8;
                off = off.saturating_add(pad);
                p
            };

            if stage == 0 {
                entries.insert(
                    path.clone(),
                    IndexEntry {
                        path,
                        oid: Oid(oid_bytes),
                        mode,
                        size,
                        mtime_sec,
                        stage,
                    },
                );
            }
        }

        Some(Self { entries })
    }
}

#[inline]
fn read_u32_be(data: &[u8], off: usize) -> Option<u32> {
    let slice = data.get(off..off + 4)?;
    Some(u32::from_be_bytes([slice[0], slice[1], slice[2], slice[3]]))
}

#[inline]
fn read_u16_be(data: &[u8], off: usize) -> Option<u16> {
    let slice = data.get(off..off + 2)?;
    Some(u16::from_be_bytes([slice[0], slice[1]]))
}

fn read_varint_v4(data: &[u8], mut off: usize) -> Option<(usize, usize)> {
    let mut b = *data.get(off)?;
    off += 1;
    let mut val = (b & 0x7F) as usize;
    while (b & 0x80) != 0 {
        val = val.checked_add(1)?;
        b = *data.get(off)?;
        off += 1;
        val = (val << 7) | ((b & 0x7F) as usize);
    }
    Some((val, off))
}
