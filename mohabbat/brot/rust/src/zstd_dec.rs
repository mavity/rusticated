//! `no_std` RFC 8878 Zstd frame decoder matching `brot/unix/src/decompress.zig`.
//!
//! Takes a caller-supplied output buffer growth callback (`OutSink`) so it works
//! identically on Linux `mmap`, Darwin `mmap`, and WASM `memory.grow` without `std` or `alloc`.

pub const BLOCK_SIZE_MAX: usize = 1 << 17;
const ZSTD_MAGIC: u32 = 0xFD2FB528;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ZstdError {
    OutOfMemory,
    BadMagic,
    BlockOversize,
    ContentOversize,
    DictionaryUnsupported,
    EndOfStream,
    HuffmanIncomplete,
    InvalidBitStream,
    MalformedAccuracyLog,
    MalformedFseBits,
    MalformedFseTable,
    MalformedHuffmanTree,
    MalformedLiterals,
    MalformedSequence,
    MissingStartBit,
    ReservedBitSet,
    ReservedBlock,
    RepeatModeFirst,
    TreelessLiteralsFirst,
    WindowOversize,
}

pub trait ZstdAlloc {
    /// Allocate a byte region of at least `len` bytes, returning null on failure.
    fn alloc(&mut self, len: usize) -> *mut u8;
    /// Free a region previously returned by `alloc`.
    fn free(&mut self, ptr: *mut u8, len: usize);
}

const LL_DEFAULT_DIST: [i16; 36] = [
    4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
    -1, -1, -1, -1,
];

const ML_DEFAULT_DIST: [i16; 53] = [
    1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1, -1, -1,
];

const OF_DEFAULT_DIST: [i16; 29] = [
    1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1,
];

const LL_CODE_TABLE: [(u32, u8); 36] = [
    (0, 0),
    (1, 0),
    (2, 0),
    (3, 0),
    (4, 0),
    (5, 0),
    (6, 0),
    (7, 0),
    (8, 0),
    (9, 0),
    (10, 0),
    (11, 0),
    (12, 0),
    (13, 0),
    (14, 0),
    (15, 0),
    (16, 1),
    (18, 1),
    (20, 1),
    (22, 1),
    (24, 2),
    (28, 2),
    (32, 3),
    (40, 3),
    (48, 4),
    (64, 6),
    (128, 7),
    (256, 8),
    (512, 9),
    (1024, 10),
    (2048, 11),
    (4096, 12),
    (8192, 13),
    (16384, 14),
    (32768, 15),
    (65536, 16),
];

const ML_CODE_TABLE: [(u32, u8); 53] = [
    (3, 0),
    (4, 0),
    (5, 0),
    (6, 0),
    (7, 0),
    (8, 0),
    (9, 0),
    (10, 0),
    (11, 0),
    (12, 0),
    (13, 0),
    (14, 0),
    (15, 0),
    (16, 0),
    (17, 0),
    (18, 0),
    (19, 0),
    (20, 0),
    (21, 0),
    (22, 0),
    (23, 0),
    (24, 0),
    (25, 0),
    (26, 0),
    (27, 0),
    (28, 0),
    (29, 0),
    (30, 0),
    (31, 0),
    (32, 0),
    (33, 0),
    (34, 0),
    (35, 1),
    (37, 1),
    (39, 1),
    (41, 1),
    (43, 2),
    (47, 2),
    (51, 3),
    (59, 3),
    (67, 4),
    (83, 4),
    (99, 5),
    (131, 7),
    (259, 8),
    (515, 9),
    (1027, 10),
    (2051, 11),
    (4099, 12),
    (8195, 13),
    (16387, 14),
    (32771, 15),
    (65539, 16),
];

struct Reader {
    ptr: *const u8,
    len: usize,
    pos: usize,
}

#[inline(always)]
fn sub<T>(s: &[T], start: usize, end: usize) -> &[T] {
    unsafe { core::slice::from_raw_parts(s.as_ptr().add(start), end - start) }
}

#[inline(always)]
fn sub_mut<T>(s: &mut [T], start: usize, end: usize) -> &mut [T] {
    unsafe { core::slice::from_raw_parts_mut(s.as_mut_ptr().add(start), end - start) }
}

#[inline(always)]
fn u16_le(b0: u8, b1: u8) -> u16 {
    u16::from_le_bytes([b0, b1])
}

#[inline(always)]
fn u32_le(b0: u8, b1: u8, b2: u8, b3: u8) -> u32 {
    u32::from_le_bytes([b0, b1, b2, b3])
}

impl Reader {
    fn remaining(&self) -> usize {
        self.len - self.pos
    }
    fn take_byte(&mut self) -> Result<u8, ZstdError> {
        if self.pos >= self.len {
            return Err(ZstdError::EndOfStream);
        }
        let b = unsafe { *self.ptr.add(self.pos) };
        self.pos += 1;
        Ok(b)
    }
    fn take_slice<'a>(&mut self, n: usize) -> Result<&'a [u8], ZstdError> {
        if self.remaining() < n {
            return Err(ZstdError::EndOfStream);
        }
        let s = unsafe { core::slice::from_raw_parts(self.ptr.add(self.pos), n) };
        self.pos += n;
        Ok(s)
    }
    fn take_u32_le(&mut self) -> Result<u32, ZstdError> {
        if self.remaining() < 4 {
            return Err(ZstdError::EndOfStream);
        }
        let p = unsafe { self.ptr.add(self.pos) };
        let v = unsafe { u32_le(*p, *p.add(1), *p.add(2), *p.add(3)) };
        self.pos += 4;
        Ok(v)
    }
    fn take_var_le(&mut self, n: usize) -> Result<u64, ZstdError> {
        if self.remaining() < n {
            return Err(ZstdError::EndOfStream);
        }
        let p = unsafe { self.ptr.add(self.pos) };
        let mut val = 0u64;
        let mut i = 0;
        while i < n {
            val |= (unsafe { *p.add(i) } as u64) << (i * 8);
            i += 1;
        }
        self.pos += n;
        Ok(val)
    }
}

