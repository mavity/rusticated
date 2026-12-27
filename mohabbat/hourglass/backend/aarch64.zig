//! Self-hosted relocation-free AArch64 instruction encoder over `CodeBuf`.
//! Keeps `x18` permanently reserved and pins `x19` to `*VmCtx`.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const codebuf = @import("codebuf.zig");

pub const Reg = enum(u5) {
    x0 = 0,
    x1 = 1,
    x2 = 2,
    x3 = 3,
    x4 = 4,
    x5 = 5,
    x6 = 6,
    x7 = 7,
    x8 = 8,
    x9 = 9,
    x10 = 10,
    x11 = 11,
    x12 = 12,
    x13 = 13,
    x14 = 14,
    x15 = 15,
    x16 = 16,
    x17 = 17,
    // x18 is permanently reserved on Darwin/Windows ARM64!
    x19_vmctx = 19,
    x20 = 20,
    x21 = 21,
    x22 = 22,
    x23 = 23,
    x24 = 24,
    x25 = 25,
    x26 = 26,
    x27 = 27,
    x28 = 28,
    fp = 29,
    lr = 30,
    sp_xzr = 31,
};

pub inline fn encodeAddReg(sf: u1, rd: Reg, rn: Reg, rm: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b0001011 << 24) | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeSubReg(sf: u1, rd: Reg, rn: Reg, rm: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b1001011 << 24) | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeMulReg(sf: u1, rd: Reg, rn: Reg, rm: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b0011011000 << 21) | (@as(u32, @intFromEnum(rm)) << 16) | (0b011111 << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeAddImm(sf: u1, rd: Reg, rn: Reg, imm12: u12) u32 {
    return (@as(u32, sf) << 31) | (0b001000100 << 22) | (@as(u32, imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeMovz(sf: u1, rd: Reg, imm16: u16, hw: u2) u32 {
    return (@as(u32, sf) << 31) | (0b10100101 << 23) | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeLdrUoff64(rt: Reg, rn: Reg, scaled_imm12: u12) u32 {
    return 0xF940_0000 | (@as(u32, scaled_imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeStrUoff64(rt: Reg, rn: Reg, scaled_imm12: u12) u32 {
    return 0xF900_0000 | (@as(u32, scaled_imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeBlr(rn: Reg) u32 {
    return 0xD63F_0000 | (@as(u32, @intFromEnum(rn)) << 5);
}

pub inline fn encodeRet() u32 {
    return 0xD65F_03C0;
}

pub fn emitAddX(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, rd: Reg, rn: Reg, rm: Reg) bool {
    return buf.emitU32(arena, encodeAddReg(1, rd, rn, rm));
}

pub fn emitRet(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena) bool {
    return buf.emitU32(arena, encodeRet());
}

test "AArch64 encoder emits exact architectural instruction words" {
    // `add x0, x0, x1` = 0x8B010000
    try std.testing.expectEqual(@as(u32, 0x8B01_0000), encodeAddReg(1, .x0, .x0, .x1));
    // `sub w2, w3, w4` = 0x4B040062
    try std.testing.expectEqual(@as(u32, 0x4B04_0062), encodeSubReg(0, .x2, .x3, .x4));
    // `mul x0, x1, x2` = 0x9B027C20
    try std.testing.expectEqual(@as(u32, 0x9B02_7C20), encodeMulReg(1, .x0, .x1, .x2));
    // `ldr x0, [x19, #48]` (VmCtx.helpers -> scaled_imm12 = 6) = 0xF9401A60
    try std.testing.expectEqual(@as(u32, 0xF940_1A60), encodeLdrUoff64(.x0, .x19_vmctx, 6));
    // `ret` = 0xD65F03C0
    try std.testing.expectEqual(@as(u32, 0xD65F_03C0), encodeRet());
}
