//! `no_std` base122h in-place decoder matching `brot/unix/src/base122.zig`.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DecodeError {
    TruncatedUtf8,
    InvalidUtf8,
    InvalidCodePoint,
    TrailingDataAfterSentinel,
}

const FORBIDDEN: [u8; 3] = [0x00, 0x0D, 0x3C];

#[inline(always)]
fn push_7(buf: &mut [u8], out_idx: &mut usize, acc: &mut u16, bits: &mut u8, val: u8) {
    *acc = (*acc << 7) | (val as u16);
    *bits += 7;
    if *bits >= 8 {
        *bits -= 8;
        buf[*out_idx] = (*acc >> *bits) as u8;
        *out_idx += 1;
        *acc &= (1u16 << *bits) - 1;
    }
}

pub fn decode_in_place(buf: &mut [u8]) -> Result<usize, DecodeError> {
    let len = buf.len();
    let mut in_idx: usize = 0;
    let mut out_idx: usize = 0;
    let mut acc: u16 = 0;
    let mut bits: u8 = 0;

    while in_idx < len {
        let b0 = buf[in_idx];
        if b0 < 0x80 {
            in_idx += 1;
            push_7(buf, &mut out_idx, &mut acc, &mut bits, b0);
        } else {
            if in_idx + 1 >= len {
                return Err(DecodeError::TruncatedUtf8);
            }
            let b1 = buf[in_idx + 1];
            if (b0 & 0xE0) != 0xC0 || (b1 & 0xC0) != 0x80 {
                return Err(DecodeError::InvalidUtf8);
            }
            let cp: u16 = (((b0 & 0x1F) as u16) << 6) | ((b1 & 0x3F) as u16);
            if !(0x100..0x300).contains(&cp) {
                return Err(DecodeError::InvalidCodePoint);
            }
            in_idx += 2;

            let val = cp - 0x100;
            let k = (val >> 7) as usize;
            let lo = (val & 0x7F) as u8;

            if k < 3 {
                push_7(buf, &mut out_idx, &mut acc, &mut bits, FORBIDDEN[k]);
                push_7(buf, &mut out_idx, &mut acc, &mut bits, lo);
            } else {
                if in_idx != len {
                    return Err(DecodeError::TrailingDataAfterSentinel);
                }
                push_7(buf, &mut out_idx, &mut acc, &mut bits, lo);
            }
        }
    }

    Ok(out_idx)
}
