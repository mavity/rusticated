//! 20-byte Git SHA-1 object ID (`Oid`) and hashing helpers.

use sha1::{Digest, Sha1};

/// 20-byte SHA-1 Git object identifier.
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Oid(pub [u8; 20]);

impl Oid {
    pub const ZERO: Self = Self([0u8; 20]);

    /// Parses a 40-character hex SHA-1 string into an `Oid`.
    pub fn from_hex(s: &str) -> Option<Self> {
        let bytes = s.trim().as_bytes();
        if bytes.len() != 40 {
            return None;
        }
        let mut out = [0u8; 20];
        for i in 0..20 {
            let hi = hex_nibble(bytes[i * 2])?;
            let lo = hex_nibble(bytes[i * 2 + 1])?;
            out[i] = (hi << 4) | lo;
        }
        Some(Self(out))
    }

    /// Formats the `Oid` as lowercase 40-char hex.
    pub fn to_hex(self) -> String {
        const HEX: &[u8; 16] = b"0123456789abcdef";
        let mut s = String::with_capacity(40);
        for &b in &self.0 {
            s.push(HEX[(b >> 4) as usize] as char);
            s.push(HEX[(b & 0x0F) as usize] as char);
        }
        s
    }

    /// Short 7-character hex prefix.
    pub fn short(self) -> String {
        self.to_hex().chars().take(7).collect()
    }

    /// Returns `true` if all bytes are zero.
    #[inline]
    pub fn is_zero(self) -> bool {
        self.0 == [0u8; 20]
    }

    /// Computes the Git object SHA-1 hash for `<kind> <len>\0<data>`.
    pub fn hash_object(kind: &str, data: &[u8]) -> Self {
        let mut hasher = Sha1::new();
        hasher.update(kind.as_bytes());
        hasher.update(b" ");
        hasher.update(data.len().to_string().as_bytes());
        hasher.update(b"\0");
        hasher.update(data);
        let digest = hasher.finalize();
        let mut out = [0u8; 20];
        out.copy_from_slice(&digest);
        Self(out)
    }

    /// Computes the Git blob SHA-1 hash for `data`.
    #[inline]
    pub fn hash_blob(data: &[u8]) -> Self {
        Self::hash_object("blob", data)
    }
}

#[inline]
fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}
