//! Rusticated WASM scalar Adler-32 implementation compatible with `adler32furious 0.1.2`.
#![no_std]

const DIVISOR: u32 = 65521;
const MAX_CHUNK_LEN: usize = 5552;

#[inline]
#[must_use]
pub fn adler32(data: &[u8]) -> u32 {
    let mut a = Adler32::new();
    a.update(data);
    a.checksum()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Adler32 {
    checksum: u32,
}

impl Adler32 {
    #[must_use]
    pub const fn new() -> Self {
        Self { checksum: 1 }
    }

    #[must_use]
    pub const fn from_checksum(checksum: u32) -> Self {
        let s1 = (checksum & 0xFFFF) % DIVISOR;
        let s2 = (checksum >> 16) % DIVISOR;
        Self {
            checksum: (s2 << 16) | s1,
        }
    }

    #[inline]
    pub fn update(&mut self, data: &[u8]) {
        let mut s1 = self.checksum & 0xFFFF;
        let mut s2 = self.checksum >> 16;
        for chunk in data.chunks(MAX_CHUNK_LEN) {
            for &b in chunk {
                s1 += u32::from(b);
                s2 += s1;
            }
            s1 %= DIVISOR;
            s2 %= DIVISOR;
        }
        self.checksum = (s2 << 16) | s1;
    }

    #[must_use]
    pub const fn checksum(&self) -> u32 {
        self.checksum
    }

    pub fn combine(&mut self, other: Adler32, other_len: u64) {
        let d = u64::from(DIVISOR);
        let rem = other_len % d;
        let (s1a, s2a) = (
            u64::from(self.checksum & 0xFFFF),
            u64::from(self.checksum >> 16),
        );
        let (s1b, s2b) = (
            u64::from(other.checksum & 0xFFFF),
            u64::from(other.checksum >> 16),
        );
        let s1 = (s1a + s1b + d - 1) % d;
        let s2 = (s2a + s2b + rem * s1a + d - rem) % d;
        self.checksum = ((s2 as u32) << 16) | s1 as u32;
    }

    pub fn reset(&mut self) {
        *self = Self::new();
    }
}

impl Default for Adler32 {
    fn default() -> Self {
        Self::new()
    }
}

impl core::hash::Hasher for Adler32 {
    fn finish(&self) -> u64 {
        u64::from(self.checksum)
    }

    fn write(&mut self, bytes: &[u8]) {
        self.update(bytes);
    }
}
