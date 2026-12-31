//! `no_std` `MHBTPOOL` reader and CLI helpers matching `brot/unix/src/pool.zig`.

#[inline]
fn read_u32_le(s: &[u8], off: usize) -> u32 {
    unsafe {
        let p = s.as_ptr().add(off);
        u32::from_le_bytes([*p, *p.add(1), *p.add(2), *p.add(3)])
    }
}

pub fn find_entry<'a>(pool: &'a [u8], name: &[u8]) -> Option<&'a [u8]> {
    if pool.len() < 16 {
        return None;
    }
    let magic = b"MHBTPOOL";
    let mut mi = 0usize;
    while mi < 8 {
        if pool[mi] != magic[mi] {
            return None;
        }
        mi += 1;
    }
    let version = read_u32_le(pool, 8);
    let count = read_u32_le(pool, 12) as usize;
    let toc_bytes = count.checked_mul(40)?;
    let header_end = 16usize.checked_add(toc_bytes)?;
    if version != 1 || header_end > pool.len() {
        return None;
    }
    let mut i = 0usize;
    while i < count {
        let toc_off = 16 + i * 40;
        let name_ptr = unsafe { pool.as_ptr().add(toc_off) };
        let mut nlen = 0usize;
        while nlen < 32 && unsafe { *name_ptr.add(nlen) } != 0 {
            nlen += 1;
        }
        if nlen == name.len() {
            let mut eq = true;
            let mut k = 0usize;
            let np = name.as_ptr();
            while k < nlen {
                if unsafe { *name_ptr.add(k) } != unsafe { *np.add(k) } {
                    eq = false;
                    break;
                }
                k += 1;
            }
            if eq {
                let off = read_u32_le(pool, toc_off + 32) as usize;
                let len = read_u32_le(pool, toc_off + 36) as usize;
                let end = off.checked_add(len)?;
                if len == 0 || end > pool.len() {
                    return None;
                }
                return Some(unsafe { core::slice::from_raw_parts(pool.as_ptr().add(off), len) });
            }
        }
        i += 1;
    }
    None
}

#[allow(dead_code)]
pub fn parse_u64(s: &[u8]) -> Option<u64> {
    if s.is_empty() {
        return None;
    }
    let mut val: u64 = 0;
    let mut i = 0usize;
    while i < s.len() {
        let b = s[i];
        if !b.is_ascii_digit() {
            return None;
        }
        val = val.checked_mul(10)?;
        val = val.checked_add((b - b'0') as u64)?;
        i += 1;
    }
    Some(val)
}

#[allow(dead_code)]
pub fn get_basename(path: &[u8]) -> &[u8] {
    let mut i = path.len();
    while i > 0 {
        i -= 1;
        if path[i] == b'/' {
            return unsafe {
                core::slice::from_raw_parts(path.as_ptr().add(i + 1), path.len() - (i + 1))
            };
        }
    }
    path
}