/// Forward LSB-first bitstream reader (for FSE table headers).
struct FwdBits<'a> {
    data: &'a [u8],
    byte_pos: usize,
    bit_buf: u64,
    bits: u32,
}

impl<'a> FwdBits<'a> {
    fn new(data: &'a [u8]) -> Self {
        let mut s = Self {
            data,
            byte_pos: 0,
            bit_buf: 0,
            bits: 0,
        };
        s.refill();
        s
    }
    fn refill(&mut self) {
        while self.bits <= 56 && self.byte_pos < self.data.len() {
            self.bit_buf |= (self.data[self.byte_pos] as u64) << self.bits;
            self.byte_pos += 1;
            self.bits += 8;
        }
    }
    fn read(&mut self, n: u32) -> Result<u32, ZstdError> {
        if n == 0 {
            return Ok(0);
        }
        self.refill();
        if self.bits < n {
            return Err(ZstdError::MalformedFseBits);
        }
        let mask = if n == 32 { u32::MAX as u64 } else { (1u64 << n) - 1 };
        let v = (self.bit_buf & mask) as u32;
        self.bit_buf >>= n;
        self.bits -= n;
        Ok(v)
    }
    fn bytes_consumed(&self) -> usize {
        self.byte_pos - (self.bits / 8) as usize
    }
}

/// Backward MSB-first bitstream reader (RFC 8878 §4.2.1.1 / §4.1.1.2).
struct RevBits<'a> {
    data: &'a [u8],
    bit_pos: usize, // number of unread bits remaining from the start of `data`
}

impl<'a> RevBits<'a> {
    fn new(data: &'a [u8]) -> Result<Self, ZstdError> {
        if data.is_empty() {
            return Err(ZstdError::MissingStartBit);
        }
        let last = data[data.len() - 1];
        if last == 0 {
            return Err(ZstdError::MissingStartBit);
        }
        let highest = 7 - last.leading_zeros() as usize;
        let total_bits = (data.len() - 1) * 8 + highest;
        Ok(Self {
            data,
            bit_pos: total_bits,
        })
    }
    fn read(&mut self, n: u32) -> Result<u32, ZstdError> {
        let n = n as usize;
        if n == 0 {
            return Ok(0);
        }
        if n > self.bit_pos {
            return Err(ZstdError::InvalidBitStream);
        }
        self.bit_pos -= n;
        let mut out: u32 = 0;
        let mut i = 0;
        while i < n {
            let bidx = self.bit_pos + n - 1 - i;
            let byte = self.data[bidx >> 3];
            let bit = ((byte >> (bidx & 7)) & 1) as u32;
            out = (out << 1) | bit;
            i += 1;
        }
        Ok(out)
    }
    fn read_padded(&mut self, n: u32) -> u32 {
        let n = n as usize;
        if n == 0 {
            return 0;
        }
        if n <= self.bit_pos {
            return self.read(n as u32).unwrap_or(0);
        }
        let avail = self.bit_pos;
        let hi = if avail > 0 {
            self.read(avail as u32).unwrap_or(0)
        } else {
            0
        };
        hi << (n - avail)
    }
    fn bits_left(&self) -> usize {
        self.bit_pos
    }
}

fn high_bit(v: u32) -> u32 {
    31 - v.leading_zeros()
}

fn read_fse_ncount(
    data: &[u8],
    max_sym: usize,
    max_acc: u8,
    norm: &mut [i16],
) -> Result<(u8, usize), ZstdError> {
    if data.is_empty() {
        return Err(ZstdError::EndOfStream);
    }
    let mut br = FwdBits::new(data);
    let acc_log = (br.read(4)? as u8) + 5;
    if acc_log > max_acc {
        return Err(ZstdError::MalformedAccuracyLog);
    }
    let mut remaining: i32 = 1 << acc_log;
    let mut sym: usize = 0;

    while sym < max_sym && remaining > 0 {
        let range = (remaining + 1) as u32;
        let max_bits = high_bit(range) + 1;
        let small = br.read(max_bits - 1)?;
        let cutoff = ((1u32 << max_bits) - 1) - range;
        let value = if small < cutoff {
            small
        } else {
            let hi = br.read(1)?;
            let value_read = small + (hi << (max_bits - 1));
            if value_read < (1u32 << (max_bits - 1)) {
                value_read
            } else {
                value_read - cutoff
            }
        };
        let count: i32 = (value as i32) - 1;
        remaining -= if value != 0 { count } else { 1 };
        if remaining < 0 {
            return Err(ZstdError::MalformedFseTable);
        }
        norm[sym] = count as i16;
        sym += 1;
        if value == 1 {
            loop {
                let repeat = br.read(2)? as usize;
                let mut k = 0usize;
                while k < repeat && sym < max_sym {
                    norm[sym] = 0;
                    sym += 1;
                    k += 1;
                }
                if repeat < 3 {
                    break;
                }
            }
        }
    }
    if remaining != 0 {
        return Err(ZstdError::MalformedFseTable);
    }
    while sym < norm.len() {
        norm[sym] = 0;
        sym += 1;
    }
    Ok((acc_log, br.bytes_consumed()))
}

