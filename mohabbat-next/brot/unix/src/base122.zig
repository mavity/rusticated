const std = @import("std");

pub const DecodeError = error{
    TruncatedUtf8,
    InvalidUtf8,
    InvalidCodePoint,
    TrailingDataAfterSentinel,
};

const forbidden = [3]u7{ 0x00, 0x0D, 0x3C };

pub fn decodeInPlace(buf: []u8) DecodeError!usize {
    var in_idx: usize = 0;
    var out_idx: usize = 0;
    var acc: u16 = 0;
    var bits: u4 = 0;

    while (in_idx < buf.len) {
        const b0 = buf[in_idx];
        if (b0 < 0x80) {
            in_idx += 1;
            acc = (acc << 7) | @as(u16, b0);
            bits += 7;
            if (bits >= 8) {
                bits -= 8;
                buf[out_idx] = @truncate(acc >> bits);
                out_idx += 1;
                acc &= (@as(u16, 1) << bits) - 1;
            }
        } else {
            if (in_idx + 1 >= buf.len) return DecodeError.TruncatedUtf8;
            const b1 = buf[in_idx + 1];
            if ((b0 & 0xE0) != 0xC0 or (b1 & 0xC0) != 0x80) return DecodeError.InvalidUtf8;
            const cp: u16 = (@as(u16, b0 & 0x1F) << 6) | @as(u16, b1 & 0x3F);
            if (cp < 0x100 or cp >= 0x300) return DecodeError.InvalidCodePoint;
            in_idx += 2;

            const val = cp - 0x100;
            const k: u2 = @intCast(val >> 7);
            const lo: u7 = @intCast(val & 0x7F);

            if (k < 3) {
                const f = forbidden[k];
                acc = (acc << 7) | @as(u16, f);
                bits += 7;
                if (bits >= 8) {
                    bits -= 8;
                    buf[out_idx] = @truncate(acc >> bits);
                    out_idx += 1;
                    acc &= (@as(u16, 1) << bits) - 1;
                }

                acc = (acc << 7) | @as(u16, lo);
                bits += 7;
                if (bits >= 8) {
                    bits -= 8;
                    buf[out_idx] = @truncate(acc >> bits);
                    out_idx += 1;
                    acc &= (@as(u16, 1) << bits) - 1;
                }
            } else {
                if (in_idx != buf.len) return DecodeError.TrailingDataAfterSentinel;
                acc = (acc << 7) | @as(u16, lo);
                bits += 7;
                if (bits >= 8) {
                    bits -= 8;
                    buf[out_idx] = @truncate(acc >> bits);
                    out_idx += 1;
                    acc &= (@as(u16, 1) << bits) - 1;
                }
            }
        }
    }

    return out_idx;
}

test "base122h empty" {
    var buf = [_]u8{};
    try std.testing.expectEqual(@as(usize, 0), try decodeInPlace(&buf));
}

test "base122h plain ascii and forbidden escapes" {
    // Input raw bytes: [0x00, 0x0D, 0x3C, 0xFF]
    // Bits: 00000000 00001101 00111100 11111111
    // 7-bit chunks:
    //   0: 0000000 (0x00, k=0), 1: 0000011 (0x03) -> cp = 0x100 + 0x03 = 0x103 -> 0xC4 0x83
    //   2: 0100111 (0x27) -> 0x27
    //   3: 1001111 (0x4F) -> 0x4F
    //   4: 1111000 (0x78) -> 0x78
    var buf = [_]u8{ 0xC4, 0x83, 0x27, 0x4F, 0x78 };
    const n = try decodeInPlace(&buf);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x0D, 0x3C, 0xFF }, buf[0..n]);
}

test "base122h final forbidden chunk sentinel k=3" {
    // Input raw bytes: [0x00]
    // 7-bit chunks:
    //   0: 0000000 (0x00, k=0), 1: 0000000 (0x00) -> cp = 0x100 + 0 = 0x100 -> 0xC4 0x80
    var buf1 = [_]u8{ 0xC4, 0x80 };
    const n1 = try decodeInPlace(&buf1);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x00}, buf1[0..n1]);

    // Input raw bytes: [0xFF, 0x3C] -> 16 bits: 1111111 1001111 00(00000) -> 0x7F, 0x4F, 0x00(final!)
    // final chunk is 0x00 with k=3 -> cp = 0x280 -> 0xCA 0x80
    var buf2 = [_]u8{ 0x7F, 0x4F, 0xCA, 0x80 };
    const n2 = try decodeInPlace(&buf2);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xFF, 0x3C }, buf2[0..n2]);
}
