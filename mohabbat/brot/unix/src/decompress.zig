const std = @import("std");

pub const block_size_max: usize = 1 << 17;
pub const default_window_len: u32 = 8 * 1024 * 1024;

pub const Error = error{
    OutOfMemory,
    BadMagic,
    BlockOversize,
    ContentOversize,
    DictionaryIdFlagUnsupported,
    EndOfStream,
    HuffmanTreeIncomplete,
    InvalidBitStream,
    MalformedAccuracyLog,
    MalformedBlock,
    MalformedCompressedBlock,
    MalformedFrame,
    MalformedFseBits,
    MalformedFseTable,
    MalformedHuffmanTree,
    MalformedLiteralsHeader,
    MalformedLiteralsLength,
    MalformedLiteralsSection,
    MalformedSequence,
    MissingStartBit,
    ReservedBitSet,
    ReservedBlock,
    RepeatModeFirst,
    TreelessLiteralsFirst,
    UnexpectedEndOfLiteralStream,
    WindowOversize,
    WindowSizeUnknown,
};

const literals_length_default_distribution = [36]i16{
    4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
    2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
    -1, -1, -1, -1,
};

const literals_length_code_table = [36]struct { u32, u5 }{
    .{ 0, 0 },     .{ 1, 0 },      .{ 2, 0 },      .{ 3, 0 },
    .{ 4, 0 },     .{ 5, 0 },      .{ 6, 0 },      .{ 7, 0 },
    .{ 8, 0 },     .{ 9, 0 },      .{ 10, 0 },     .{ 11, 0 },
    .{ 12, 0 },    .{ 13, 0 },     .{ 14, 0 },     .{ 15, 0 },
    .{ 16, 1 },    .{ 18, 1 },     .{ 20, 1 },     .{ 22, 1 },
    .{ 24, 2 },    .{ 28, 2 },     .{ 32, 3 },     .{ 40, 3 },
    .{ 48, 4 },    .{ 64, 6 },     .{ 128, 7 },    .{ 256, 8 },
    .{ 512, 9 },   .{ 1024, 10 },  .{ 2048, 11 },  .{ 4096, 12 },
    .{ 8192, 13 }, .{ 16384, 14 }, .{ 32768, 15 }, .{ 65536, 16 },
};

const match_length_code_table = [53]struct { u32, u5 }{
    .{ 3, 0 },     .{ 4, 0 },     .{ 5, 0 },      .{ 6, 0 },      .{ 7, 0 },      .{ 8, 0 },
    .{ 9, 0 },     .{ 10, 0 },    .{ 11, 0 },     .{ 12, 0 },     .{ 13, 0 },     .{ 14, 0 },
    .{ 15, 0 },    .{ 16, 0 },    .{ 17, 0 },     .{ 18, 0 },     .{ 19, 0 },     .{ 20, 0 },
    .{ 21, 0 },    .{ 22, 0 },    .{ 23, 0 },     .{ 24, 0 },     .{ 25, 0 },     .{ 26, 0 },
    .{ 27, 0 },    .{ 28, 0 },    .{ 29, 0 },     .{ 30, 0 },     .{ 31, 0 },     .{ 32, 0 },
    .{ 33, 0 },    .{ 34, 0 },    .{ 35, 1 },     .{ 37, 1 },     .{ 39, 1 },     .{ 41, 1 },
    .{ 43, 2 },    .{ 47, 2 },    .{ 51, 3 },     .{ 59, 3 },     .{ 67, 4 },     .{ 83, 4 },
    .{ 99, 5 },    .{ 131, 7 },   .{ 259, 8 },    .{ 515, 9 },    .{ 1027, 10 },  .{ 2051, 11 },
    .{ 4099, 12 }, .{ 8195, 13 }, .{ 16387, 14 }, .{ 32771, 15 }, .{ 65539, 16 },
};

const table_accuracy_log_max = struct {
    const literal = 9;
    const match = 9;
    const offset = 8;
};

const table_symbol_count_max = struct {
    const literal = 36;
    const match = 53;
    const offset = 32;
};

const default_accuracy_log = struct {
    const literal = 6;
    const match = 6;
    const offset = 5;
};

const table_size_max = struct {
    const literal = 1 << table_accuracy_log_max.literal;
    const match = 1 << table_accuracy_log_max.match;
    const offset = 1 << table_accuracy_log_max.offset;
};