struct FseTable {
    entries_sym: [u8; 512],
    entries_bits: [u8; 512],
    entries_base: [u16; 512],
    acc_log: u8,
    rle_sym: u8,
    is_rle: bool,
    ready: bool,
}

impl FseTable {
    fn empty() -> Self {
        let mut t = Self {
            entries_sym: [0u8; 512],
            entries_bits: [0u8; 512],
            entries_base: [0u16; 512],
            acc_log: 0,
            rle_sym: 0,
            is_rle: false,
            ready: false,
        };
        let mut i = 0usize;
        while i < 512 {
            t.entries_base[i] = 0;
            i = i.wrapping_add(1);
        }
        t
    }
    fn init_rle(&mut self, sym: u8) {
        self.rle_sym = sym;
        self.is_rle = true;
        self.acc_log = 0;
        self.ready = true;
    }
    fn init_norm(&mut self, norm: &[i16], acc_log: u8, max_acc: u8) -> Result<(), ZstdError> {
        if acc_log == 0 || acc_log > max_acc {
            return Err(ZstdError::MalformedAccuracyLog);
        }
        let size = 1usize << acc_log;
        if size > 512 {
            return Err(ZstdError::MalformedFseTable);
        }
        let mut high_threshold = size;
        let mut next_sym = [0u16; 256];
        let mut sum: i32 = 0;
        let mut s = 0usize;
        while s < norm.len() {
            let c = norm[s];
            if c == -1 {
                high_threshold = high_threshold.checked_sub(1).ok_or(ZstdError::MalformedFseTable)?;
                self.entries_sym[high_threshold] = s as u8;
                next_sym[s] = 1;
                sum += 1;
            } else if c > 0 {
                next_sym[s] = c as u16;
                sum += c as i32;
            } else if c < -1 {
                return Err(ZstdError::MalformedFseTable);
            }
            s += 1;
        }
        if sum != size as i32 {
            return Err(ZstdError::MalformedFseTable);
        }

        let mask = size - 1;
        let step = (size >> 1) + (size >> 3) + 3;
        let mut pos = 0usize;
        s = 0;
        while s < norm.len() {
            let c = norm[s];
            if c > 0 {
                let mut k = 0i16;
                while k < c {
                    self.entries_sym[pos] = s as u8;
                    pos = (pos + step) & mask;
                    while pos >= high_threshold {
                        pos = (pos + step) & mask;
                    }
                    k += 1;
                }
            }
            s += 1;
        }
        if pos != 0 {
            return Err(ZstdError::MalformedFseTable);
        }

        let mut i = 0usize;
        while i < size {
            let sym = self.entries_sym[i] as usize;
            let ns = next_sym[sym] as u32;
            next_sym[sym] = (ns + 1) as u16;
            let nb_bits = acc_log - (high_bit(ns) as u8);
            self.entries_bits[i] = nb_bits;
            self.entries_base[i] = ((ns << nb_bits) as usize).wrapping_sub(size) as u16;
            i += 1;
        }
        self.acc_log = acc_log;
        self.is_rle = false;
        self.ready = true;
        Ok(())
    }
    fn decode_sym(&self, state: usize) -> u8 {
        if self.is_rle {
            self.rle_sym
        } else {
            self.entries_sym[state]
        }
    }
    fn entry_bits(&self, state: usize) -> u8 {
        self.entries_bits[state]
    }
    fn update(&self, state: &mut usize, br: &mut RevBits<'_>) {
        if self.is_rle {
            return;
        }
        let bits = self.entries_bits[*state] as u32;
        let base = self.entries_base[*state] as usize;
        let extra = br.read_padded(bits) as usize;
        *state = base + extra;
    }
}

struct HuffTable {
    symbols: [u8; 2048],
    bits: [u8; 2048],
    max_bits: u8,
    ready: bool,
}

