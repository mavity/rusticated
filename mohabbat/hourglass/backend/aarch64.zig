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

pub const Cond = enum(u4) {
    eq = 0x0,
    ne = 0x1,
    cs = 0x2, // uge
    cc = 0x3, // ult
    mi = 0x4, // negative (N==1)
    pl = 0x5, // non-negative (N==0)
    hi = 0x8, // ugt
    ls = 0x9, // ule
    ge = 0xA, // sge
    lt = 0xB, // slt
    gt = 0xC, // sgt
    le = 0xD, // sle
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

/// Encodes `AND rd, rn, #((1 << k) - 1)` for `1 <= k <= (if (sf == 0) 31 else 63)`.
pub inline fn encodeAndImmLowMask(sf: u1, rd: Reg, rn: Reg, k: u6) u32 {
    return (@as(u32, sf) << 31) | (0b00_100100 << 23) | (@as(u32, sf) << 22) | (@as(u32, k - 1) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeSdivReg(sf: u1, rd: Reg, rn: Reg, rm: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b0011010110 << 21) | (@as(u32, @intFromEnum(rm)) << 16) | (0b000011 << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeUdivReg(sf: u1, rd: Reg, rn: Reg, rm: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b0011010110 << 21) | (@as(u32, @intFromEnum(rm)) << 16) | (0b000010 << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeAndReg(sf: u1, rd: Reg, rn: Reg, rm: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b0001010 << 24) | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeOrrReg(sf: u1, rd: Reg, rn: Reg, rm: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b0101010 << 24) | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeEorReg(sf: u1, rd: Reg, rn: Reg, rm: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b1001010 << 24) | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeMovReg(sf: u1, rd: Reg, rm: Reg) u32 {
    return encodeOrrReg(sf, rd, .sp_xzr, rm);
}

pub inline fn encodeLslv(sf: u1, rd: Reg, rn: Reg, rm: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b0011010110 << 21) | (@as(u32, @intFromEnum(rm)) << 16) | (0b001000 << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeLsrv(sf: u1, rd: Reg, rn: Reg, rm: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b0011010110 << 21) | (@as(u32, @intFromEnum(rm)) << 16) | (0b001001 << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeAsrv(sf: u1, rd: Reg, rn: Reg, rm: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b0011010110 << 21) | (@as(u32, @intFromEnum(rm)) << 16) | (0b001010 << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeRorv(sf: u1, rd: Reg, rn: Reg, rm: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b0011010110 << 21) | (@as(u32, @intFromEnum(rm)) << 16) | (0b001011 << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeClz(sf: u1, rd: Reg, rn: Reg) u32 {
    return (@as(u32, sf) << 31) | 0x5AC0_1000 | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeRbit(sf: u1, rd: Reg, rn: Reg) u32 {
    return (@as(u32, sf) << 31) | 0x5AC0_0000 | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeMsub(sf: u1, rd: Reg, rn: Reg, rm: Reg, ra: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b0011011000 << 21) | (@as(u32, @intFromEnum(rm)) << 16) | (1 << 15) | (@as(u32, @intFromEnum(ra)) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeCmpReg(sf: u1, rn: Reg, rm: Reg) u32 {
    // subs xzr/wzr, rn, rm
    return (@as(u32, sf) << 31) | (0b1101011 << 24) | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | 31;
}

pub inline fn encodeCmpImm(sf: u1, rn: Reg, imm12: u12) u32 {
    // subs xzr/wzr, rn, #imm12
    return (@as(u32, sf) << 31) | (0b111000100 << 22) | (@as(u32, imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | 31;
}

pub inline fn encodeLslImm(sf: u1, rd: Reg, rn: Reg, shift: u6) u32 {
    if (sf == 0) {
        const k: u32 = shift & 31;
        const immr: u32 = (32 - k) & 31;
        const imms: u32 = 31 - k;
        return 0x5300_0000 | (immr << 16) | (imms << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
    } else {
        const k: u32 = shift;
        const immr: u32 = (64 - k) & 63;
        const imms: u32 = 63 - k;
        return 0xD340_0000 | (immr << 16) | (imms << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
    }
}

pub inline fn encodeLsrImm(sf: u1, rd: Reg, rn: Reg, shift: u6) u32 {
    if (sf == 0) {
        const k: u32 = shift & 31;
        return 0x5300_7C00 | (k << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
    } else {
        const k: u32 = shift;
        return 0xD340_FC00 | (k << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
    }
}

pub inline fn encodeAsrImm(sf: u1, rd: Reg, rn: Reg, shift: u6) u32 {
    if (sf == 0) {
        const k: u32 = shift & 31;
        return 0x1300_7C00 | (k << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
    } else {
        const k: u32 = shift;
        return 0x9340_FC00 | (k << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
    }
}

pub inline fn encodeCset(sf: u1, rd: Reg, cond: Cond) u32 {
    // csinc rd, xzr, xzr, invert(cond)
    const inv: u4 = @intFromEnum(cond) ^ 1;
    return (@as(u32, sf) << 31) | (0b0011010100 << 21) | (31 << 16) | (@as(u32, inv) << 12) | (0b01 << 10) | (31 << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeAddImm(sf: u1, rd: Reg, rn: Reg, imm12: u12) u32 {
    return (@as(u32, sf) << 31) | (0b001000100 << 22) | (@as(u32, imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeSubImm(sf: u1, rd: Reg, rn: Reg, imm12: u12) u32 {
    return (@as(u32, sf) << 31) | (0b101000100 << 22) | (@as(u32, imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeMovz(sf: u1, rd: Reg, imm16: u16, hw: u2) u32 {
    return (@as(u32, sf) << 31) | (0b10100101 << 23) | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeMovk(sf: u1, rd: Reg, imm16: u16, hw: u2) u32 {
    return (@as(u32, sf) << 31) | (0b11100101 << 23) | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeB(imm26: i26) u32 {
    const bits: u26 = @bitCast(imm26);
    return 0x1400_0000 | @as(u32, bits);
}

pub inline fn encodeCbnz(sf: u1, rt: Reg, imm19: i19) u32 {
    const bits: u19 = @bitCast(imm19);
    return (@as(u32, sf) << 31) | (0b0110101 << 24) | (@as(u32, bits) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeCbz(sf: u1, rt: Reg, imm19: i19) u32 {
    const bits: u19 = @bitCast(imm19);
    return (@as(u32, sf) << 31) | (0b0110100 << 24) | (@as(u32, bits) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeLdrUoff64(rt: Reg, rn: Reg, scaled_imm12: u12) u32 {
    return 0xF940_0000 | (@as(u32, scaled_imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeStrUoff64(rt: Reg, rn: Reg, scaled_imm12: u12) u32 {
    return 0xF900_0000 | (@as(u32, scaled_imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeLdrUoff32(rt: Reg, rn: Reg, scaled_imm12: u12) u32 {
    return 0xB940_0000 | (@as(u32, scaled_imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeStrUoff32(rt: Reg, rn: Reg, scaled_imm12: u12) u32 {
    return 0xB900_0000 | (@as(u32, scaled_imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeLdrbUoff(rt: Reg, rn: Reg, imm12: u12) u32 {
    return 0x3940_0000 | (@as(u32, imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeLdrsbUoff(sf: u1, rt: Reg, rn: Reg, imm12: u12) u32 {
    const opc: u32 = if (sf == 1) 0x3980_0000 else 0x39C0_0000;
    return opc | (@as(u32, imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeLdrhUoff(rt: Reg, rn: Reg, scaled_imm12: u12) u32 {
    return 0x7940_0000 | (@as(u32, scaled_imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeLdrshUoff(sf: u1, rt: Reg, rn: Reg, scaled_imm12: u12) u32 {
    const opc: u32 = if (sf == 1) 0x7980_0000 else 0x79C0_0000;
    return opc | (@as(u32, scaled_imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeLdrswUoff(rt: Reg, rn: Reg, scaled_imm12: u12) u32 {
    return 0xB980_0000 | (@as(u32, scaled_imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeStrbUoff(rt: Reg, rn: Reg, imm12: u12) u32 {
    return 0x3900_0000 | (@as(u32, imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeStrhUoff(rt: Reg, rn: Reg, scaled_imm12: u12) u32 {
    return 0x7900_0000 | (@as(u32, scaled_imm12) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

// Register-offset indexed loads/stores: `ldr/str rt, [rn, rm]` (LSL #0)
pub inline fn encodeLdrbReg(rt: Reg, rn: Reg, rm: Reg) u32 {
    return 0x3860_6800 | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeLdrsbReg(sf: u1, rt: Reg, rn: Reg, rm: Reg) u32 {
    const base: u32 = if (sf == 1) 0x38A0_6800 else 0x38E0_6800;
    return base | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeLdrhReg(rt: Reg, rn: Reg, rm: Reg) u32 {
    return 0x7860_6800 | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeLdrshReg(sf: u1, rt: Reg, rn: Reg, rm: Reg) u32 {
    const base: u32 = if (sf == 1) 0x78A0_6800 else 0x78E0_6800;
    return base | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeLdr32Reg(rt: Reg, rn: Reg, rm: Reg) u32 {
    return 0xB860_6800 | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeLdrswReg(rt: Reg, rn: Reg, rm: Reg) u32 {
    return 0xB8A0_6800 | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeLdr64Reg(rt: Reg, rn: Reg, rm: Reg) u32 {
    return 0xF860_6800 | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeStrbReg(rt: Reg, rn: Reg, rm: Reg) u32 {
    return 0x3820_6800 | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeStrhReg(rt: Reg, rn: Reg, rm: Reg) u32 {
    return 0x7820_6800 | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeStr32Reg(rt: Reg, rn: Reg, rm: Reg) u32 {
    return 0xB820_6800 | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeStr64Reg(rt: Reg, rn: Reg, rm: Reg) u32 {
    return 0xF820_6800 | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeCsel(sf: u1, rd: Reg, rn: Reg, rm: Reg, cond: Cond) u32 {
    return (@as(u32, sf) << 31) | (0b0011010100 << 21) | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(cond)) << 12) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeBcond(cond: Cond, imm19: i19) u32 {
    const bits: u19 = @bitCast(imm19);
    return 0x5400_0000 | (@as(u32, bits) << 5) | @as(u32, @intFromEnum(cond));
}

pub inline fn encodeSxtw(rd: Reg, rn: Reg) u32 {
    // sbfm rd, rn, #0, #31 (64-bit)
    return 0x9340_7C00 | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeSxtb(sf: u1, rd: Reg, rn: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b00100110 << 23) | (@as(u32, sf) << 22) | (7 << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeSxth(sf: u1, rd: Reg, rn: Reg) u32 {
    return (@as(u32, sf) << 31) | (0b00100110 << 23) | (@as(u32, sf) << 22) | (15 << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeBlr(rn: Reg) u32 {
    return 0xD63F_0000 | (@as(u32, @intFromEnum(rn)) << 5);
}

pub inline fn encodeBr(rn: Reg) u32 {
    return 0xD61F_0000 | (@as(u32, @intFromEnum(rn)) << 5);
}

/// `ldaxr rt, [rn]` (acquire load-exclusive, 32-bit `sf=0` or 64-bit `sf=1`)
pub inline fn encodeLdaxr(sf: u1, rt: Reg, rn: Reg) u32 {
    return 0x885F_FC00 | (@as(u32, sf) << 30) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

/// `stlxr rs, rt, [rn]` (release store-exclusive; `rs=0` on success)
pub inline fn encodeStlxr(sf: u1, rs: Reg, rt: Reg, rn: Reg) u32 {
    return 0x8800_FC00 | (@as(u32, sf) << 30) | (@as(u32, @intFromEnum(rs)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(rt));
}

/// `dmb ish` (full inner-shareable memory barrier)
pub inline fn encodeDmbIsh() u32 {
    return 0xD503_3BBF;
}

/// Scalar FP <-> GPR moves (`is_double=false`: `s`/`w`, `is_double=true`: `d`/`x`).
pub inline fn encodeFmovGprToFp(is_double: bool, vd: u5, rn: Reg) u32 {
    const base: u32 = if (is_double) 0x9E67_0000 else 0x1E27_0000;
    return base | (@as(u32, @intFromEnum(rn)) << 5) | vd;
}

pub inline fn encodeFmovFpToGpr(is_double: bool, rd: Reg, vn: u5) u32 {
    const base: u32 = if (is_double) 0x9E66_0000 else 0x1E26_0000;
    return base | (@as(u32, vn) << 5) | @as(u32, @intFromEnum(rd));
}

/// Scalar FP binary ops (`fadd`, `fsub`, `fmul`, `fdiv`, `fmax`, `fmin`).
pub inline fn encodeFpBin(is_double: bool, op_bits: u32, vd: u5, vn: u5, vm: u5) u32 {
    const typ: u32 = if (is_double) (1 << 22) else 0;
    return 0x1E20_0800 | typ | (@as(u32, vm) << 16) | (op_bits << 12) | (@as(u32, vn) << 5) | vd;
}

pub inline fn encodeFpUnary(is_double: bool, op_bits: u32, vd: u5, vn: u5) u32 {
    const typ: u32 = if (is_double) (1 << 22) else 0;
    return 0x1E20_4000 | typ | (op_bits << 15) | (@as(u32, vn) << 5) | vd;
}

/// `fcmp vn, vm` (sets NZCV flags for conds eq/ne/lt/le/gt/ge).
pub inline fn encodeFcmp(is_double: bool, vn: u5, vm: u5) u32 {
    const typ: u32 = if (is_double) (1 << 22) else 0;
    return 0x1E20_2000 | typ | (@as(u32, vm) << 16) | (@as(u32, vn) << 5);
}

/// `fcvt` single <-> double.
pub inline fn encodeFcvtFloat(to_double: bool, vd: u5, vn: u5) u32 {
    return if (to_double)
        0x1E22_C000 | (@as(u32, vn) << 5) | vd
    else
        0x1E62_4000 | (@as(u32, vn) << 5) | vd;
}

pub inline fn encodeScvtf(is_64_int: bool, is_double: bool, vd: u5, rn: Reg) u32 {
    return (@as(u32, @intFromBool(is_64_int)) << 31) | (@as(u32, @intFromBool(is_double)) << 22) | 0x1E22_0000 | (@as(u32, @intFromEnum(rn)) << 5) | vd;
}

pub inline fn encodeUcvtf(is_64_int: bool, is_double: bool, vd: u5, rn: Reg) u32 {
    return (@as(u32, @intFromBool(is_64_int)) << 31) | (@as(u32, @intFromBool(is_double)) << 22) | 0x1E23_0000 | (@as(u32, @intFromEnum(rn)) << 5) | vd;
}

pub inline fn encodeFcvtzs(is_64_int: bool, is_double: bool, rd: Reg, vn: u5) u32 {
    return (@as(u32, @intFromBool(is_64_int)) << 31) | (@as(u32, @intFromBool(is_double)) << 22) | 0x1E38_0000 | (@as(u32, vn) << 5) | @as(u32, @intFromEnum(rd));
}

pub inline fn encodeFcvtzu(is_64_int: bool, is_double: bool, rd: Reg, vn: u5) u32 {
    return (@as(u32, @intFromBool(is_64_int)) << 31) | (@as(u32, @intFromBool(is_double)) << 22) | 0x1E39_0000 | (@as(u32, vn) << 5) | @as(u32, @intFromEnum(rd));
}

/// `adr rd, #imm21` (PC-relative byte offset in [-1 MiB, +1 MiB - 1]).
pub inline fn encodeAdr(rd: Reg, byte_delta: i21) u32 {
    const u: u21 = @bitCast(byte_delta);
    const immlo: u32 = u & 0x3;
    const immhi: u32 = (u >> 2) & 0x7_FFFF;
    return (immlo << 29) | (0b10000 << 24) | (immhi << 5) | @as(u32, @intFromEnum(rd));
}

/// `bl #imm26` (PC-relative call; `inst_delta` is signed 4-byte instruction offset).
pub inline fn encodeBl(inst_delta: i26) u32 {
    const u: u26 = @bitCast(inst_delta);
    return 0x9400_0000 | @as(u32, u);
}

/// `svc #imm16` (supervisor call / Linux & Darwin syscall).
pub inline fn encodeSvc(imm16: u16) u32 {
    return 0xD400_0001 | (@as(u32, imm16) << 5);
}

/// `isb` (instruction synchronization barrier).
pub inline fn encodeIsb() u32 {
    return 0xD503_3FDF;
}

/// `dsb ish` (data synchronization barrier, inner shareable).
pub inline fn encodeDsbIsh() u32 {
    return 0xD503_3B9F;
}

/// `ic ivau, xt` (invalidate instruction cache by VA to PoU).
pub inline fn encodeIcIvau(rt: Reg) u32 {
    return 0xD50B_7520 | @as(u32, @intFromEnum(rt));
}

pub inline fn encodeRet() u32 {
    return 0xD65F_03C0;
}

pub fn emitMovImm64(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, rd: Reg, val: u64) bool {
    const h0: u16 = @truncate(val);
    const h1: u16 = @truncate(val >> 16);
    const h2: u16 = @truncate(val >> 32);
    const h3: u16 = @truncate(val >> 48);
    if (!buf.emitU32(arena, encodeMovz(1, rd, h0, 0))) return false;
    if (h1 != 0 and !buf.emitU32(arena, encodeMovk(1, rd, h1, 1))) return false;
    if (h2 != 0 and !buf.emitU32(arena, encodeMovk(1, rd, h2, 2))) return false;
    if (h3 != 0 and !buf.emitU32(arena, encodeMovk(1, rd, h3, 3))) return false;
    return true;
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
