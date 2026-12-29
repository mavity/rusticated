//! Freestanding, zero-relocation RFC 1950 (zlib), RFC 1951 (DEFLATE/INFLATE),
//! and RFC 1952 (gzip) + UTF-8 decoder for `__rusticated.zlib`.
//! Zero relocations: all tables computed at runtime or stored as pure integer arrays.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");

pub fn crc32(data: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (data) |b| {
        crc ^= b;
        var k: u4 = 0;
        while (k < 8) : (k += 1) {
            const mask = @as(u32, 0) -% (crc & 1);
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    return ~crc;
}

pub fn adler32(data: []const u8) u32 {
    var s1: u32 = 1;
    var s2: u32 = 0;
    for (data) |b| {
        s1 = (s1 + b) % 65521;
        s2 = (s2 + s1) % 65521;
    }
    return (s2 << 16) | s1;
}

// ============================================================================
// RFC 1951 INFLATE (stored + fixed Huffman + dynamic Huffman)
// ============================================================================

const BitReader = struct {
    src: []const u8,
    byte_pos: usize = 0,
    bit_buf: u32 = 0,
    bit_cnt: u5 = 0,

    fn ensure(self: *BitReader, n: u5) bool {
        while (self.bit_cnt < n) {
            if (self.byte_pos >= self.src.len) return false;
            self.bit_buf |= @as(u32, self.src[self.byte_pos]) << self.bit_cnt;
            self.byte_pos += 1;
            self.bit_cnt += 8;
        }
        return true;
    }

    fn readBits(self: *BitReader, n: u5) ?u32 {
        if (n == 0) return 0;
        if (!self.ensure(n)) return null;
        const mask = (@as(u32, 1) << n) - 1;
        const v = self.bit_buf & mask;
        self.bit_buf >>= n;
        self.bit_cnt -= n;
        return v;
    }

    fn alignByte(self: *BitReader) void {
        const drop: u5 = @intCast(self.bit_cnt & 7);
        self.bit_buf >>= drop;
        self.bit_cnt -= drop;
    }
};

const HuffTable = struct {
    counts: [16]u16 = @splat(0),
    symbols: [320]u16 = @splat(0),

    fn build(self: *HuffTable, lengths: []const u8) bool {
        self.counts = @splat(0);
        for (lengths) |l| {
            if (l >= 16) return false;
            self.counts[l] += 1;
        }
        self.counts[0] = 0;
        var offs: [16]u16 = @splat(0);
        var total: u16 = 0;
        for (1..16) |b| {
            offs[b] = total;
            total += self.counts[b];
        }
        if (total > self.symbols.len) return false;
        for (lengths, 0..) |l, sym| {
            if (l != 0) {
                self.symbols[offs[l]] = @intCast(sym);
                offs[l] += 1;
            }
        }
        return true;
    }

    fn decode(self: *const HuffTable, br: *BitReader) ?u16 {
        var code: i32 = 0;
        var first: i32 = 0;
        var index: usize = 0;
        for (1..16) |len| {
            const bit = br.readBits(1) orelse return null;
            code |= @intCast(bit);
            const count: i32 = self.counts[len];
            if (code - count < first) {
                return self.symbols[index + @as(usize, @intCast(code - first))];
            }
            index += @intCast(count);
            first = (first + count) << 1;
            code <<= 1;
        }
        return null;
    }
};

const LEN_BASE = [_]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
const LEN_EXTRA = [_]u5{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
const DIST_BASE = [_]u16{ 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
const DIST_EXTRA = [_]u5{ 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 };
const CL_ORDER = [_]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

pub fn inflateRaw(arena: *arena_mod.PalArena, src: []const u8, out: *arena_mod.PalVec(u8)) bool {
    var br: BitReader = .{ .src = src };
    var lit_tab: HuffTable = .{};
    var dist_tab: HuffTable = .{};

    while (true) {
        const bfinal = br.readBits(1) orelse return false;
        const btype = br.readBits(2) orelse return false;

        if (btype == 0) {
            br.alignByte();
            const len = br.readBits(16) orelse return false;
            const nlen = br.readBits(16) orelse return false;
            if ((len ^ 0xFFFF) != nlen) return false;
            var k: u32 = 0;
            while (k < len) : (k += 1) {
                const byte = br.readBits(8) orelse return false;
                if (!out.append(arena, @truncate(byte))) return false;
            }
        } else if (btype == 1 or btype == 2) {
            if (btype == 1) {
                var lit_lens: [288]u8 = undefined;
                for (0..144) |i| lit_lens[i] = 8;
                for (144..256) |i| lit_lens[i] = 9;
                for (256..280) |i| lit_lens[i] = 7;
                for (280..288) |i| lit_lens[i] = 8;
                if (!lit_tab.build(&lit_lens)) return false;
                var dist_lens: [32]u8 = @splat(5);
                if (!dist_tab.build(&dist_lens)) return false;
            } else {
                const hlit = (br.readBits(5) orelse return false) + 257;
                const hdist = (br.readBits(5) orelse return false) + 1;
                const hclen = (br.readBits(4) orelse return false) + 4;
                if (hlit > 286 or hdist > 30) return false;
                var cl_lens: [19]u8 = @splat(0);
                for (0..hclen) |i| {
                    cl_lens[CL_ORDER[i]] = @truncate(br.readBits(3) orelse return false);
                }
                var cl_tab: HuffTable = .{};
                if (!cl_tab.build(&cl_lens)) return false;

                var all_lens: [320]u8 = @splat(0);
                const total = hlit + hdist;
                var idx: usize = 0;
                while (idx < total) {
                    const sym = cl_tab.decode(&br) orelse return false;
                    if (sym < 16) {
                        all_lens[idx] = @truncate(sym);
                        idx += 1;
                    } else if (sym == 16) {
                        if (idx == 0) return false;
                        const rep = (br.readBits(2) orelse return false) + 3;
                        const prev = all_lens[idx - 1];
                        for (0..rep) |_| {
                            if (idx >= total) return false;
                            all_lens[idx] = prev;
                            idx += 1;
                        }
                    } else if (sym == 17) {
                        const rep = (br.readBits(3) orelse return false) + 3;
                        for (0..rep) |_| {
                            if (idx >= total) return false;
                            all_lens[idx] = 0;
                            idx += 1;
                        }
                    } else if (sym == 18) {
                        const rep = (br.readBits(7) orelse return false) + 11;
                        for (0..rep) |_| {
                            if (idx >= total) return false;
                            all_lens[idx] = 0;
                            idx += 1;
                        }
                    } else return false;
                }
                if (!lit_tab.build(all_lens[0..hlit])) return false;
                if (!dist_tab.build(all_lens[hlit .. hlit + hdist])) return false;
            }

            while (true) {
                const sym = lit_tab.decode(&br) orelse return false;
                if (sym < 256) {
                    if (!out.append(arena, @truncate(sym))) return false;
                } else if (sym == 256) {
                    break;
                } else {
                    const lidx = sym - 257;
                    if (lidx >= LEN_BASE.len) return false;
                    const lex = br.readBits(LEN_EXTRA[lidx]) orelse return false;
                    const length: usize = LEN_BASE[lidx] + lex;

                    const dsym = dist_tab.decode(&br) orelse return false;
                    if (dsym >= DIST_BASE.len) return false;
                    const dex = br.readBits(DIST_EXTRA[dsym]) orelse return false;
                    const dist: usize = DIST_BASE[dsym] + dex;
                    if (dist == 0 or dist > out.items.len) return false;

                    for (0..length) |_| {
                        const b = out.items[out.items.len - dist];
                        if (!out.append(arena, b)) return false;
                    }
                }
            }
        } else {
            return false;
        }

        if (bfinal != 0) break;
    }
    return true;
}

const BitWriter = struct {
    arena: *arena_mod.PalArena,
    out: *arena_mod.PalVec(u8),
    buf: u32 = 0,
    cnt: u5 = 0,

    fn writeBits(self: *BitWriter, val: u32, n: u5) bool {
        if (n == 0) return true;
        self.buf |= (val & ((@as(u32, 1) << n) - 1)) << self.cnt;
        self.cnt += n;
        while (self.cnt >= 8) {
            if (!self.out.append(self.arena, @truncate(self.buf))) return false;
            self.buf >>= 8;
            self.cnt -= 8;
        }
        return true;
    }

    fn writeBitsRev(self: *BitWriter, code: u32, n: u5) bool {
        var rev: u32 = 0;
        var i: u5 = 0;
        while (i < n) : (i += 1) {
            rev = (rev << 1) | ((code >> i) & 1);
        }
        return self.writeBits(rev, n);
    }

    fn writeFixedLitLen(self: *BitWriter, sym: u16) bool {
        if (sym <= 143) return self.writeBitsRev(0x30 + sym, 8);
        if (sym <= 255) return self.writeBitsRev(0x190 + (sym - 144), 9);
        if (sym <= 279) return self.writeBitsRev(sym - 256, 7);
        return self.writeBitsRev(0xC0 + (sym - 280), 8);
    }

    fn flush(self: *BitWriter) bool {
        if (self.cnt > 0) {
            if (!self.out.append(self.arena, @truncate(self.buf))) return false;
            self.buf = 0;
            self.cnt = 0;
        }
        return true;
    }
};

/// RFC 1951 DEFLATE encoder using LZ77 hash-chain matching + Fixed Huffman
/// (`BTYPE=01`). Zero relocations, lossless roundtrip with any RFC 1951/1950/1952 decoder.
pub fn deflateRaw(arena: *arena_mod.PalArena, src: []const u8, out: *arena_mod.PalVec(u8)) bool {
    var bw: BitWriter = .{ .arena = arena, .out = out };
    // BFINAL=1, BTYPE=01 (fixed Huffman)
    if (!bw.writeBits(1, 1)) return false;
    if (!bw.writeBits(1, 2)) return false;

    const len_base = [_]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
    const len_extra = [_]u5{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
    const dist_base = [_]u16{ 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
    const dist_extra = [_]u5{ 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 };

    var head: [4096]u32 = @splat(0xFFFF_FFFF);
    var pos: usize = 0;
    while (pos < src.len) {
        var best_len: usize = 0;
        var best_dist: usize = 0;
        if (pos + 3 <= src.len) {
            const h: usize = ((@as(u32, src[pos]) << 8) ^ (@as(u32, src[pos + 1]) << 4) ^ @as(u32, src[pos + 2])) & 4095;
            const prev = head[h];
            head[h] = @intCast(pos);
            if (prev != 0xFFFF_FFFF and pos > prev and pos - prev <= 32768) {
                const max_l = @min(@as(usize, 258), src.len - pos);
                var ml: usize = 0;
                while (ml < max_l and src[prev + ml] == src[pos + ml]) : (ml += 1) {}
                if (ml >= 3) {
                    best_len = ml;
                    best_dist = pos - prev;
                }
            }
        }
        if (best_len >= 3) {
            // Find length code (257..285)
            var li: usize = 0;
            while (li + 1 < len_base.len and len_base[li + 1] <= best_len) : (li += 1) {}
            if (!bw.writeFixedLitLen(@intCast(257 + li))) return false;
            if (len_extra[li] > 0) {
                if (!bw.writeBits(@intCast(best_len - len_base[li]), len_extra[li])) return false;
            }
            // Find distance code (0..29)
            var di: usize = 0;
            while (di + 1 < dist_base.len and dist_base[di + 1] <= best_dist) : (di += 1) {}
            if (!bw.writeBitsRev(@intCast(di), 5)) return false;
            if (dist_extra[di] > 0) {
                if (!bw.writeBits(@intCast(best_dist - dist_base[di]), dist_extra[di])) return false;
            }
            // Update hash for intermediate bytes
            var k: usize = 1;
            while (k < best_len and pos + k + 3 <= src.len) : (k += 1) {
                const p2 = pos + k;
                const h2: usize = ((@as(u32, src[p2]) << 8) ^ (@as(u32, src[p2 + 1]) << 4) ^ @as(u32, src[p2 + 2])) & 4095;
                head[h2] = @intCast(p2);
            }
            pos += best_len;
        } else {
            if (!bw.writeFixedLitLen(src[pos])) return false;
            pos += 1;
        }
    }
    // End of block (256)
    if (!bw.writeFixedLitLen(256)) return false;
    return bw.flush();
}

pub fn deflateZlib(arena: *arena_mod.PalArena, src: []const u8, out: *arena_mod.PalVec(u8)) bool {
    // Zlib header: CMF=0x78, FLG=0x01
    if (!out.append(arena, 0x78)) return false;
    if (!out.append(arena, 0x01)) return false;
    if (!deflateRaw(arena, src, out)) return false;
    const ad = adler32(src);
    var abuf: [4]u8 = undefined;
    std.mem.writeInt(u32, &abuf, ad, .big);
    return out.appendSlice(arena, &abuf);
}

pub fn inflateZlib(arena: *arena_mod.PalArena, src: []const u8, out: *arena_mod.PalVec(u8)) bool {
    if (src.len < 6) return false;
    const cmf = src[0];
    const flg = src[1];
    if ((cmf & 0x0F) != 8) return false;
    if (((@as(u16, cmf) << 8) | flg) % 31 != 0) return false;
    const hdr_len: usize = if ((flg & 0x20) != 0) 6 else 2;
    if (src.len < hdr_len + 4) return false;
    const start_len = out.items.len;
    if (!inflateRaw(arena, src[hdr_len .. src.len - 4], out)) return false;
    const want_ad = std.mem.readInt(u32, src[src.len - 4 ..][0..4], .big);
    return adler32(out.items[start_len..]) == want_ad;
}

pub fn gzipCompress(arena: *arena_mod.PalArena, src: []const u8, out: *arena_mod.PalVec(u8)) bool {
    const hdr = [_]u8{ 0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF };
    if (!out.appendSlice(arena, &hdr)) return false;
    if (!deflateRaw(arena, src, out)) return false;
    var tr: [8]u8 = undefined;
    std.mem.writeInt(u32, tr[0..4], crc32(src), .little);
    std.mem.writeInt(u32, tr[4..8], @truncate(src.len), .little);
    return out.appendSlice(arena, &tr);
}

pub fn gunzipDecompress(arena: *arena_mod.PalArena, src: []const u8, out: *arena_mod.PalVec(u8)) bool {
    if (src.len < 18) return false;
    if (src[0] != 0x1F or src[1] != 0x8B or src[2] != 0x08) return false;
    const flg = src[3];
    var pos: usize = 10;
    if ((flg & 0x04) != 0) { // FEXTRA
        if (pos + 2 > src.len) return false;
        const xlen = std.mem.readInt(u16, src[pos..][0..2], .little);
        pos += 2 + xlen;
    }
    if ((flg & 0x08) != 0) { // FNAME
        while (pos < src.len and src[pos] != 0) pos += 1;
        pos += 1;
    }
    if ((flg & 0x10) != 0) { // FCOMMENT
        while (pos < src.len and src[pos] != 0) pos += 1;
        pos += 1;
    }
    if ((flg & 0x02) != 0) pos += 2; // FHCRC
    if (pos + 8 > src.len) return false;
    const start_len = out.items.len;
    if (!inflateRaw(arena, src[pos .. src.len - 8], out)) return false;
    const want_crc = std.mem.readInt(u32, src[src.len - 8 ..][0..4], .little);
    return crc32(out.items[start_len..]) == want_crc;
}

test "zlib_host roundtrips raw deflate, zlib, and gzip with checksums" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const payload = "Hello Mohabbat Hourglass zlib/gzip test payload 1234567890!";
    var zbuf: arena_mod.PalVec(u8) = .{};
    defer zbuf.deinit(&arena);
    var out: arena_mod.PalVec(u8) = .{};
    defer out.deinit(&arena);

    try std.testing.expect(deflateZlib(&arena, payload, &zbuf));
    try std.testing.expect(inflateZlib(&arena, zbuf.items, &out));
    try std.testing.expectEqualStrings(payload, out.items);

    zbuf.clearRetainingCapacity();
    out.clearRetainingCapacity();
    try std.testing.expect(gzipCompress(&arena, payload, &zbuf));
    try std.testing.expect(gunzipDecompress(&arena, zbuf.items, &out));
    try std.testing.expectEqualStrings(payload, out.items);
}