impl HuffTable {
    const fn empty() -> Self {
        Self {
            symbols: [0u8; 2048],
            bits: [0u8; 2048],
            max_bits: 0,
            ready: false,
        }
    }
    fn build_from_weights(&mut self, weights: &[u8]) -> Result<(), ZstdError> {
        let mut w_sum: u32 = 0;
        let mut max_w: u8 = 0;
        let mut i = 0usize;
        while i < weights.len() {
            let w = weights[i];
            if w > 11 {
                return Err(ZstdError::MalformedHuffmanTree);
            }
            if w > 0 {
                w_sum += 1u32 << (w - 1);
                if w > max_w {
                    max_w = w;
                }
            }
            i += 1;
        }
        if w_sum == 0 || max_w == 0 {
            return Err(ZstdError::MalformedHuffmanTree);
        }
        let mut total_bits = high_bit(w_sum) as u8;
        let mut next_pow2 = 1u32 << total_bits;
        if next_pow2 <= w_sum {
            total_bits += 1;
            next_pow2 = 1u32 << total_bits;
        }
        if total_bits > 11 {
            return Err(ZstdError::MalformedHuffmanTree);
        }
        let last_weight_val = next_pow2 - w_sum;
        if last_weight_val == 0 || (last_weight_val & (last_weight_val - 1)) != 0 {
            return Err(ZstdError::HuffmanIncomplete);
        }
        let last_w = (high_bit(last_weight_val) as u8) + 1;
        let max_bits = total_bits;
        let table_size = 1usize << max_bits;

        let mut rank_count = [0usize; 12];
        let total_syms = weights.len() + 1;
        if total_syms > 256 {
            return Err(ZstdError::MalformedHuffmanTree);
        }
        i = 0;
        while i < weights.len() {
            let w = weights[i] as usize;
            if w > 0 {
                let nb = (max_bits + 1) - (w as u8);
                rank_count[nb as usize] += 1;
            }
            i += 1;
        }
        let last_nb = (max_bits + 1) - last_w;
        rank_count[last_nb as usize] += 1;

        let mut rank_start = [0usize; 12];
        let mut cur = 0usize;
        let mut b = max_bits as usize;
        while b >= 1 {
            rank_start[b] = cur;
            let span = 1usize << (max_bits as usize - b);
            cur += rank_count[b] * span;
            b -= 1;
        }
        if cur != table_size {
            return Err(ZstdError::HuffmanIncomplete);
        }

        i = 0;
        while i < total_syms {
            let w = if i < weights.len() {
                weights[i]
            } else {
                last_w
            };
            if w > 0 {
                let nb = (max_bits + 1) - w;
                let span = 1usize << (max_bits - nb);
                let start = rank_start[nb as usize];
                let mut k = 0usize;
                while k < span {
                    self.symbols[start + k] = i as u8;
                    self.bits[start + k] = nb;
                    k += 1;
                }
                rank_start[nb as usize] += span;
            }
            i += 1;
        }
        self.max_bits = max_bits;
        self.ready = true;
        Ok(())
    }

    fn load_tree(&mut self, data: &[u8]) -> Result<usize, ZstdError> {
        if data.is_empty() {
            return Err(ZstdError::EndOfStream);
        }
        let hdr = data[0];
        let mut weights = [0u8; 256];
        let w_len: usize;
        let consumed: usize;

        if hdr >= 128 {
            // Direct 4-bit weights
            let n_syms = (hdr - 127) as usize;
            let n_bytes = (n_syms + 1) / 2;
            if 1 + n_bytes > data.len() {
                return Err(ZstdError::MalformedHuffmanTree);
            }
            let mut i = 0usize;
            while i < n_syms {
                let byte = data[1 + (i >> 1)];
                weights[i] = if (i & 1) == 0 {
                    byte >> 4
                } else {
                    byte & 0x0F
                };
                i += 1;
            }
            w_len = n_syms;
            consumed = 1 + n_bytes;
        } else {
            // FSE-compressed weights
            let c_size = hdr as usize;
            if 1 + c_size > data.len() {
                return Err(ZstdError::MalformedHuffmanTree);
            }
            let c_data = sub(data, 1, 1 + c_size);
            let mut norm = [0i16; 16];
            let (acc_log, hdr_bytes) = read_fse_ncount(c_data, 12, 6, &mut norm)?;
            let mut fse = FseTable::empty();
            fse.init_norm(&norm, acc_log, 6)?;
            let stream = sub(c_data, hdr_bytes, c_data.len());
            let mut br = RevBits::new(stream)?;
            let mut st0 = br.read(acc_log as u32)? as usize;
            let mut st1 = br.read(acc_log as u32)? as usize;
            let mut n = 0usize;
            loop {
                if n >= 255 {
                    return Err(ZstdError::MalformedHuffmanTree);
                }
                weights[n] = fse.decode_sym(st0);
                n += 1;
                if br.bits_left() < fse.entry_bits(st0) as usize {
                    if n >= 255 {
                        return Err(ZstdError::MalformedHuffmanTree);
                    }
                    weights[n] = fse.decode_sym(st1);
                    n += 1;
                    break;
                }
                fse.update(&mut st0, &mut br);
                if n >= 255 {
                    return Err(ZstdError::MalformedHuffmanTree);
                }
                weights[n] = fse.decode_sym(st1);
                n += 1;
                if br.bits_left() < fse.entry_bits(st1) as usize {
                    if n >= 255 {
                        return Err(ZstdError::MalformedHuffmanTree);
                    }
                    weights[n] = fse.decode_sym(st0);
                    n += 1;
                    break;
                }
                fse.update(&mut st1, &mut br);
            }
            w_len = n;
            consumed = 1 + c_size;
        }
        self.build_from_weights(sub(&weights, 0, w_len))?;
        Ok(consumed)
    }

    fn decode_stream(&self, src: &[u8], dst: &mut [u8]) -> Result<(), ZstdError> {
        let mut br = RevBits::new(src)?;
        let mb = self.max_bits as u32;
        let mask = (1usize << mb) - 1;
        let mut bit_buf: usize = br.read_padded(mb) as usize;
        let mut out_pos = 0usize;
        let mut remaining_bits = br.bits_left() as isize;
        while out_pos < dst.len() {
            let sym = self.symbols[bit_buf & mask];
            let nb = self.bits[bit_buf & mask] as u32;
            dst[out_pos] = sym;
            out_pos += 1;
            remaining_bits -= nb as isize;
            if remaining_bits < -(mb as isize) {
                return Err(ZstdError::MalformedLiterals);
            }
            let next_bits = br.read_padded(nb) as usize;
            bit_buf = ((bit_buf << nb) | next_bits) & mask;
        }
        Ok(())
    }
}

