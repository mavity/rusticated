//! Lean self-hosted relocation-free AMD64 (`x86_64`) instruction encoder over
//! `CodeBuf`. Pins `r15` to `*VmCtx` and follows Win64 `pal_cc` conventions.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const codebuf = @import("codebuf.zig");

pub const Reg = enum(u4) {
    rax = 0,
    rcx = 1,
    rdx = 2,
    rbx = 3,
    rsp = 4,
    rbp = 5,
    rsi = 6,
    rdi = 7,
    r8 = 8,
    r9 = 9,
    r10 = 10,
    r11 = 11,
    r12 = 12,
    r13 = 13,
    r14 = 14,
    r15_vmctx = 15,

    pub inline fn low3(self: Reg) u8 {
        return @intFromEnum(self) & 7;
    }

    pub inline fn ext(self: Reg) u8 {
        return (@intFromEnum(self) >> 3) & 1;
    }
};

inline fn rex(w: u1, r: Reg, b: Reg) u8 {
    return 0x40 | (@as(u8, w) << 3) | (r.ext() << 2) | b.ext();
}

inline fn modrm(mod: u2, reg_field: u3, rm_field: u3) u8 {
    return (@as(u8, mod) << 6) | (@as(u8, reg_field) << 3) | @as(u8, rm_field);
}

/// `mov dst, src` (64-bit)
pub fn emitMov64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, src, dst)) and
        buf.emitU8(arena, 0x89) and
        buf.emitU8(arena, modrm(0b11, @truncate(src.low3()), @truncate(dst.low3())));
}

/// `add dst, src` (64-bit)
pub fn emitAdd64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, src, dst)) and
        buf.emitU8(arena, 0x01) and
        buf.emitU8(arena, modrm(0b11, @truncate(src.low3()), @truncate(dst.low3())));
}

/// `sub dst, src` (64-bit)
pub fn emitSub64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, src, dst)) and
        buf.emitU8(arena, 0x29) and
        buf.emitU8(arena, modrm(0b11, @truncate(src.low3()), @truncate(dst.low3())));
}

/// `imul dst, src` (64-bit)
pub fn emitImul64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, src: Reg) bool {
    return buf.emitU8(arena, rex(1, dst, src)) and
        buf.emitU8(arena, 0x0F) and
        buf.emitU8(arena, 0xAF) and
        buf.emitU8(arena, modrm(0b11, @truncate(dst.low3()), @truncate(src.low3())));
}

/// `mov dst, [base + disp8]` (64-bit, e.g. loading from pinned `r15_vmctx`)
pub fn emitLoad64Disp8(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, dst: Reg, base: Reg, disp8: i8) bool {
    if (!buf.emitU8(arena, rex(1, dst, base))) return false;
    if (!buf.emitU8(arena, 0x8B)) return false;
    if (!buf.emitU8(arena, modrm(0b01, @truncate(dst.low3()), @truncate(base.low3())))) return false;
    if (base.low3() == 4) { // rsp / r12 require SIB byte
        if (!buf.emitU8(arena, 0x24)) return false;
    }
    return buf.emitU8(arena, @bitCast(disp8));
}

/// `call reg` (indirect call via `VmHelpers`)
pub fn emitCallReg(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, target: Reg) bool {
    if (target.ext() != 0) {
        if (!buf.emitU8(arena, 0x41)) return false;
    }
    return buf.emitU8(arena, 0xFF) and
        buf.emitU8(arena, modrm(0b11, 2, @truncate(target.low3())));
}

/// `ret`
pub fn emitRet(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena) bool {
    return buf.emitU8(arena, 0xC3);
}

test "AMD64 encoder emits exact x86_64 machine code bytes" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var buf: codebuf.CodeBuf = .{};
    defer buf.deinit(&arena);

    // `mov rax, rcx` -> 48 89 C8
    try std.testing.expect(emitMov64(&buf, &arena, .rax, .rcx));
    // `add rax, rdx` -> 48 01 D0
    try std.testing.expect(emitAdd64(&buf, &arena, .rax, .rdx));
    // `mov r10, [r15 + 48]` (VmCtx.helpers) -> 4D 8B 57 30
    try std.testing.expect(emitLoad64Disp8(&buf, &arena, .r10, .r15_vmctx, 48));
    // `ret` -> C3
    try std.testing.expect(emitRet(&buf, &arena));

    try std.testing.expectEqualSlices(u8, &.{
        0x48, 0x89, 0xC8,
        0x48, 0x01, 0xD0,
        0x4D, 0x8B, 0x57, 0x30,
        0xC3,
    }, buf.bytes.items);
}