const SliceReader = struct {
    data: []const u8,
    pos: usize = 0,

    fn remainingLen(self: *const SliceReader) usize {
        return self.data.len - self.pos;
    }

    fn takeByte(self: *SliceReader) Error!u8 {
        if (self.pos >= self.data.len) return error.EndOfStream;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    fn takeSlice(self: *SliceReader, n: usize) Error![]const u8 {
        if (self.remainingLen() < n) return error.EndOfStream;
        const s = self.data[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }

    fn peekSlice(self: *const SliceReader, n: usize) Error![]const u8 {
        if (self.remainingLen() < n) return error.EndOfStream;
        return self.data[self.pos .. self.pos + n];
    }

    fn toss(self: *SliceReader, n: usize) void {
        self.pos += n;
    }

    fn takeIntLe(self: *SliceReader, comptime T: type) Error!T {
        const size = @divExact(@bitSizeOf(T), 8);
        const s = try self.takeSlice(size);
        return std.mem.readInt(T, s[0..size], .little);
    }

    fn takeVarIntLe(self: *SliceReader, comptime T: type, byte_count: usize) Error!T {
        const s = try self.takeSlice(byte_count);
        var val: T = 0;
        for (s, 0..) |b, i| {
            val |= @as(T, b) << @intCast(i * 8);
        }
        return val;
    }

    fn readSliceAll(self: *SliceReader, dst: []u8) Error!void {
        const s = try self.takeSlice(dst.len);
        @memcpy(dst, s);
    }
};

fn OutBuf(comptime AllocCtx: type) type {
    return struct {
        alloc_ctx: AllocCtx,
        buf: []u8 = &.{},
        pos: usize = 0,

        fn deinit(self: *@This()) void {
            if (self.buf.len > 0) {
                self.alloc_ctx.free(self.buf);
                self.buf = &.{};
            }
        }

        fn ensureExact(self: *@This(), exact_cap: usize) Error!void {
            if (self.buf.len >= exact_cap) return;
            self.buf = self.alloc_ctx.realloc(self.buf, exact_cap) orelse return error.OutOfMemory;
        }

        fn ensureCapacity(self: *@This(), min_cap: usize) Error!void {
            if (self.buf.len >= min_cap) return;
            var new_cap = if (self.buf.len == 0) @as(usize, 64 * 1024) else self.buf.len;
            while (new_cap < min_cap) {
                if (new_cap > std.math.maxInt(usize) / 2) {
                    new_cap = min_cap;
                    break;
                }
                new_cap *= 2;
            }
            self.buf = self.alloc_ctx.realloc(self.buf, new_cap) orelse return error.OutOfMemory;
        }

        fn ensureExtra(self: *@This(), extra: usize) Error!void {
            const needed = std.math.add(usize, self.pos, extra) catch return error.OutOfMemory;
            try self.ensureCapacity(needed);
        }

        fn writeAll(self: *@This(), bytes: []const u8) Error!void {
            try self.ensureExtra(bytes.len);
            @memcpy(self.buf[self.pos .. self.pos + bytes.len], bytes);
            self.pos += bytes.len;
        }

        fn splatByteAll(self: *@This(), b: u8, count: usize) Error!void {
            try self.ensureExtra(count);
            @memset(self.buf[self.pos .. self.pos + count], b);
            self.pos += count;
        }

        fn writableSlice(self: *@This(), n: usize) Error![]u8 {
            try self.ensureExtra(n);
            const s = self.buf[self.pos .. self.pos + n];
            self.pos += n;
            return s;
        }

        fn toOwnedSlice(self: *@This()) Error![]u8 {
            if (self.buf.len == 0) {
                return self.alloc_ctx.alloc(0) orelse return error.OutOfMemory;
            }
            if (self.pos == 0) {
                self.deinit();
                return self.alloc_ctx.alloc(0) orelse return error.OutOfMemory;
            }
            if (self.pos == self.buf.len) {
                const owned = self.buf;
                self.buf = &.{};
                return owned;
            }
            const trimmed = self.alloc_ctx.realloc(self.buf, self.pos) orelse return error.OutOfMemory;
            self.buf = &.{};
            return trimmed;
        }
    };
}

const FseEntry = struct {
    symbol: u8,
    baseline: u16,
    bits: u8,
};

const predefined_literal_fse = [64]FseEntry{
    .{ .symbol = 0, .bits = 4, .baseline = 0 },
    .{ .symbol = 0, .bits = 4, .baseline = 16 },
    .{ .symbol = 1, .bits = 5, .baseline = 32 },
    .{ .symbol = 3, .bits = 5, .baseline = 0 },
    .{ .symbol = 4, .bits = 5, .baseline = 0 },
    .{ .symbol = 6, .bits = 5, .baseline = 0 },
    .{ .symbol = 7, .bits = 5, .baseline = 0 },
    .{ .symbol = 9, .bits = 5, .baseline = 0 },
    .{ .symbol = 10, .bits = 5, .baseline = 0 },
    .{ .symbol = 12, .bits = 5, .baseline = 0 },
    .{ .symbol = 14, .bits = 6, .baseline = 0 },
    .{ .symbol = 16, .bits = 5, .baseline = 0 },
    .{ .symbol = 18, .bits = 5, .baseline = 0 },
    .{ .symbol = 19, .bits = 5, .baseline = 0 },
    .{ .symbol = 21, .bits = 5, .baseline = 0 },
    .{ .symbol = 22, .bits = 5, .baseline = 0 },
    .{ .symbol = 24, .bits = 5, .baseline = 0 },
    .{ .symbol = 25, .bits = 5, .baseline = 32 },
    .{ .symbol = 26, .bits = 5, .baseline = 0 },
    .{ .symbol = 27, .bits = 6, .baseline = 0 },
    .{ .symbol = 29, .bits = 6, .baseline = 0 },
    .{ .symbol = 31, .bits = 6, .baseline = 0 },
    .{ .symbol = 0, .bits = 4, .baseline = 32 },
    .{ .symbol = 1, .bits = 4, .baseline = 0 },
    .{ .symbol = 2, .bits = 5, .baseline = 0 },
    .{ .symbol = 4, .bits = 5, .baseline = 32 },
    .{ .symbol = 5, .bits = 5, .baseline = 0 },
    .{ .symbol = 7, .bits = 5, .baseline = 32 },
    .{ .symbol = 8, .bits = 5, .baseline = 0 },
    .{ .symbol = 10, .bits = 5, .baseline = 32 },
    .{ .symbol = 11, .bits = 5, .baseline = 0 },
    .{ .symbol = 13, .bits = 6, .baseline = 0 },
    .{ .symbol = 16, .bits = 5, .baseline = 32 },
    .{ .symbol = 17, .bits = 5, .baseline = 0 },
    .{ .symbol = 19, .bits = 5, .baseline = 32 },
    .{ .symbol = 20, .bits = 5, .baseline = 0 },
    .{ .symbol = 22, .bits = 5, .baseline = 32 },
    .{ .symbol = 23, .bits = 5, .baseline = 0 },
    .{ .symbol = 25, .bits = 4, .baseline = 0 },
    .{ .symbol = 25, .bits = 4, .baseline = 16 },
    .{ .symbol = 26, .bits = 5, .baseline = 32 },
    .{ .symbol = 28, .bits = 6, .baseline = 0 },
    .{ .symbol = 30, .bits = 6, .baseline = 0 },
    .{ .symbol = 0, .bits = 4, .baseline = 48 },
    .{ .symbol = 1, .bits = 4, .baseline = 16 },
    .{ .symbol = 2, .bits = 5, .baseline = 32 },
    .{ .symbol = 3, .bits = 5, .baseline = 32 },
    .{ .symbol = 5, .bits = 5, .baseline = 32 },
    .{ .symbol = 6, .bits = 5, .baseline = 32 },
    .{ .symbol = 8, .bits = 5, .baseline = 32 },
    .{ .symbol = 9, .bits = 5, .baseline = 32 },
    .{ .symbol = 11, .bits = 5, .baseline = 32 },
    .{ .symbol = 12, .bits = 5, .baseline = 32 },
    .{ .symbol = 15, .bits = 6, .baseline = 0 },
    .{ .symbol = 17, .bits = 5, .baseline = 32 },
    .{ .symbol = 18, .bits = 5, .baseline = 32 },
    .{ .symbol = 20, .bits = 5, .baseline = 32 },
    .{ .symbol = 21, .bits = 5, .baseline = 32 },
    .{ .symbol = 23, .bits = 5, .baseline = 32 },
    .{ .symbol = 24, .bits = 5, .baseline = 32 },
    .{ .symbol = 35, .bits = 6, .baseline = 0 },
    .{ .symbol = 34, .bits = 6, .baseline = 0 },
    .{ .symbol = 33, .bits = 6, .baseline = 0 },
    .{ .symbol = 32, .bits = 6, .baseline = 0 },
};

const predefined_match_fse = [64]FseEntry{
    .{ .symbol = 0, .bits = 6, .baseline = 0 },
    .{ .symbol = 1, .bits = 4, .baseline = 0 },
    .{ .symbol = 2, .bits = 5, .baseline = 32 },
    .{ .symbol = 3, .bits = 5, .baseline = 0 },
    .{ .symbol = 5, .bits = 5, .baseline = 0 },
    .{ .symbol = 6, .bits = 5, .baseline = 0 },
    .{ .symbol = 8, .bits = 5, .baseline = 0 },
    .{ .symbol = 10, .bits = 6, .baseline = 0 },
    .{ .symbol = 13, .bits = 6, .baseline = 0 },
    .{ .symbol = 16, .bits = 6, .baseline = 0 },
    .{ .symbol = 19, .bits = 6, .baseline = 0 },
    .{ .symbol = 22, .bits = 6, .baseline = 0 },
    .{ .symbol = 25, .bits = 6, .baseline = 0 },
    .{ .symbol = 28, .bits = 6, .baseline = 0 },
    .{ .symbol = 31, .bits = 6, .baseline = 0 },
    .{ .symbol = 33, .bits = 6, .baseline = 0 },
    .{ .symbol = 35, .bits = 6, .baseline = 0 },
    .{ .symbol = 37, .bits = 6, .baseline = 0 },
    .{ .symbol = 39, .bits = 6, .baseline = 0 },
    .{ .symbol = 41, .bits = 6, .baseline = 0 },
    .{ .symbol = 43, .bits = 6, .baseline = 0 },
    .{ .symbol = 45, .bits = 6, .baseline = 0 },
    .{ .symbol = 1, .bits = 4, .baseline = 16 },
    .{ .symbol = 2, .bits = 4, .baseline = 0 },
    .{ .symbol = 3, .bits = 5, .baseline = 32 },
    .{ .symbol = 4, .bits = 5, .baseline = 0 },
    .{ .symbol = 6, .bits = 5, .baseline = 32 },
    .{ .symbol = 7, .bits = 5, .baseline = 0 },
    .{ .symbol = 9, .bits = 6, .baseline = 0 },
    .{ .symbol = 12, .bits = 6, .baseline = 0 },
    .{ .symbol = 15, .bits = 6, .baseline = 0 },
    .{ .symbol = 18, .bits = 6, .baseline = 0 },
    .{ .symbol = 21, .bits = 6, .baseline = 0 },
    .{ .symbol = 24, .bits = 6, .baseline = 0 },
    .{ .symbol = 27, .bits = 6, .baseline = 0 },
    .{ .symbol = 30, .bits = 6, .baseline = 0 },
    .{ .symbol = 32, .bits = 6, .baseline = 0 },
    .{ .symbol = 34, .bits = 6, .baseline = 0 },
    .{ .symbol = 36, .bits = 6, .baseline = 0 },
    .{ .symbol = 38, .bits = 6, .baseline = 0 },
    .{ .symbol = 40, .bits = 6, .baseline = 0 },
    .{ .symbol = 42, .bits = 6, .baseline = 0 },
    .{ .symbol = 44, .bits = 6, .baseline = 0 },
    .{ .symbol = 1, .bits = 4, .baseline = 32 },
    .{ .symbol = 1, .bits = 4, .baseline = 48 },
    .{ .symbol = 2, .bits = 4, .baseline = 16 },
    .{ .symbol = 4, .bits = 5, .baseline = 32 },
    .{ .symbol = 5, .bits = 5, .baseline = 32 },
    .{ .symbol = 7, .bits = 5, .baseline = 32 },
    .{ .symbol = 8, .bits = 5, .baseline = 32 },
    .{ .symbol = 11, .bits = 6, .baseline = 0 },
    .{ .symbol = 14, .bits = 6, .baseline = 0 },
    .{ .symbol = 17, .bits = 6, .baseline = 0 },
    .{ .symbol = 20, .bits = 6, .baseline = 0 },
    .{ .symbol = 23, .bits = 6, .baseline = 0 },
    .{ .symbol = 26, .bits = 6, .baseline = 0 },
    .{ .symbol = 29, .bits = 6, .baseline = 0 },
    .{ .symbol = 52, .bits = 6, .baseline = 0 },
    .{ .symbol = 51, .bits = 6, .baseline = 0 },
    .{ .symbol = 50, .bits = 6, .baseline = 0 },
    .{ .symbol = 49, .bits = 6, .baseline = 0 },
    .{ .symbol = 48, .bits = 6, .baseline = 0 },
    .{ .symbol = 47, .bits = 6, .baseline = 0 },
    .{ .symbol = 46, .bits = 6, .baseline = 0 },
};

const predefined_offset_fse = [32]FseEntry{
    .{ .symbol = 0, .bits = 5, .baseline = 0 },
    .{ .symbol = 6, .bits = 4, .baseline = 0 },
    .{ .symbol = 9, .bits = 5, .baseline = 0 },
    .{ .symbol = 15, .bits = 5, .baseline = 0 },
    .{ .symbol = 21, .bits = 5, .baseline = 0 },
    .{ .symbol = 3, .bits = 5, .baseline = 0 },
    .{ .symbol = 7, .bits = 4, .baseline = 0 },
    .{ .symbol = 12, .bits = 5, .baseline = 0 },
    .{ .symbol = 18, .bits = 5, .baseline = 0 },
    .{ .symbol = 23, .bits = 5, .baseline = 0 },
    .{ .symbol = 5, .bits = 5, .baseline = 0 },
    .{ .symbol = 8, .bits = 4, .baseline = 0 },
    .{ .symbol = 14, .bits = 5, .baseline = 0 },
    .{ .symbol = 20, .bits = 5, .baseline = 0 },
    .{ .symbol = 2, .bits = 5, .baseline = 0 },
    .{ .symbol = 7, .bits = 4, .baseline = 16 },
    .{ .symbol = 11, .bits = 5, .baseline = 0 },
    .{ .symbol = 17, .bits = 5, .baseline = 0 },
    .{ .symbol = 22, .bits = 5, .baseline = 0 },
    .{ .symbol = 4, .bits = 5, .baseline = 0 },
    .{ .symbol = 8, .bits = 4, .baseline = 16 },
    .{ .symbol = 13, .bits = 5, .baseline = 0 },
    .{ .symbol = 19, .bits = 5, .baseline = 0 },
    .{ .symbol = 1, .bits = 5, .baseline = 0 },
    .{ .symbol = 6, .bits = 4, .baseline = 16 },
    .{ .symbol = 10, .bits = 5, .baseline = 0 },
    .{ .symbol = 16, .bits = 5, .baseline = 0 },
    .{ .symbol = 28, .bits = 5, .baseline = 0 },
    .{ .symbol = 27, .bits = 5, .baseline = 0 },
    .{ .symbol = 26, .bits = 5, .baseline = 0 },
    .{ .symbol = 25, .bits = 5, .baseline = 0 },
    .{ .symbol = 24, .bits = 5, .baseline = 0 },
};

const low_bit_mask = [9]u8{
    0b00000000,
    0b00000001,
    0b00000011,
    0b00000111,
    0b00001111,
    0b00011111,
    0b00111111,
    0b01111111,
    0b11111111,
};

fn Bits(comptime T: type) type {
    return struct { T, u16 };
}

const ReverseBitReader = struct {
    bytes: []const u8,
    remaining: usize,
    bits: u8,
    count: u4,

    fn init(bytes: []const u8) error{MissingStartBit}!ReverseBitReader {
        var result: ReverseBitReader = .{
            .bytes = bytes,
            .remaining = bytes.len,
            .bits = 0,
            .count = 0,
        };
        if (bytes.len == 0) return result;
        for (0..8) |_| if (0 != (result.readBitsNoEof(u1, 1) catch unreachable)) return result;
        return error.MissingStartBit;
    }

    fn initBits(comptime T: type, out: anytype, num: u16) Bits(T) {
        const UT = @Int(.unsigned, @bitSizeOf(T));
        return .{ @bitCast(@as(UT, @intCast(out))), num };
    }

    fn readBitsNoEof(self: *ReverseBitReader, comptime T: type, num: u16) error{EndOfStream}!T {
        const b, const c = try self.readBitsTuple(T, num);
        if (c < num) return error.EndOfStream;
        return b;
    }

    fn readBits(self: *ReverseBitReader, comptime T: type, num: u16, out_bits: *u16) !T {
        const b, const c = try self.readBitsTuple(T, num);
        out_bits.* = c;
        return b;
    }

    fn readBitsTuple(self: *ReverseBitReader, comptime T: type, num: u16) !Bits(T) {
        const UT = @Int(.unsigned, @bitSizeOf(T));
        const U = if (@bitSizeOf(T) < 8) u8 else UT;

        if (num <= self.count) return initBits(T, self.removeBits(@intCast(num)), num);

        var out_count: u16 = self.count;
        var out: U = self.removeBits(self.count);

        const full_bytes_left = (num - out_count) / 8;
        for (0..full_bytes_left) |_| {
            const byte = takeByte(self) catch |err| switch (err) {
                error.EndOfStream => return initBits(T, out, out_count),
            };
            if (U == u8) out = 0 else out <<= 8;
            out |= byte;
            out_count += 8;
        }

        const bits_left = num - out_count;
        const keep = 8 - bits_left;
        if (bits_left == 0) return initBits(T, out, out_count);

        const final_byte = takeByte(self) catch |err| switch (err) {
            error.EndOfStream => return initBits(T, out, out_count),
        };

        out <<= @intCast(bits_left);
        out |= final_byte >> @intCast(keep);
        self.bits = final_byte & low_bit_mask[keep];
        self.count = @intCast(keep);
        return initBits(T, out, num);
    }

    fn takeByte(rbr: *ReverseBitReader) error{EndOfStream}!u8 {
        if (rbr.remaining == 0) return error.EndOfStream;
        rbr.remaining -= 1;
        return rbr.bytes[rbr.remaining];
    }

    fn isEmpty(self: *const ReverseBitReader) bool {
        return self.remaining == 0 and self.count == 0;
    }

    fn removeBits(self: *ReverseBitReader, num: u4) u8 {
        if (num == 8) {
            self.count = 0;
            return self.bits;
        }
        const keep = self.count - num;
        const bits = self.bits >> @intCast(keep);
        self.bits &= low_bit_mask[keep];
        self.count = keep;
        return bits;
    }
};

const BitReader = struct {
    bytes: []const u8,
    index: usize = 0,
    bits: u8 = 0,
    count: u4 = 0,

    fn initBits(comptime T: type, out: anytype, num: u16) Bits(T) {
        const UT = @Int(.unsigned, @bitSizeOf(T));
        return .{ @bitCast(@as(UT, @intCast(out))), num };
    }

    fn readBitsNoEof(self: *@This(), comptime T: type, num: u16) !T {
        const b, const c = try self.readBitsTuple(T, num);
        if (c < num) return error.EndOfStream;
        return b;
    }

    fn readBitsTuple(self: *@This(), comptime T: type, num: u16) !Bits(T) {
        const UT = @Int(.unsigned, @bitSizeOf(T));
        const U = if (@bitSizeOf(T) < 8) u8 else UT;

        if (num <= self.count) return initBits(T, self.removeBits(@intCast(num)), num);

        var out_count: u16 = self.count;
        var out: U = self.removeBits(self.count);

        const full_bytes_left = (num - out_count) / 8;
        for (0..full_bytes_left) |_| {
            const byte = takeByte(self) catch |err| switch (err) {
                error.EndOfStream => return initBits(T, out, out_count),
            };
            const pos = @as(U, byte) << @intCast(out_count);
            out |= pos;
            out_count += 8;
        }

        const bits_left = num - out_count;
        const keep = 8 - bits_left;
        if (bits_left == 0) return initBits(T, out, out_count);

        const final_byte = takeByte(self) catch |err| switch (err) {
            error.EndOfStream => return initBits(T, out, out_count),
        };

        const pos = @as(U, final_byte & low_bit_mask[bits_left]) << @intCast(out_count);
        out |= pos;
        self.bits = final_byte >> @intCast(bits_left);
        self.count = @intCast(keep);
        return initBits(T, out, num);
    }

    fn takeByte(br: *BitReader) error{EndOfStream}!u8 {
        if (br.bytes.len - br.index == 0) return error.EndOfStream;
        const result = br.bytes[br.index];
        br.index += 1;
        return result;
    }

    fn removeBits(self: *@This(), num: u4) u8 {
        if (num == 8) {
            self.count = 0;
            return self.bits;
        }
        const keep = self.count - num;
        const bits = self.bits & low_bit_mask[num];
        self.bits >>= @intCast(num);
        self.count = keep;
        return bits;
    }

    fn alignToByte(self: *@This()) void {
        self.bits = 0;
        self.count = 0;
    }
};

fn decodeFseTable(
    bit_reader: *BitReader,
    expected_symbol_count: usize,
    max_accuracy_log: u4,
    entries: []FseEntry,
) Error!usize {
    const accuracy_log_biased = try bit_reader.readBitsNoEof(u4, 4);
    if (accuracy_log_biased > max_accuracy_log -| 5) return error.MalformedAccuracyLog;
    const accuracy_log = accuracy_log_biased + 5;

    var values: [256]u16 = undefined;
    var value_count: usize = 0;

    const total_probability = @as(u16, 1) << accuracy_log;
    var accumulated_probability: u16 = 0;

    while (accumulated_probability < total_probability) {
        const max_bits = std.math.log2_int(u16, total_probability - accumulated_probability + 1) + 1;
        const small = try bit_reader.readBitsNoEof(u16, max_bits - 1);
        const cutoff = (@as(u16, 1) << max_bits) - 1 - (total_probability - accumulated_probability + 1);

        const value = if (small < cutoff)
            small
        else value: {
            const value_read = small + (try bit_reader.readBitsNoEof(u16, 1) << (max_bits - 1));
            break :value if (value_read < @as(u16, 1) << (max_bits - 1))
                value_read
            else
                value_read - cutoff;
        };

        accumulated_probability += if (value != 0) value - 1 else 1;
        values[value_count] = value;
        value_count += 1;

        if (value == 1) {
            while (true) {
                const repeat_flag = try bit_reader.readBitsNoEof(u2, 2);
                if (repeat_flag + value_count > 256) return error.MalformedFseTable;
                for (0..repeat_flag) |_| {
                    values[value_count] = 1;
                    value_count += 1;
                }
                if (repeat_flag < 3) break;
            }
        }
        if (value_count == 256) break;
    }
    bit_reader.alignToByte();

    if (value_count < 2) return error.MalformedFseTable;
    if (accumulated_probability != total_probability) return error.MalformedFseTable;
    if (value_count > expected_symbol_count) return error.MalformedFseTable;

    const table_size = total_probability;
    try buildFseTable(values[0..value_count], entries[0..table_size]);
    return table_size;
}

fn buildFseTable(values: []const u16, entries: []FseEntry) Error!void {
    const total_probability = @as(u16, @intCast(entries.len));
    const accuracy_log = std.math.log2_int(u16, total_probability);

    var less_than_one_count: usize = 0;
    for (values, 0..) |value, i| {
        if (value == 0) {
            entries[entries.len - 1 - less_than_one_count] = .{
                .symbol = @as(u8, @intCast(i)),
                .baseline = 0,
                .bits = accuracy_log,
            };
            less_than_one_count += 1;
        }
    }

    var position: usize = 0;
    var temp_states: [1 << 9]u16 = undefined;
    for (values, 0..) |value, symbol| {
        if (value == 0 or value == 1) continue;
        const probability = value - 1;

        const state_share_dividend = std.math.ceilPowerOfTwo(u16, probability) catch
            return error.MalformedFseTable;
        const share_size = @divExact(total_probability, state_share_dividend);
        const double_state_count = state_share_dividend - probability;
        const single_state_count = probability - double_state_count;
        const share_size_log = std.math.log2_int(u16, share_size);

        for (0..probability) |i| {
            temp_states[i] = @as(u16, @intCast(position));
            position += (entries.len >> 1) + (entries.len >> 3) + 3;
            position &= entries.len - 1;
            while (position >= entries.len - less_than_one_count) {
                position += (entries.len >> 1) + (entries.len >> 3) + 3;
                position &= entries.len - 1;
            }
        }
        std.mem.sort(u16, temp_states[0..probability], {}, std.sort.asc(u16));
        for (0..probability) |i| {
            entries[temp_states[i]] = if (i < double_state_count) FseEntry{
                .symbol = @as(u8, @intCast(symbol)),
                .bits = share_size_log + 1,
                .baseline = single_state_count * share_size + @as(u16, @intCast(i)) * 2 * share_size,
            } else FseEntry{
                .symbol = @as(u8, @intCast(symbol)),
                .bits = share_size_log,
                .baseline = (@as(u16, @intCast(i)) - double_state_count) * share_size,
            };
        }
    }
}

const HuffmanTree = struct {
    max_bit_count: u4,
    symbol_count_minus_one: u8,
    nodes: [256]PrefixedSymbol,

    const PrefixedSymbol = struct {
        symbol: u8,
        prefix: u16,
        weight: u4,
    };

    const Result = union(enum) {
        symbol: u8,
        index: usize,
    };

    fn query(self: *const HuffmanTree, index: usize, prefix: u16) error{HuffmanTreeIncomplete}!Result {
        var node = self.nodes[index];
        const weight = node.weight;
        var i: usize = index;
        while (node.weight == weight) {
            if (node.prefix == prefix) return .{ .symbol = node.symbol };
            if (i == 0) return error.HuffmanTreeIncomplete;
            i -= 1;
            node = self.nodes[i];
        }
        return .{ .index = i };
    }

    fn weightToBitCount(weight: u4, max_bit_count: u4) u4 {
        return if (weight == 0) 0 else ((max_bit_count + 1) - weight);
    }

    fn decode(in: *SliceReader, remaining: *usize) Error!HuffmanTree {
        if (remaining.* < 1) return error.EndOfStream;
        remaining.* -= 1;
        const header = try in.takeByte();
        if (header < 128) {
            return decodeFse(in, remaining, header);
        } else {
            return decodeDirect(in, remaining, header - 127);
        }
    }

    fn decodeDirect(in: *SliceReader, remaining: *usize, encoded_symbol_count: usize) Error!HuffmanTree {
        var weights: [256]u4 = undefined;
        const weights_byte_count = (encoded_symbol_count + 1) / 2;
        if (remaining.* < weights_byte_count) return error.EndOfStream;
        remaining.* -= weights_byte_count;
        for (0..weights_byte_count) |i| {
            const byte = try in.takeByte();
            weights[2 * i] = @as(u4, @intCast(byte >> 4));
            weights[2 * i + 1] = @as(u4, @intCast(byte & 0xF));
        }
        return build(&weights, encoded_symbol_count + 1);
    }

    fn decodeFse(in: *SliceReader, remaining: *usize, compressed_size: usize) Error!HuffmanTree {
        var weights: [256]u4 = undefined;
        if (remaining.* < compressed_size) return error.EndOfStream;
        remaining.* -= compressed_size;
        const compressed_buffer = try in.takeSlice(compressed_size);
        var bit_reader: BitReader = .{ .bytes = compressed_buffer };
        var entries: [1 << 6]FseEntry = undefined;
        const table_size = try decodeFseTable(&bit_reader, 256, 6, &entries);
        const accuracy_log = std.math.log2_int_ceil(usize, table_size);
        const remaining_buffer = bit_reader.bytes[bit_reader.index..];
        const symbol_count = try assignWeights(remaining_buffer, accuracy_log, &entries, &weights);
        return build(&weights, symbol_count);
    }

    fn assignWeights(
        huff_bits_buffer: []const u8,
        accuracy_log: u16,
        entries: *[1 << 6]FseEntry,
        weights: *[256]u4,
    ) Error!usize {
        var huff_bits = try ReverseBitReader.init(huff_bits_buffer);
        var i: usize = 0;
        var even_state: u32 = try huff_bits.readBitsNoEof(u32, accuracy_log);
        var odd_state: u32 = try huff_bits.readBitsNoEof(u32, accuracy_log);

        while (i < 254) {
            const even_data = entries[even_state];
            var read_bits: u16 = 0;
            const even_bits = huff_bits.readBits(u32, even_data.bits, &read_bits) catch unreachable;
            weights[i] = std.math.cast(u4, even_data.symbol) orelse return error.MalformedHuffmanTree;
            i += 1;
            if (read_bits < even_data.bits) {
                weights[i] = std.math.cast(u4, entries[odd_state].symbol) orelse return error.MalformedHuffmanTree;
                i += 1;
                break;
            }
            even_state = even_data.baseline + even_bits;

            read_bits = 0;
            const odd_data = entries[odd_state];
            const odd_bits = huff_bits.readBits(u32, odd_data.bits, &read_bits) catch unreachable;
            weights[i] = std.math.cast(u4, odd_data.symbol) orelse return error.MalformedHuffmanTree;
            i += 1;
            if (read_bits < odd_data.bits) {
                if (i == 255) return error.MalformedHuffmanTree;
                weights[i] = std.math.cast(u4, entries[even_state].symbol) orelse return error.MalformedHuffmanTree;
                i += 1;
                break;
            }
            odd_state = odd_data.baseline + odd_bits;
        } else return error.MalformedHuffmanTree;

        if (!huff_bits.isEmpty()) return error.MalformedHuffmanTree;
        return i + 1;
    }

    fn lessThanByWeight(weights: [256]u4, lhs: PrefixedSymbol, rhs: PrefixedSymbol) bool {
        return weights[lhs.symbol] < weights[rhs.symbol];
    }

    fn assignSymbols(weight_sorted_prefixed_symbols: []PrefixedSymbol, weights: [256]u4) usize {
        for (0..weight_sorted_prefixed_symbols.len) |i| {
            weight_sorted_prefixed_symbols[i] = .{
                .symbol = @as(u8, @intCast(i)),
                .weight = undefined,
                .prefix = undefined,
            };
        }

        std.mem.sort(PrefixedSymbol, weight_sorted_prefixed_symbols, weights, lessThanByWeight);

        var prefix: u16 = 0;
        var prefixed_symbol_count: usize = 0;
        var sorted_index: usize = 0;
        const symbol_count = weight_sorted_prefixed_symbols.len;
        while (sorted_index < symbol_count) {
            var symbol = weight_sorted_prefixed_symbols[sorted_index].symbol;
            const weight = weights[symbol];
            if (weight == 0) {
                sorted_index += 1;
                continue;
            }
            while (sorted_index < symbol_count) : ({
                sorted_index += 1;
                prefixed_symbol_count += 1;
                prefix += 1;
            }) {
                symbol = weight_sorted_prefixed_symbols[sorted_index].symbol;
                if (weights[symbol] != weight) {
                    prefix = ((prefix - 1) >> (weights[symbol] - weight)) + 1;
                    break;
                }
                weight_sorted_prefixed_symbols[prefixed_symbol_count].symbol = symbol;
                weight_sorted_prefixed_symbols[prefixed_symbol_count].prefix = prefix;
                weight_sorted_prefixed_symbols[prefixed_symbol_count].weight = weight;
            }
        }
        return prefixed_symbol_count;
    }

    fn build(weights: *[256]u4, symbol_count: usize) Error!HuffmanTree {
        var weight_power_sum_big: u32 = 0;
        for (weights[0 .. symbol_count - 1]) |value| {
            weight_power_sum_big += (@as(u16, 1) << value) >> 1;
        }
        if (weight_power_sum_big >= 1 << 11) return error.MalformedHuffmanTree;
        const weight_power_sum = @as(u16, @intCast(weight_power_sum_big));

        const max_number_of_bits = if (weight_power_sum == 0) 1 else std.math.log2_int(u16, weight_power_sum) + 1;
        const next_power_of_two = @as(u16, 1) << max_number_of_bits;
        weights[symbol_count - 1] = std.math.log2_int(u16, next_power_of_two - weight_power_sum) + 1;

        var weight_sorted_prefixed_symbols: [256]PrefixedSymbol = undefined;
        const prefixed_symbol_count = assignSymbols(weight_sorted_prefixed_symbols[0..symbol_count], weights.*);
        return .{
            .max_bit_count = max_number_of_bits,
            .symbol_count_minus_one = @as(u8, @intCast(prefixed_symbol_count - 1)),
            .nodes = weight_sorted_prefixed_symbols,
        };
    }
};

const LiteralsBlockType = enum(u2) { raw, rle, compressed, treeless };

const LiteralsHeader = struct {
    block_type: LiteralsBlockType,
    size_format: u2,
    regenerated_size: u20,
    compressed_size: ?u18,

    fn decode(in: *SliceReader, remaining: *usize) Error!LiteralsHeader {
        if (remaining.* < 1) return error.EndOfStream;
        remaining.* -= 1;
        const byte0 = try in.takeByte();
        const block_type: LiteralsBlockType = @enumFromInt(@as(u2, @intCast(byte0 & 0b11)));
        const size_format: u2 = @intCast((byte0 & 0b1100) >> 2);
        var regenerated_size: u20 = undefined;
        var compressed_size: ?u18 = null;
        switch (block_type) {
            .raw, .rle => switch (size_format) {
                0, 2 => regenerated_size = byte0 >> 3,
                1 => {
                    if (remaining.* < 1) return error.EndOfStream;
                    remaining.* -= 1;
                    regenerated_size = (byte0 >> 4) + (@as(u20, try in.takeByte()) << 4);
                },
                3 => {
                    if (remaining.* < 2) return error.EndOfStream;
                    remaining.* -= 2;
                    regenerated_size = (byte0 >> 4) +
                        (@as(u20, try in.takeByte()) << 4) +
                        (@as(u20, try in.takeByte()) << 12);
                },
            },
            .compressed, .treeless => {
                if (remaining.* < 2) return error.EndOfStream;
                remaining.* -= 2;
                const byte1 = try in.takeByte();
                const byte2 = try in.takeByte();
                switch (size_format) {
                    0, 1 => {
                        regenerated_size = (byte0 >> 4) + ((@as(u20, byte1) & 0b00111111) << 4);
                        compressed_size = ((byte1 & 0b11000000) >> 6) + (@as(u18, byte2) << 2);
                    },
                    2 => {
                        if (remaining.* < 1) return error.EndOfStream;
                        remaining.* -= 1;
                        const byte3 = try in.takeByte();
                        regenerated_size = (byte0 >> 4) + (@as(u20, byte1) << 4) + ((@as(u20, byte2) & 0b00000011) << 12);
                        compressed_size = ((byte2 & 0b11111100) >> 2) + (@as(u18, byte3) << 6);
                    },
                    3 => {
                        if (remaining.* < 2) return error.EndOfStream;
                        remaining.* -= 2;
                        const byte3 = try in.takeByte();
                        const byte4 = try in.takeByte();
                        regenerated_size = (byte0 >> 4) + (@as(u20, byte1) << 4) + ((@as(u20, byte2) & 0b00111111) << 12);
                        compressed_size = ((byte2 & 0b11000000) >> 6) + (@as(u18, byte3) << 2) + (@as(u18, byte4) << 10);
                    },
                }
            },
        }
        return .{
            .block_type = block_type,
            .size_format = size_format,
            .regenerated_size = regenerated_size,
            .compressed_size = compressed_size,
        };
    }
};

const LiteralsStreams = union(enum) {
    one: []const u8,
    four: [4][]const u8,

    fn decode(size_format: u2, stream_data: []const u8) Error!LiteralsStreams {
        if (size_format == 0) return .{ .one = stream_data };
        if (stream_data.len < 6) return error.MalformedLiteralsSection;

        const l1: usize = std.mem.readInt(u16, stream_data[0..2], .little);
        const l2: usize = std.mem.readInt(u16, stream_data[2..4], .little);
        const l3: usize = std.mem.readInt(u16, stream_data[4..6], .little);

        const s1 = 6;
        const s2 = s1 + l1;
        const s3 = s2 + l2;
        const s4 = s3 + l3;
        if (stream_data.len < s4) return error.MalformedLiteralsSection;

        return .{ .four = .{
            stream_data[s1..s2],
            stream_data[s2..s3],
            stream_data[s3..s4],
            stream_data[s4..],
        } };
    }
};

const LiteralsSection = struct {
    header: LiteralsHeader,
    huffman_tree: ?HuffmanTree,
    streams: LiteralsStreams,

    fn decode(in: *SliceReader, remaining: *usize, buffer: []u8) Error!LiteralsSection {
        const header = try LiteralsHeader.decode(in, remaining);
        switch (header.block_type) {
            .raw => {
                if (buffer.len < header.regenerated_size) return error.MalformedLiteralsSection;
                if (remaining.* < header.regenerated_size) return error.EndOfStream;
                remaining.* -= header.regenerated_size;
                try in.readSliceAll(buffer[0..header.regenerated_size]);
                return .{ .header = header, .huffman_tree = null, .streams = .{ .one = buffer[0..header.regenerated_size] } };
            },
            .rle => {
                if (remaining.* < 1) return error.EndOfStream;
                remaining.* -= 1;
                buffer[0] = try in.takeByte();
                return .{ .header = header, .huffman_tree = null, .streams = .{ .one = buffer[0..1] } };
            },
            .compressed, .treeless => {
                const before = remaining.*;
                const huffman_tree = if (header.block_type == .compressed)
                    try HuffmanTree.decode(in, remaining)
                else
                    null;
                const tree_size = before - remaining.*;
                const total_streams_size = std.math.sub(usize, header.compressed_size.?, tree_size) catch
                    return error.MalformedLiteralsSection;
                if (total_streams_size > buffer.len) return error.MalformedLiteralsSection;
                if (remaining.* < total_streams_size) return error.EndOfStream;
                remaining.* -= total_streams_size;
                try in.readSliceAll(buffer[0..total_streams_size]);
                const streams = try LiteralsStreams.decode(header.size_format, buffer[0..total_streams_size]);
                return .{ .header = header, .huffman_tree = huffman_tree, .streams = streams };
            },
        }
    }
};

const SeqMode = enum(u2) { predefined, rle, fse, repeat };

const SequencesHeader = struct {
    sequence_count: u24,
    match_lengths: SeqMode,
    offsets: SeqMode,
    literal_lengths: SeqMode,

    fn decode(in: *SliceReader, remaining: *usize) Error!SequencesHeader {
        if (remaining.* < 1) return error.EndOfStream;
        remaining.* -= 1;
        const byte0 = try in.takeByte();
        var sequence_count: u24 = undefined;
        if (byte0 == 0) {
            return .{
                .sequence_count = 0,
                .offsets = undefined,
                .match_lengths = undefined,
                .literal_lengths = undefined,
            };
        } else if (byte0 < 128) {
            if (remaining.* < 1) return error.EndOfStream;
            remaining.* -= 1;
            sequence_count = byte0;
        } else if (byte0 < 255) {
            if (remaining.* < 2) return error.EndOfStream;
            remaining.* -= 2;
            sequence_count = (@as(u24, byte0 - 128) << 8) + try in.takeByte();
        } else {
            if (remaining.* < 3) return error.EndOfStream;
            remaining.* -= 3;
            const lo = try in.takeByte();
            const hi = try in.takeByte();
            sequence_count = @as(u24, lo) + (@as(u24, hi) << 8) + 0x7F00;
        }

        const compression_modes = try in.takeByte();
        if (compression_modes & 0b11 != 0) return error.ReservedBitSet;
        return .{
            .sequence_count = sequence_count,
            .match_lengths = @enumFromInt(@as(u2, @intCast((compression_modes & 0b00001100) >> 2))),
            .offsets = @enumFromInt(@as(u2, @intCast((compression_modes & 0b00110000) >> 4))),
            .literal_lengths = @enumFromInt(@as(u2, @intCast((compression_modes & 0b11000000) >> 6))),
        };
    }
};

const TableKind = union(enum) {
    predefined_literal,
    predefined_match,
    predefined_offset,
    dynamic: usize, // length inside Decode.*_fse_buffer
    rle: u8,
};

const Decode = struct {
    repeat_offsets: [3]u32,

    offset_state: u8,
    offset_table: TableKind,
    offset_accuracy_log: u8,

    match_state: u9,
    match_table: TableKind,
    match_accuracy_log: u8,

    literal_state: u9,
    literal_table: TableKind,
    literal_accuracy_log: u8,

    literal_fse_buffer: [table_size_max.literal]FseEntry,
    match_fse_buffer: [table_size_max.match]FseEntry,
    offset_fse_buffer: [table_size_max.offset]FseEntry,

    fse_tables_undefined: bool,

    literal_stream_reader: ReverseBitReader,
    literal_stream_index: usize,
    literal_streams: LiteralsStreams,
    literal_header: LiteralsHeader,
    huffman_tree: ?HuffmanTree,
    literal_written_count: usize,

    fn init() Decode {
        return .{
            .repeat_offsets = .{ 1, 4, 8 },
            .offset_state = 0,
            .offset_table = .predefined_offset,
            .offset_accuracy_log = 0,
            .match_state = 0,
            .match_table = .predefined_match,
            .match_accuracy_log = 0,
            .literal_state = 0,
            .literal_table = .predefined_literal,
            .literal_accuracy_log = 0,
            .literal_fse_buffer = undefined,
            .match_fse_buffer = undefined,
            .offset_fse_buffer = undefined,
            .fse_tables_undefined = true,
            .literal_stream_reader = undefined,
            .literal_stream_index = 0,
            .literal_streams = undefined,
            .literal_header = undefined,
            .huffman_tree = null,
            .literal_written_count = 0,
        };
    }

    const WhichFse = enum { offset, match, literal };

    fn tableEntry(self: *const Decode, comptime choice: WhichFse) FseEntry {
        const kind = switch (choice) {
            .offset => self.offset_table,
            .match => self.match_table,
            .literal => self.literal_table,
        };
        const idx: usize = switch (choice) {
            .offset => self.offset_state,
            .match => self.match_state,
            .literal => self.literal_state,
        };
        return switch (kind) {
            .predefined_literal => predefined_literal_fse[idx],
            .predefined_match => predefined_match_fse[idx],
            .predefined_offset => predefined_offset_fse[idx],
            .dynamic => switch (choice) {
                .offset => self.offset_fse_buffer[idx],
                .match => self.match_fse_buffer[idx],
                .literal => self.literal_fse_buffer[idx],
            },
            .rle => unreachable,
        };
    }

    fn getCode(self: *const Decode, comptime choice: WhichFse) u32 {
        const kind = switch (choice) {
            .offset => self.offset_table,
            .match => self.match_table,
            .literal => self.literal_table,
        };
        return switch (kind) {
            .rle => |v| v,
            else => self.tableEntry(choice).symbol,
        };
    }

    fn updateState(self: *Decode, comptime choice: WhichFse, bit_reader: *ReverseBitReader) Error!void {
        const kind = switch (choice) {
            .offset => self.offset_table,
            .match => self.match_table,
            .literal => self.literal_table,
        };
        if (kind == .rle) return;
        const data = self.tableEntry(choice);
        const StateT = if (choice == .offset) u8 else u9;
        const bits_summand = try bit_reader.readBitsNoEof(StateT, data.bits);
        const next_state = std.math.cast(StateT, data.baseline + bits_summand) orelse
            return error.MalformedFseBits;
        switch (choice) {
            .offset => self.offset_state = next_state,
            .match => self.match_state = next_state,
            .literal => self.literal_state = next_state,
        }
    }

    fn updateFseTable(
        self: *Decode,
        in: *SliceReader,
        remaining: *usize,
        comptime choice: WhichFse,
        mode: SeqMode,
    ) Error!void {
        switch (mode) {
            .predefined => switch (choice) {
                .literal => {
                    self.literal_accuracy_log = default_accuracy_log.literal;
                    self.literal_table = .predefined_literal;
                },
                .match => {
                    self.match_accuracy_log = default_accuracy_log.match;
                    self.match_table = .predefined_match;
                },
                .offset => {
                    self.offset_accuracy_log = default_accuracy_log.offset;
                    self.offset_table = .predefined_offset;
                },
            },
            .rle => {
                if (remaining.* < 1) return error.EndOfStream;
                remaining.* -= 1;
                const b = try in.takeByte();
                switch (choice) {
                    .literal => {
                        self.literal_accuracy_log = 0;
                        self.literal_table = .{ .rle = b };
                    },
                    .match => {
                        self.match_accuracy_log = 0;
                        self.match_table = .{ .rle = b };
                    },
                    .offset => {
                        self.offset_accuracy_log = 0;
                        self.offset_table = .{ .rle = b };
                    },
                }
            },
            .fse => {
                const peek_len = @min(remaining.*, 2048);
                const limited_buffer = try in.peekSlice(peek_len);
                var bit_reader: BitReader = .{ .bytes = limited_buffer };
                switch (choice) {
                    .literal => {
                        const sz = try decodeFseTable(&bit_reader, table_symbol_count_max.literal, table_accuracy_log_max.literal, &self.literal_fse_buffer);
                        self.literal_table = .{ .dynamic = sz };
                        self.literal_accuracy_log = std.math.log2_int_ceil(usize, sz);
                    },
                    .match => {
                        const sz = try decodeFseTable(&bit_reader, table_symbol_count_max.match, table_accuracy_log_max.match, &self.match_fse_buffer);
                        self.match_table = .{ .dynamic = sz };
                        self.match_accuracy_log = std.math.log2_int_ceil(usize, sz);
                    },
                    .offset => {
                        const sz = try decodeFseTable(&bit_reader, table_symbol_count_max.offset, table_accuracy_log_max.offset, &self.offset_fse_buffer);
                        self.offset_table = .{ .dynamic = sz };
                        self.offset_accuracy_log = std.math.log2_int_ceil(usize, sz);
                    },
                }
                in.toss(bit_reader.index);
                remaining.* -= bit_reader.index;
            },
            .repeat => if (self.fse_tables_undefined) return error.RepeatModeFirst,
        }
    }

    fn prepare(
        self: *Decode,
        in: *SliceReader,
        remaining: *usize,
        literals: LiteralsSection,
        sequences_header: SequencesHeader,
    ) Error!void {
        self.literal_written_count = 0;
        self.literal_header = literals.header;
        self.literal_streams = literals.streams;

        if (literals.huffman_tree) |tree| {
            self.huffman_tree = tree;
        } else if (literals.header.block_type == .treeless and self.huffman_tree == null) {
            return error.TreelessLiteralsFirst;
        }

        switch (literals.header.block_type) {
            .raw, .rle => {},
            .compressed, .treeless => {
                self.literal_stream_index = 0;
                switch (literals.streams) {
                    .one => |slice| self.literal_stream_reader = try ReverseBitReader.init(slice),
                    .four => |streams| self.literal_stream_reader = try ReverseBitReader.init(streams[0]),
                }
            },
        }

        if (sequences_header.sequence_count > 0) {
            try self.updateFseTable(in, remaining, .literal, sequences_header.literal_lengths);
            try self.updateFseTable(in, remaining, .offset, sequences_header.offsets);
            try self.updateFseTable(in, remaining, .match, sequences_header.match_lengths);
            self.fse_tables_undefined = false;
        }
    }

    fn readInitialFseState(self: *Decode, bit_reader: *ReverseBitReader) Error!void {
        self.literal_state = try bit_reader.readBitsNoEof(u9, self.literal_accuracy_log);
        self.offset_state = try bit_reader.readBitsNoEof(u8, self.offset_accuracy_log);
        self.match_state = try bit_reader.readBitsNoEof(u9, self.match_accuracy_log);
    }

    fn updateRepeatOffset(self: *Decode, offset: u32) void {
        self.repeat_offsets[2] = self.repeat_offsets[1];
        self.repeat_offsets[1] = self.repeat_offsets[0];
        self.repeat_offsets[0] = offset;
    }

    fn useRepeatOffset(self: *Decode, index: usize) u32 {
        if (index == 1) {
            std.mem.swap(u32, &self.repeat_offsets[0], &self.repeat_offsets[1]);
        } else if (index == 2) {
            std.mem.swap(u32, &self.repeat_offsets[0], &self.repeat_offsets[2]);
            std.mem.swap(u32, &self.repeat_offsets[1], &self.repeat_offsets[2]);
        }
        return self.repeat_offsets[0];
    }

    const Sequence = struct { literal_length: u32, match_length: u32, offset: u32 };

    fn nextSequence(self: *Decode, bit_reader: *ReverseBitReader) Error!Sequence {
        const raw_code = self.getCode(.offset);
        const offset_code = std.math.cast(u5, raw_code) orelse return error.InvalidBitStream;
        const offset_value = (@as(u32, 1) << offset_code) + try bit_reader.readBitsNoEof(u32, offset_code);

        const match_code = self.getCode(.match);
        if (match_code >= match_length_code_table.len) return error.InvalidBitStream;
        const match = match_length_code_table[match_code];
        const match_length = match[0] + try bit_reader.readBitsNoEof(u32, match[1]);

        const literal_code = self.getCode(.literal);
        if (literal_code >= literals_length_code_table.len) return error.InvalidBitStream;
        const literal = literals_length_code_table[literal_code];
        const literal_length = literal[0] + try bit_reader.readBitsNoEof(u32, literal[1]);

        const offset = if (offset_value > 3) offset: {
            const off = offset_value - 3;
            self.updateRepeatOffset(off);
            break :offset off;
        } else offset: {
            if (literal_length == 0) {
                if (offset_value == 3) {
                    const off = self.repeat_offsets[0] - 1;
                    self.updateRepeatOffset(off);
                    break :offset off;
                }
                break :offset self.useRepeatOffset(offset_value);
            }
            break :offset self.useRepeatOffset(offset_value - 1);
        };

        if (offset == 0) return error.InvalidBitStream;
        return .{ .literal_length = literal_length, .match_length = match_length, .offset = offset };
    }

    fn readLiteralsBits(self: *Decode, bit_count_to_read: u16) Error!u16 {
        return self.literal_stream_reader.readBitsNoEof(u16, bit_count_to_read) catch {
            if (self.literal_streams == .four and self.literal_stream_index < 3) {
                self.literal_stream_index += 1;
                self.literal_stream_reader = try ReverseBitReader.init(self.literal_streams.four[self.literal_stream_index]);
                return self.literal_stream_reader.readBitsNoEof(u16, bit_count_to_read) catch
                    return error.UnexpectedEndOfLiteralStream;
            }
            return error.UnexpectedEndOfLiteralStream;
        };
    }

    fn isLiteralStreamEmpty(self: *const Decode) bool {
        return switch (self.literal_streams) {
            .one => self.literal_stream_reader.isEmpty(),
            .four => self.literal_stream_index == 3 and self.literal_stream_reader.isEmpty(),
        };
    }

    fn decodeLiteralsInto(self: *Decode, dst: []u8, len: usize) Error!void {
        if (dst.len < len) return error.MalformedSequence;
        switch (self.literal_header.block_type) {
            .raw => {
                @memcpy(dst[0..len], self.literal_streams.one[self.literal_written_count..][0..len]);
            },
            .rle => {
                @memset(dst[0..len], self.literal_streams.one[0]);
            },
            .compressed, .treeless => {
                const huffman_tree = &(self.huffman_tree orelse return error.MalformedHuffmanTree);
                const max_bit_count = huffman_tree.max_bit_count;
                const starting_bit_count = HuffmanTree.weightToBitCount(
                    huffman_tree.nodes[huffman_tree.symbol_count_minus_one].weight,
                    max_bit_count,
                );
                var bits_read: u4 = 0;
                var huffman_tree_index: usize = huffman_tree.symbol_count_minus_one;
                var bit_count_to_read: u4 = starting_bit_count;
                for (dst[0..len]) |*out| {
                    var prefix: u16 = 0;
                    while (true) {
                        const new_bits = try self.readLiteralsBits(bit_count_to_read);
                        prefix <<= bit_count_to_read;
                        prefix |= new_bits;
                        bits_read += bit_count_to_read;
                        const result = try huffman_tree.query(huffman_tree_index, prefix);
                        switch (result) {
                            .symbol => |sym| {
                                out.* = sym;
                                bit_count_to_read = starting_bit_count;
                                bits_read = 0;
                                huffman_tree_index = huffman_tree.symbol_count_minus_one;
                                break;
                            },
                            .index => |index| {
                                huffman_tree_index = index;
                                const bit_count = HuffmanTree.weightToBitCount(
                                    huffman_tree.nodes[index].weight,
                                    max_bit_count,
                                );
                                bit_count_to_read = bit_count - bits_read;
                            },
                        }
                    }
                }
            },
        }
    }

    fn decodeSequence(self: *Decode, dest: []u8, write_pos: usize, bit_reader: *ReverseBitReader) Error!usize {
        const sequence = try self.nextSequence(bit_reader);
        const literal_length: usize = sequence.literal_length;
        const match_length: usize = sequence.match_length;
        const sequence_length = literal_length + match_length;

        if (sequence_length > dest[write_pos..].len) return error.MalformedSequence;
        const copy_start = std.math.sub(usize, write_pos + sequence.literal_length, sequence.offset) catch
            return error.MalformedSequence;

        if (self.literal_written_count + literal_length > self.literal_header.regenerated_size)
            return error.MalformedLiteralsLength;

        try self.decodeLiteralsInto(dest[write_pos..], literal_length);
        self.literal_written_count += literal_length;

        for (dest[write_pos + literal_length ..][0..match_length], dest[copy_start..][0..match_length]) |*d, s| {
            d.* = s;
        }
        return sequence_length;
    }
};

pub fn decompressZstd(alloc_ctx: anytype, compressed: []const u8) Error![]u8 {
    var in: SliceReader = .{ .data = compressed };
    var out: OutBuf(@TypeOf(alloc_ctx)) = .{ .alloc_ctx = alloc_ctx };
    errdefer out.deinit();

    var literals_buffer: [block_size_max]u8 = undefined;
    var sequence_buffer: [block_size_max]u8 = undefined;

    while (in.remainingLen() > 0) {
        if (in.remainingLen() < 4) return error.BadMagic;
        const magic = try in.takeIntLe(u32);
        if (magic >= 0x184D2A50 and magic <= 0x184D2A5F) {
            const skip_size = try in.takeIntLe(u32);
            _ = try in.takeSlice(skip_size);
            continue;
        }
        if (magic != 0xFD2FB528) return error.BadMagic;

        const desc_byte = try in.takeByte();
        const dict_id_flag: u2 = @intCast(desc_byte & 0b11);
        const has_checksum = (desc_byte & 0b100) != 0;
        const reserved = (desc_byte & 0b1000) != 0;
        const single_segment = (desc_byte & 0b100000) != 0;
        const content_size_flag: u2 = @intCast((desc_byte >> 6) & 0b11);
        if (reserved) return error.ReservedBitSet;
        if (dict_id_flag != 0) return error.DictionaryIdFlagUnsupported;

        const window_desc: ?u8 = if (single_segment) null else try in.takeByte();
        const content_size: ?usize = if (single_segment or content_size_flag > 0) cs: {
            const field_size = @as(usize, 1) << content_size_flag;
            const raw_sz = try in.takeVarIntLe(u64, field_size);
            const sz64 = if (field_size == 2) raw_sz + 256 else raw_sz;
            break :cs std.math.cast(usize, sz64) orelse return error.ContentOversize;
        } else null;

        const window_size_raw: u64 = if (window_desc) |wd| wd_blk: {
            const exponent = (wd & 0b11111000) >> 3;
            const mantissa = wd & 0b00000111;
            const window_log = 10 + exponent;
            const window_base = @as(u64, 1) << @as(u6, @intCast(window_log));
            break :wd_blk window_base + (window_base / 8) * mantissa;
        } else (content_size orelse return error.WindowSizeUnknown);

        if (window_size_raw > default_window_len) return error.WindowOversize;
        const window_size: usize = std.math.cast(usize, window_size_raw) orelse return error.WindowOversize;
        const frame_block_size_max = @min(block_size_max, window_size);

        if (content_size) |cs| {
            if (out.buf.len == 0) {
                try out.ensureExact(cs);
            } else {
                try out.ensureExtra(cs);
            }
        }

        var decode = Decode.init();
        var frame_decompressed: usize = 0;

        while (true) {
            const b0 = try in.takeByte();
            const b1 = try in.takeByte();
            const b2 = try in.takeByte();
            const hdr_u24: u24 = @as(u24, b0) | (@as(u24, b1) << 8) | (@as(u24, b2) << 16);
            const last = (hdr_u24 & 1) != 0;
            const block_type: u2 = @intCast((hdr_u24 >> 1) & 0b11);
            const block_size: usize = @intCast(hdr_u24 >> 3);

            if (frame_block_size_max < block_size and block_type != 1 and block_type != 2) {
                return error.BlockOversize;
            }

            var bytes_written: usize = 0;
            switch (block_type) {
                0 => {
                    if (frame_block_size_max < block_size) return error.BlockOversize;
                    const raw_slice = try in.takeSlice(block_size);
                    try out.writeAll(raw_slice);
                    bytes_written = block_size;
                },
                1 => {
                    const byte = try in.takeByte();
                    try out.splatByteAll(byte, block_size);
                    bytes_written = block_size;
                },
                2 => {
                    if (frame_block_size_max < block_size) return error.BlockOversize;
                    var remaining: usize = block_size;
                    const literals = try LiteralsSection.decode(&in, &remaining, &literals_buffer);
                    const seq_hdr = try SequencesHeader.decode(&in, &remaining);
                    try decode.prepare(&in, &remaining, literals, seq_hdr);

                    if (sequence_buffer.len < remaining) return error.MalformedCompressedBlock;
                    const seq_slice = sequence_buffer[0..remaining];
                    try in.readSliceAll(seq_slice);
                    var bit_stream = try ReverseBitReader.init(seq_slice);

                    if (seq_hdr.sequence_count > 0) {
                        try decode.readInitialFseState(&bit_stream);
                        const seq_extra = if (content_size) |cs|
                            @min(frame_block_size_max, std.math.sub(usize, cs, frame_decompressed) catch return error.MalformedFrame)
                        else
                            frame_block_size_max;
                        try out.ensureExtra(seq_extra);
                        const write_base = out.pos;
                        for (0..seq_hdr.sequence_count - 1) |_| {
                            bytes_written += try decode.decodeSequence(out.buf, write_base + bytes_written, &bit_stream);
                            try decode.updateState(.literal, &bit_stream);
                            try decode.updateState(.match, &bit_stream);
                            try decode.updateState(.offset, &bit_stream);
                        }
                        bytes_written += try decode.decodeSequence(out.buf, write_base + bytes_written, &bit_stream);
                        if (bytes_written > frame_block_size_max) return error.MalformedSequence;
                        out.pos += bytes_written;
                    }

                    if (!bit_stream.isEmpty()) return error.MalformedCompressedBlock;

                    if (decode.literal_written_count < literals.header.regenerated_size) {
                        const len = literals.header.regenerated_size - decode.literal_written_count;
                        const dst = try out.writableSlice(len);
                        try decode.decodeLiteralsInto(dst, len);
                        decode.literal_written_count += len;
                        bytes_written += len;
                    }

                    switch (decode.literal_header.block_type) {
                        .treeless, .compressed => if (!decode.isLiteralStreamEmpty()) return error.MalformedCompressedBlock,
                        .raw, .rle => {},
                    }

                    if (bytes_written > frame_block_size_max) return error.BlockOversize;
                },
                3 => return error.ReservedBlock,
            }

            frame_decompressed += bytes_written;
            if (last) {
                if (has_checksum) _ = try in.takeIntLe(u32);
                if (content_size) |cs| {
                    if (cs != frame_decompressed) return error.MalformedFrame;
                }
                break;
            } else if (content_size) |cs| {
                if (frame_decompressed > cs) return error.MalformedFrame;
            }
        }
    }

    return try out.toOwnedSlice();
}

const TestAlloc = struct {
    a: std.mem.Allocator,
    pub fn alloc(self: @This(), len: usize) ?[]u8 {
        return self.a.alloc(u8, len) catch null;
    }
    pub fn realloc(self: @This(), buf: []u8, new_len: usize) ?[]u8 {
        return self.a.realloc(buf, new_len) catch null;
    }
    pub fn free(self: @This(), buf: []u8) void {
        self.a.free(buf);
    }
};

test "zstd decompress round-trip" {
    const t_alloc = TestAlloc{ .a = std.testing.allocator };
    try std.testing.expectError(error.EndOfStream, decompressZstd(t_alloc, &[_]u8{ 0x28, 0xb5, 0x2f, 0xfd }));
    try std.testing.expectError(error.BadMagic, decompressZstd(t_alloc, &[_]u8{ 0x00, 0x01 }));
    const zstd_hello = [_]u8{
        0x28, 0xb5, 0x2f, 0xfd,
        0x20, 0x05,
        0x29, 0x00, 0x00,
        'h', 'e', 'l', 'l', 'o',
    };
    const out = try decompressZstd(t_alloc, &zstd_hello);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("hello", out);
}

test "zstd exact content_size single allocation" {
    const CountingAlloc = struct {
        a: std.mem.Allocator,
        alloc_calls: *usize,
        last_len: *usize,
        pub fn alloc(self: @This(), len: usize) ?[]u8 {
            self.alloc_calls.* += 1;
            self.last_len.* = len;
            return self.a.alloc(u8, len) catch null;
        }
        pub fn realloc(self: @This(), buf: []u8, new_len: usize) ?[]u8 {
            self.alloc_calls.* += 1;
            self.last_len.* = new_len;
            return self.a.realloc(buf, new_len) catch null;
        }
        pub fn free(self: @This(), buf: []u8) void {
            self.a.free(buf);
        }
    };
    var calls: usize = 0;
    var last_len: usize = 0;
    const c_alloc = CountingAlloc{
        .a = std.testing.allocator,
        .alloc_calls = &calls,
        .last_len = &last_len,
    };
    const zstd_hello = [_]u8{
        0x28, 0xb5, 0x2f, 0xfd,
        0x20, 0x05,
        0x29, 0x00, 0x00,
        'h', 'e', 'l', 'l', 'o',
    };
    const out = try decompressZstd(c_alloc, &zstd_hello);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("hello", out);
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expectEqual(@as(usize, 5), last_len);
}