struct OutBuf {
    ptr: *mut u8,
    cap: usize,
    pos: usize,
}

impl OutBuf {
    fn ensure<A: ZstdAlloc>(&mut self, alloc: &mut A, extra: usize) -> Result<(), ZstdError> {
        let needed = self.pos.checked_add(extra).ok_or(ZstdError::OutOfMemory)?;
        if needed <= self.cap {
            return Ok(());
        }
        let mut new_cap = if self.cap == 0 {
            if extra > 65536 {
                extra
            } else {
                65536
            }
        } else {
            self.cap
        };
        while new_cap < needed {
            new_cap = new_cap.checked_mul(2).ok_or(ZstdError::OutOfMemory)?;
        }
        let new_ptr = alloc.alloc(new_cap);
        if new_ptr.is_null() {
            return Err(ZstdError::OutOfMemory);
        }
        if self.pos > 0 && !self.ptr.is_null() {
            unsafe {
                core::ptr::copy_nonoverlapping(self.ptr, new_ptr, self.pos);
            }
        }
        if !self.ptr.is_null() && self.cap > 0 {
            alloc.free(self.ptr, self.cap);
        }
        self.ptr = new_ptr;
        self.cap = new_cap;
        Ok(())
    }

    fn push_slice<A: ZstdAlloc>(&mut self, alloc: &mut A, src: &[u8]) -> Result<(), ZstdError> {
        self.ensure(alloc, src.len())?;
        if !src.is_empty() {
            unsafe {
                core::ptr::copy_nonoverlapping(src.as_ptr(), self.ptr.add(self.pos), src.len());
            }
            self.pos += src.len();
        }
        Ok(())
    }

    fn push_repeat<A: ZstdAlloc>(&mut self, alloc: &mut A, byte: u8, count: usize) -> Result<(), ZstdError> {
        self.ensure(alloc, count)?;
        unsafe {
            core::ptr::write_bytes(self.ptr.add(self.pos), byte, count);
        }
        self.pos += count;
        Ok(())
    }

    fn copy_back<A: ZstdAlloc>(&mut self, alloc: &mut A, offset: usize, count: usize) -> Result<(), ZstdError> {
        if offset == 0 || offset > self.pos {
            return Err(ZstdError::MalformedSequence);
        }
        self.ensure(alloc, count)?;
        let mut i = 0usize;
        while i < count {
            unsafe {
                let b = *self.ptr.add(self.pos - offset);
                *self.ptr.add(self.pos) = b;
            }
            self.pos += 1;
            i += 1;
        }
        Ok(())
    }
}

