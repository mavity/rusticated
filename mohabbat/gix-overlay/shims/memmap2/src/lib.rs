//! Async in-memory `memmap2` replacement for `wasm32-rusticated-unknown-unknown`.

use std::io;
use std::ops::Deref;

/// An immutable memory-backed buffer replacing `memmap2::Mmap`.
#[derive(Debug)]
pub struct Mmap(Vec<u8>);

impl Deref for Mmap {
    type Target = [u8];
    #[inline]
    fn deref(&self) -> &[u8] {
        &self.0
    }
}

impl AsRef<[u8]> for Mmap {
    #[inline]
    fn as_ref(&self) -> &[u8] {
        &self.0
    }
}

/// Options builder matching `memmap2::MmapOptions`.
#[derive(Clone, Debug, Default)]
pub struct MmapOptions {
    offset: u64,
    len: Option<usize>,
}

impl MmapOptions {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn offset(&mut self, offset: u64) -> &mut Self {
        self.offset = offset;
        self
    }

    pub fn len(&mut self, len: usize) -> &mut Self {
        self.len = Some(len);
        self
    }

    pub async unsafe fn map(&self, file: &std::fs::File) -> io::Result<Mmap> {
        let mut out = Vec::new();
        let mut pos = self.offset;
        let limit = self.len.unwrap_or(usize::MAX);
        while out.len() < limit {
            let want = (limit - out.len()).min(65536);
            let buf = Vec::with_capacity(want);
            let (res, chunk) = file.read_at(buf, pos).await;
            let n = res?;
            if n == 0 {
                break;
            }
            let take = n.min(chunk.len()).min(limit - out.len());
            out.extend_from_slice(&chunk[..take]);
            pos += take as u64;
        }
        Ok(Mmap(out))
    }

    pub async unsafe fn map_copy_read_only(&self, file: &std::fs::File) -> io::Result<Mmap> {
        unsafe { self.map(file).await }
    }
}

impl Mmap {
    pub async unsafe fn map(file: &std::fs::File) -> io::Result<Mmap> {
        unsafe { MmapOptions::new().map(file).await }
    }
}
