#![no_std]

#[cfg(test)]
extern crate std;

pub mod base122;
pub mod pool;
pub mod zstd_dec;

#[cfg(test)]
mod tests {
    extern crate std;
    use std::vec;
    use std::vec::Vec;
    use super::*;

    #[test]
    fn base122_empty_and_escapes() {
        let mut empty: [u8; 0] = [];
        assert_eq!(base122::decode_in_place(&mut empty), Ok(0));

        let mut buf = [0xC4, 0x83, 0x27, 0x4F, 0x78];
        let n = base122::decode_in_place(&mut buf).unwrap();
        assert_eq!(&buf[..n], &[0x00, 0x0D, 0x3C, 0xFF]);

        let mut buf1 = [0xC4, 0x80];
        let n1 = base122::decode_in_place(&mut buf1).unwrap();
        assert_eq!(&buf1[..n1], &[0x00]);

        let mut buf2 = [0x7F, 0x4F, 0xCA, 0x80];
        let n2 = base122::decode_in_place(&mut buf2).unwrap();
        assert_eq!(&buf2[..n2], &[0xFF, 0x3C]);
    }

    #[test]
    fn pool_lookup_and_helpers() {
        let mut raw = [0u8; 16 + 40 + 5];
        raw[0..8].copy_from_slice(b"MHBTPOOL");
        raw[8..12].copy_from_slice(&1u32.to_le_bytes());
        raw[12..16].copy_from_slice(&1u32.to_le_bytes());
        raw[16..28].copy_from_slice(b"sample-arm64");
        raw[48..52].copy_from_slice(&56u32.to_le_bytes());
        raw[52..56].copy_from_slice(&5u32.to_le_bytes());
        raw[56..61].copy_from_slice(b"abcde");

        assert_eq!(pool::find_entry(&raw, b"sample-arm64"), Some(&b"abcde"[..]));
        assert_eq!(pool::find_entry(&raw, b"missing"), None);
        assert_eq!(pool::parse_u64(b"12345"), Some(12345));
        assert_eq!(pool::parse_u64(b"12x"), None);
        assert_eq!(pool::get_basename(b"/tmp/abc123"), &b"abc123"[..]);
        assert_eq!(pool::get_basename(b"plain"), &b"plain"[..]);
    }

    struct VecAlloc;
    impl zstd_dec::ZstdAlloc for VecAlloc {
        fn alloc(&mut self, len: usize) -> *mut u8 {
            let mut v = vec![0u8; len.max(1)];
            let p = v.as_mut_ptr();
            std::mem::forget(v);
            p
        }
        fn free(&mut self, ptr: *mut u8, len: usize) {
            unsafe {
                let _ = Vec::from_raw_parts(ptr, len.max(1), len.max(1));
            }
        }
    }

    #[test]
    fn zstd_raw_and_rle_blocks() {
        // Magic (4) + FHD=0x20 (single_seg=1, fcs=1 byte) + FCS=8 + raw block "hello" (last=0, type=0, len=5 -> bh=5<<3=40) + RLE block '!' x3 (last=1, type=1, len=3 -> bh=1|2|24=27)
        let frame = [
            0x28, 0xB5, 0x2F, 0xFD,
            0x20, 0x08,
            0x28, 0x00, 0x00, b'h', b'e', b'l', b'l', b'o',
            0x1B, 0x00, 0x00, b'!',
        ];
        let mut a = VecAlloc;
        let (ptr, len) = zstd_dec::decompress_zstd(&mut a, &frame).unwrap();
        let out = unsafe { core::slice::from_raw_parts(ptr, len) };
        assert_eq!(out, b"hello!!!");
    }
}