fn decode_literals(
    block: &[u8],
    pos: &mut usize,
    huff: &mut HuffTable,
    lit_buf: &mut [u8],
) -> Result<usize, ZstdError> {
    if *pos >= block.len() {
        return Err(ZstdError::MalformedLiterals);
    }
    let b0 = block[*pos];
    let lit_type = b0 & 3;
    let size_fmt = (b0 >> 2) & 3;

    match lit_type {
        0 => {
            // Raw literals
            let (regen, hdr_len) = match size_fmt {
                0 | 2 => ((b0 >> 3) as usize, 1usize),
                1 => {
                    if *pos + 2 > block.len() {
                        return Err(ZstdError::MalformedLiterals);
                    }
                    (((b0 as usize) >> 4) | ((block[*pos + 1] as usize) << 4), 2usize)
                }
                _ => {
                    if *pos + 3 > block.len() {
                        return Err(ZstdError::MalformedLiterals);
                    }
                    (
                        ((b0 as usize) >> 4)
                            | ((block[*pos + 1] as usize) << 4)
                            | ((block[*pos + 2] as usize) << 12),
                        3usize,
                    )
                }
            };
            *pos += hdr_len;
            if *pos + regen > block.len() || regen > lit_buf.len() {
                return Err(ZstdError::MalformedLiterals);
            }
            unsafe {
                core::ptr::copy_nonoverlapping(block.as_ptr().add(*pos), lit_buf.as_mut_ptr(), regen);
            }
            *pos += regen;
            Ok(regen)
        }
        1 => {
            // RLE literals
            let (regen, hdr_len) = match size_fmt {
                0 | 2 => ((b0 >> 3) as usize, 1usize),
                1 => {
                    if *pos + 2 > block.len() {
                        return Err(ZstdError::MalformedLiterals);
                    }
                    (((b0 as usize) >> 4) | ((block[*pos + 1] as usize) << 4), 2usize)
                }
                _ => {
                    if *pos + 3 > block.len() {
                        return Err(ZstdError::MalformedLiterals);
                    }
                    (
                        ((b0 as usize) >> 4)
                            | ((block[*pos + 1] as usize) << 4)
                            | ((block[*pos + 2] as usize) << 12),
                        3usize,
                    )
                }
            };
            *pos += hdr_len;
            if *pos + 1 > block.len() || regen > lit_buf.len() {
                return Err(ZstdError::MalformedLiterals);
            }
            let val = block[*pos];
            *pos += 1;
            unsafe {
                core::ptr::write_bytes(lit_buf.as_mut_ptr(), val, regen);
            }
            Ok(regen)
        }
        2 | 3 => {
            // Compressed (2) or Treeless (3) Huffman literals
            let (single_stream, regen, comp, hdr_len) = match size_fmt {
                0 => {
                    if *pos + 3 > block.len() {
                        return Err(ZstdError::MalformedLiterals);
                    }
                    let v = (b0 as usize)
                        | ((block[*pos + 1] as usize) << 8)
                        | ((block[*pos + 2] as usize) << 16);
                    (true, (v >> 4) & 0x3FF, (v >> 14) & 0x3FF, 3usize)
                }
                1 => {
                    if *pos + 3 > block.len() {
                        return Err(ZstdError::MalformedLiterals);
                    }
                    let v = (b0 as usize)
                        | ((block[*pos + 1] as usize) << 8)
                        | ((block[*pos + 2] as usize) << 16);
                    (false, (v >> 4) & 0x3FF, (v >> 14) & 0x3FF, 3usize)
                }
                2 => {
                    if *pos + 4 > block.len() {
                        return Err(ZstdError::MalformedLiterals);
                    }
                    let v = (b0 as usize)
                        | ((block[*pos + 1] as usize) << 8)
                        | ((block[*pos + 2] as usize) << 16)
                        | ((block[*pos + 3] as usize) << 24);
                    (false, (v >> 4) & 0x3FFF, (v >> 18) & 0x3FFF, 4usize)
                }
                _ => {
                    if *pos + 5 > block.len() {
                        return Err(ZstdError::MalformedLiterals);
                    }
                    let v = (b0 as u64)
                        | ((block[*pos + 1] as u64) << 8)
                        | ((block[*pos + 2] as u64) << 16)
                        | ((block[*pos + 3] as u64) << 24)
                        | ((block[*pos + 4] as u64) << 32);
                    (
                        false,
                        ((v >> 4) & 0x3FFFF) as usize,
                        ((v >> 22) & 0x3FFFF) as usize,
                        5usize,
                    )
                }
            };
            *pos += hdr_len;
            if *pos + comp > block.len() || regen > lit_buf.len() {
                return Err(ZstdError::MalformedLiterals);
            }
            let payload = sub(block, *pos, *pos + comp);
            *pos += comp;
            let mut p_off = 0usize;
            if lit_type == 2 {
                p_off = huff.load_tree(payload)?;
            } else if !huff.ready {
                return Err(ZstdError::TreelessLiteralsFirst);
            }
            let streams = sub(payload, p_off, payload.len());
            if single_stream {
                huff.decode_stream(streams, sub_mut(lit_buf, 0, regen))?;
            } else {
                if streams.len() < 6 {
                    return Err(ZstdError::MalformedLiterals);
                }
                let s1_len = u16_le(streams[0], streams[1]) as usize;
                let s2_len = u16_le(streams[2], streams[3]) as usize;
                let s3_len = u16_le(streams[4], streams[5]) as usize;
                let body = sub(streams, 6, streams.len());
                let end1 = s1_len;
                let end2 = end1.checked_add(s2_len).ok_or(ZstdError::MalformedLiterals)?;
                let end3 = end2.checked_add(s3_len).ok_or(ZstdError::MalformedLiterals)?;
                if end3 > body.len() {
                    return Err(ZstdError::MalformedLiterals);
                }
                let q = (regen + 3) / 4;
                let r1 = q;
                let r2 = q;
                let r3 = q;
                let r4 = regen.checked_sub(q * 3).ok_or(ZstdError::MalformedLiterals)?;
                huff.decode_stream(sub(body, 0, end1), sub_mut(lit_buf, 0, r1))?;
                huff.decode_stream(sub(body, end1, end2), sub_mut(lit_buf, r1, r1 + r2))?;
                huff.decode_stream(sub(body, end2, end3), sub_mut(lit_buf, r1 + r2, r1 + r2 + r3))?;
                huff.decode_stream(
                    sub(body, end3, body.len()),
                    sub_mut(lit_buf, r1 + r2 + r3, r1 + r2 + r3 + r4),
                )?;
            }
            Ok(regen)
        }
        _ => Err(ZstdError::MalformedLiterals),
    }
}

fn load_seq_table(
    data: &[u8],
    pos: &mut usize,
    mode: u8,
    tbl: &mut FseTable,
    default_dist: &[i16],
    default_acc: u8,
    max_sym: usize,
    max_acc: u8,
) -> Result<(), ZstdError> {
    match mode {
        0 => tbl.init_norm(default_dist, default_acc, max_acc),
        1 => {
            if *pos >= data.len() {
                return Err(ZstdError::EndOfStream);
            }
            tbl.init_rle(data[*pos]);
            *pos += 1;
            Ok(())
        }
        2 => {
            let mut norm = [0i16; 64];
            let (acc, used) =
                read_fse_ncount(sub(data, *pos, data.len()), max_sym, max_acc, sub_mut(&mut norm, 0, max_sym))?;
            *pos += used;
            tbl.init_norm(sub(&norm, 0, max_sym), acc, max_acc)
        }
        3 => {
            if !tbl.ready {
                return Err(ZstdError::RepeatModeFirst);
            }
            Ok(())
        }
        _ => Err(ZstdError::MalformedFseTable),
    }
}

/// Decompresses a single Zstd frame into a buffer allocated via `alloc`.
/// Returns `(ptr, len)` on success.
#[cfg(test)]
pub fn decompress_zstd<A: ZstdAlloc>(
    alloc: &mut A,
    input: &[u8],
) -> Result<(*mut u8, usize), ZstdError> {
    decompress_zstd_raw_inner(alloc, input.as_ptr(), input.len())
}

