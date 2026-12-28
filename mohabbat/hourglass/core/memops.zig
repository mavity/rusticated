//! Freestanding `memcpy`, `memset`, `memmove`, and `memcmp` exports for
//! `x86_64-freestanding` and `aarch64-freestanding` slices.

const builtin = @import("builtin");

pub fn register() void {
    if (!builtin.is_test and builtin.os.tag == .freestanding and builtin.cpu.arch != .wasm32) {
        @export(&hgMemcpy, .{ .name = "memcpy", .linkage = .strong });
        @export(&hgMemset, .{ .name = "memset", .linkage = .strong });
        @export(&hgMemmove, .{ .name = "memmove", .linkage = .strong });
        @export(&hgMemcmp, .{ .name = "memcmp", .linkage = .strong });
    }
}

fn hgMemcpy(noalias dst: [*]u8, noalias src: [*]const u8, len: usize) callconv(.c) [*]u8 {
    var i: usize = 0;
    while (i + 8 <= len) : (i += 8) {
        const v = @as(*align(1) const volatile u64, @ptrCast(src + i)).*;
        @as(*align(1) volatile u64, @ptrCast(dst + i)).* = v;
    }
    while (i < len) : (i += 1) {
        @as(*volatile u8, @ptrCast(dst + i)).* = @as(*const volatile u8, @ptrCast(src + i)).*;
    }
    return dst;
}

fn hgMemset(dst: [*]u8, val: c_int, len: usize) callconv(.c) [*]u8 {
    const b: u8 = @truncate(@as(c_uint, @bitCast(val)));
    const word: u64 = @as(u64, b) * 0x0101_0101_0101_0101;
    var i: usize = 0;
    while (i + 8 <= len) : (i += 8) {
        @as(*align(1) volatile u64, @ptrCast(dst + i)).* = word;
    }
    while (i < len) : (i += 1) {
        @as(*volatile u8, @ptrCast(dst + i)).* = b;
    }
    return dst;
}

fn hgMemmove(dst: [*]u8, src: [*]const u8, len: usize) callconv(.c) [*]u8 {
    const d_addr = @intFromPtr(dst);
    const s_addr = @intFromPtr(src);
    if (d_addr == s_addr or len == 0) return dst;
    if (d_addr < s_addr) {
        return hgMemcpy(dst, src, len);
    } else {
        var i: usize = len;
        while (i >= 8) {
            i -= 8;
            const v = @as(*align(1) const volatile u64, @ptrCast(src + i)).*;
            @as(*align(1) volatile u64, @ptrCast(dst + i)).* = v;
        }
        while (i > 0) {
            i -= 1;
            @as(*volatile u8, @ptrCast(dst + i)).* = @as(*const volatile u8, @ptrCast(src + i)).*;
        }
    }
    return dst;
}

fn hgMemcmp(a: [*]const u8, b: [*]const u8, len: usize) callconv(.c) c_int {
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const av = @as(*const volatile u8, @ptrCast(a + i)).*;
        const bv = @as(*const volatile u8, @ptrCast(b + i)).*;
        if (av != bv) {
            return @as(c_int, av) - @as(c_int, bv);
        }
    }
    return 0;
}