pub fn decompress_zstd_raw<A: ZstdAlloc>(
    alloc: &mut A,
    input_ptr: *const u8,
    input_len: usize,
    out_ptr_slot: *mut *mut u8,
    out_len_slot: *mut usize,
) -> u8 {
    match decompress_zstd_raw_inner(alloc, input_ptr, input_len) {
        Ok((p, l)) => {
            unsafe {
                *out_ptr_slot = p;
                *out_len_slot = l;
            }
            0
        }
        Err(e) => (e as u8) + 1,
    }
}

fn decompress_zstd_raw_inner<A: ZstdAlloc>(
    alloc: &mut A,
    input_ptr: *const u8,
    input_len: usize,
) -> Result<(*mut u8, usize), ZstdError> {
    let mut r = Reader {
        ptr: input_ptr,
        len: input_len,
        pos: 0,
    };
    let magic = if input_len < 4 {
        return Err(ZstdError::EndOfStream);
    } else {
        unsafe {
            let v = u32_le(
                *input_ptr,
                *input_ptr.add(1),
                *input_ptr.add(2),
                *input_ptr.add(3),
            );
            r.pos = 4;
            v
        }
    };
    if magic != ZSTD_MAGIC {
        return Err(ZstdError::BadMagic);
    }

    let fhd = if r.pos >= r.len {
        return Err(ZstdError::EndOfStream);
    } else {
        let b = unsafe { *r.ptr.add(r.pos) };
        r.pos += 1;
        b
    };
    let dict_id_flag = fhd & 3;
    let checksum_flag = (fhd >> 2) & 1 != 0;
    if (fhd >> 3) & 1 != 0 {
        return Err(ZstdError::ReservedBitSet);
    }
    let single_seg = (fhd >> 5) & 1 != 0;
    let fcs_flag = (fhd >> 6) & 3;

    let mut _window_size = 0usize;
    if !single_seg {
        let wd = r.take_byte()?;
        let exp = (wd >> 3) as usize;
        let mant = (wd & 7) as usize;
        let base = 1usize << (10 + exp);
        _window_size = base + (base / 8) * mant;
        if _window_size > 128 * 1024 * 1024 {
            return Err(ZstdError::WindowOversize);
        }
    }

    if dict_id_flag != 0 {
        return Err(ZstdError::DictionaryUnsupported);
    }

    let fcs_bytes: usize = match fcs_flag {
        0 => if single_seg { 1 } else { 0 },
        1 => 2,
        2 => 4,
        _ => 8,
    };
    let mut content_size: usize = 0;
    if fcs_bytes > 0 {
        let mut v = r.take_var_le(fcs_bytes)? as usize;
        if fcs_flag == 1 {
            v = v.checked_add(256).ok_or(ZstdError::ContentOversize)?;
        }
        if v > 256 * 1024 * 1024 {
            return Err(ZstdError::ContentOversize);
        }
        content_size = v;
    }

    let lit_ptr = alloc.alloc(BLOCK_SIZE_MAX);
    if lit_ptr.is_null() {
        return Err(ZstdError::OutOfMemory);
    }
    let lit_buf = unsafe { core::slice::from_raw_parts_mut(lit_ptr, BLOCK_SIZE_MAX) };

    let mut out = OutBuf {
        ptr: core::ptr::null_mut(),
        cap: 0,
        pos: 0,
    };
    if content_size > 0 {
        let new_ptr = alloc.alloc(content_size);
        if new_ptr.is_null() {
            alloc.free(lit_ptr, BLOCK_SIZE_MAX);
            return Err(ZstdError::OutOfMemory);
        }
        out.ptr = new_ptr;
        out.cap = content_size;
    }

    let mut huff = HuffTable::empty();
    let mut ll_tbl = FseTable::empty();
    let mut of_tbl = FseTable::empty();
    let mut ml_tbl = FseTable::empty();
    let mut rep = [1usize, 4usize, 8usize];

    macro_rules! bail {
        ($e:expr) => {{
            alloc.free(lit_ptr, BLOCK_SIZE_MAX);
            if !out.ptr.is_null() && out.cap > 0 {
                alloc.free(out.ptr, out.cap);
            }
            return Err($e);
        }};
    }
    macro_rules! try_z {
        ($expr:expr) => {
            match $expr {
                Ok(v) => v,
                Err(e) => bail!(e),
            }
        };
    }

    loop {
        let b0 = try_z!(r.take_byte()) as u32;
        let b1 = try_z!(r.take_byte()) as u32;
        let b2 = try_z!(r.take_byte()) as u32;
        let bh = b0 | (b1 << 8) | (b2 << 16);
        let last_block = (bh & 1) != 0;
        let block_type = (bh >> 1) & 3;
        let block_size = (bh >> 3) as usize;

        match block_type {
            0 => {
                if block_size > BLOCK_SIZE_MAX {
                    bail!(ZstdError::BlockOversize);
                }
                let s = try_z!(r.take_slice(block_size));
                try_z!(out.push_slice(alloc, s));
            }
            1 => {
                if block_size > BLOCK_SIZE_MAX {
                    bail!(ZstdError::BlockOversize);
                }
                let byte = try_z!(r.take_byte());
                try_z!(out.push_repeat(alloc, byte, block_size));
            }
            2 => {
                if block_size > BLOCK_SIZE_MAX {
                    bail!(ZstdError::BlockOversize);
                }
                let block = try_z!(r.take_slice(block_size));
                let mut pos = 0usize;
                let lit_len = try_z!(decode_literals(block, &mut pos, &mut huff, lit_buf));
                if pos >= block.len() {
                    bail!(ZstdError::MalformedSequence);
                }
                let mut num_seq = block[pos] as usize;
                pos += 1;
                if num_seq >= 128 {
                    if num_seq == 255 {
                        if pos + 2 > block.len() {
                            bail!(ZstdError::MalformedSequence);
                        }
                        num_seq = (u16_le(block[pos], block[pos + 1]) as usize) + 0x7F00;
                        pos += 2;
                    } else {
                        if pos >= block.len() {
                            bail!(ZstdError::MalformedSequence);
                        }
                        num_seq = ((num_seq - 128) << 8) + (block[pos] as usize);
                        pos += 1;
                    }
                }

                let mut lit_cursor = 0usize;
                if num_seq > 0 {
                    if pos >= block.len() {
                        bail!(ZstdError::MalformedSequence);
                    }
                    let modes = block[pos];
                    pos += 1;
                    if (modes & 3) != 0 {
                        bail!(ZstdError::ReservedBitSet);
                    }
                    let ll_mode = (modes >> 6) & 3;
                    let of_mode = (modes >> 4) & 3;
                    let ml_mode = (modes >> 2) & 3;
                    try_z!(load_seq_table(block, &mut pos, ll_mode, &mut ll_tbl, &LL_DEFAULT_DIST, 6, 36, 9));
                    try_z!(load_seq_table(block, &mut pos, of_mode, &mut of_tbl, &OF_DEFAULT_DIST, 5, 32, 8));
                    try_z!(load_seq_table(block, &mut pos, ml_mode, &mut ml_tbl, &ML_DEFAULT_DIST, 6, 53, 9));

                    let mut br = try_z!(RevBits::new(sub(block, pos, block.len())));
                    let mut ll_st = if ll_tbl.is_rle { 0 } else { try_z!(br.read(ll_tbl.acc_log as u32)) as usize };
                    let mut of_st = if of_tbl.is_rle { 0 } else { try_z!(br.read(of_tbl.acc_log as u32)) as usize };
                    let mut ml_st = if ml_tbl.is_rle { 0 } else { try_z!(br.read(ml_tbl.acc_log as u32)) as usize };

                    let mut s_idx = 0usize;
                    while s_idx < num_seq {
                        let ll_code = ll_tbl.decode_sym(ll_st) as usize;
                        let of_code = of_tbl.decode_sym(of_st) as u32;
                        let ml_code = ml_tbl.decode_sym(ml_st) as usize;
                        if ll_code >= 36 || ml_code >= 53 || of_code >= 32 {
                            bail!(ZstdError::MalformedSequence);
                        }

                        let (of_base, of_bits) = (1u32 << of_code, of_code);
                        let (ml_base, ml_bits) = ML_CODE_TABLE[ml_code];
                        let (ll_base, ll_bits) = LL_CODE_TABLE[ll_code];

                        let of_extra = try_z!(br.read(of_bits));
                        let ml_extra = try_z!(br.read(ml_bits as u32));
                        let ll_extra = try_z!(br.read(ll_bits as u32));

                        let lit_count = (ll_base + ll_extra) as usize;
                        let match_len = (ml_base + ml_extra) as usize;
                        let raw_off = (of_base + of_extra) as usize;

                        let offset = if raw_off > 3 {
                            let o = raw_off - 3;
                            rep[2] = rep[1];
                            rep[1] = rep[0];
                            rep[0] = o;
                            o
                        } else {
                            let idx = raw_off - 1 + if lit_count == 0 { 1 } else { 0 };
                            match idx {
                                0 => rep[0],
                                1 => {
                                    let v = rep[1];
                                    rep[1] = rep[0];
                                    rep[0] = v;
                                    v
                                }
                                2 => {
                                    let v = rep[2];
                                    rep[2] = rep[1];
                                    rep[1] = rep[0];
                                    rep[0] = v;
                                    v
                                }
                                _ => {
                                    let v = match rep[0].checked_sub(1) {
                                        Some(x) => x,
                                        None => bail!(ZstdError::MalformedSequence),
                                    };
                                    rep[2] = rep[1];
                                    rep[1] = rep[0];
                                    rep[0] = v;
                                    v
                                }
                            }
                        };

                        if lit_cursor + lit_count > lit_len {
                            bail!(ZstdError::MalformedSequence);
                        }
                        if lit_count > 0 {
                            try_z!(out.push_slice(alloc, sub(lit_buf, lit_cursor, lit_cursor + lit_count)));
                            lit_cursor += lit_count;
                        }
                        try_z!(out.copy_back(alloc, offset, match_len));

                        s_idx += 1;
                        if s_idx < num_seq {
                            ll_tbl.update(&mut ll_st, &mut br);
                            ml_tbl.update(&mut ml_st, &mut br);
                            of_tbl.update(&mut of_st, &mut br);
                        }
                    }
                }

                if lit_cursor < lit_len {
                    try_z!(out.push_slice(alloc, sub(lit_buf, lit_cursor, lit_len)));
                }
            }
            _ => bail!(ZstdError::ReservedBlock),
        }

        if last_block {
            break;
        }
    }
    if checksum_flag {
        let _ = try_z!(r.take_u32_le());
    }

    alloc.free(lit_ptr, BLOCK_SIZE_MAX);
    Ok((out.ptr, out.pos))
}
