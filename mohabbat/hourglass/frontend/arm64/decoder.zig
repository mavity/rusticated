//! Relocation-free AArch64 (A64) 32-bit instruction decoder for the Hourglass
//! ARM64 Frontend, informed by QEMU's `target/arm/tcg/a64.decode`.

const std = @import("std");

pub const ShiftKind = enum(u2) {
    lsl = 0,
    lsr = 1,
    asr = 2,
    ror = 3,
};

pub const A64Insn = union(enum) {
    add_sub_imm: struct {
        sf: u1,
        is_sub: bool,
        set_flags: bool,
        imm: u32,
        rn: u5,
        rd: u5,
    },
    add_sub_reg: struct {
        sf: u1,
        is_sub: bool,
        set_flags: bool,
        shift: ShiftKind,
        shift_amt: u6,
        rm: u5,
        rn: u5,
        rd: u5,
    },
    logical_reg: struct {
        sf: u1,
        opc: u2, // 0=and, 1=orr, 2=eor, 3=ands
        invert: bool,
        shift: ShiftKind,
        shift_amt: u6,
        rm: u5,
        rn: u5,
        rd: u5,
    },
    logical_imm: struct {
        sf: u1,
        opc: u2, // 0=and, 1=orr, 2=eor, 3=ands
        imm: u64,
        rn: u5,
        rd: u5,
    },
    add_sub_ext: struct {
        sf: u1,
        is_sub: bool,
        set_flags: bool,
        option: u3, // 0..3 uxtb/h/w/x, 4..7 sxtb/h/w/x
        shift_amt: u3,
        rm: u5,
        rn: u5,
        rd: u5,
    },
    bitfield: struct {
        sf: u1,
        opc: u2, // 0=sbfm, 1=bfm, 2=ubfm
        immr: u6,
        imms: u6,
        rn: u5,
        rd: u5,
    },
    extr: struct {
        sf: u1,
        rm: u5,
        imms: u6,
        rn: u5,
        rd: u5,
    },
    data1: struct {
        sf: u1,
        kind: enum(u3) { rbit = 0, rev16 = 1, rev32 = 2, rev = 3, clz = 4 },
        rn: u5,
        rd: u5,
    },
    mov_wide: struct {
        sf: u1,
        opc: u2, // 0=movn, 2=movz, 3=movk
        hw: u2,
        imm16: u16,
        rd: u5,
    },
    mul_div: struct {
        sf: u1,
        kind: enum(u2) { madd = 0, msub = 1, udiv = 2, sdiv = 3 },
        rm: u5,
        ra: u5,
        rn: u5,
        rd: u5,
    },
    mul_wide: struct {
        kind: enum(u3) { smaddl = 0, smsubl = 1, umaddl = 2, umsubl = 3, smulh = 4, umulh = 5 },
        rm: u5,
        ra: u5,
        rn: u5,
        rd: u5,
    },
    adc_sbc: struct {
        sf: u1,
        is_sub: bool,
        set_flags: bool,
        rm: u5,
        rn: u5,
        rd: u5,
    },
    ccmp: struct {
        sf: u1,
        is_cmn: bool,
        is_imm: bool,
        rm_or_imm: u5,
        cond: u4,
        rn: u5,
        nzcv: u4,
    },
    shift_reg: struct {
        sf: u1,
        kind: ShiftKind,
        rm: u5,
        rn: u5,
        rd: u5,
    },
    adr: struct {
        is_page: bool,
        imm: i64,
        rd: u5,
    },
    branch_imm: struct {
        is_link: bool,
        offset: i64,
    },
    branch_reg: struct {
        kind: enum(u2) { br = 0, blr = 1, ret = 2 },
        rn: u5,
    },
    b_cond: struct {
        cond: u4,
        offset: i64,
    },
    cbz_cbnz: struct {
        sf: u1,
        is_nz: bool,
        rt: u5,
        offset: i64,
    },
    tbz_tbnz: struct {
        is_nz: bool,
        bit: u6,
        rt: u5,
        offset: i64,
    },
    ldr_str_uoff: struct {
        is_load: bool,
        is_signed: bool,
        width: u8, // 1, 2, 4, 8
        dst_64: bool,
        offset: u32,
        rn: u5,
        rt: u5,
    },
    ldr_str_imm9: struct {
        is_load: bool,
        is_signed: bool,
        width: u8,
        dst_64: bool,
        mode: enum(u2) { unscaled = 0, post = 1, pre = 3 },
        offset: i32,
        rn: u5,
        rt: u5,
    },
    ldr_str_reg: struct {
        is_load: bool,
        is_signed: bool,
        width: u8,
        dst_64: bool,
        option: u3,
        scale_shift: u3,
        rm: u5,
        rn: u5,
        rt: u5,
    },
    ldr_literal: struct {
        is_signed: bool,
        width: u8,
        offset: i64,
        rt: u5,
    },
    exclusive: struct {
        is_load: bool,
        is_exclusive: bool,
        width: u8,
        rs: u5, // status reg for stxr/stlxr
        rn: u5,
        rt: u5,
    },
    lse_atomic: struct {
        kind: enum(u3) { add = 0, clr = 1, eor = 2, set = 3, swp = 4, cas = 5 },
        width: u8,
        rs: u5,
        rn: u5,
        rt: u5,
    },
    ldp_stp: struct {
        is_load: bool,
        is_64: bool,
        mode: enum(u2) { post = 1, signed_off = 2, pre = 3 },
        offset: i32,
        rn: u5,
        rt: u5,
        rt2: u5,
    },
    csel: struct {
        sf: u1,
        is_inv: bool,
        is_inc: bool,
        cond: u4,
        rm: u5,
        rn: u5,
        rd: u5,
    },
    svc: struct {
        imm16: u16,
    },
    mrs_tpidr: struct {
        rt: u5,
    },
    msr_tpidr: struct {
        rt: u5,
    },
    mrs_const: struct {
        rt: u5,
        val: u64,
    },
    dc_zva: struct {
        rt: u5,
    },
    // SIMD & Floating-Point Load/Store
    fp_ldr_str_uoff: struct {
        is_load: bool,
        width: u8, // 1, 2, 4, 8, 16
        offset: u32,
        rn: u5,
        rt: u5,
    },
    fp_ldr_str_imm9: struct {
        is_load: bool,
        width: u8, // 1, 2, 4, 8, 16
        mode: enum(u2) { unscaled = 0, post = 1, pre = 3 },
        offset: i32,
        rn: u5,
        rt: u5,
    },
    fp_ldr_str_reg: struct {
        is_load: bool,
        width: u8, // 1, 2, 4, 8, 16
        option: u3,
        scale_shift: u3,
        rm: u5,
        rn: u5,
        rt: u5,
    },
    fp_ldp_stp: struct {
        is_load: bool,
        width: u8, // 4, 8, 16
        mode: enum(u2) { post = 1, signed_off = 2, pre = 3 },
        offset: i32,
        rn: u5,
        rt: u5,
        rt2: u5,
    },
    // Scalar Floating-Point (f32 / f64)
    fp_binop: struct {
        is_f64: bool,
        kind: enum(u3) { fmul = 0, fdiv = 1, fadd = 2, fsub = 3, fmax = 4, fmin = 5 },
        rm: u5,
        rn: u5,
        rd: u5,
    },
    fp_unop: struct {
        is_f64: bool,
        kind: enum(u4) { fmov = 0, fabs = 1, fneg = 2, fsqrt = 3, fcvt_to_s = 4, fcvt_to_d = 5, frintn = 8, frintp = 9, frintm = 10, frintz = 11, frinta = 12 },
        rn: u5,
        rd: u5,
    },
    fp_cmp: struct {
        is_f64: bool,
        is_zero: bool,
        rm: u5,
        rn: u5,
    },
    fp_csel: struct {
        is_f64: bool,
        cond: u4,
        rm: u5,
        rn: u5,
        rd: u5,
    },
    fp_int_cvt: struct {
        sf: u1,
        is_f64: bool,
        kind: enum(u3) { scvtf = 0, ucvtf = 1, fcvtzs = 2, fcvtzu = 3, fmov_to_gpr = 4, fmov_to_fp = 5 },
        rn: u5,
        rd: u5,
    },
    fp_madd: struct {
        is_f64: bool,
        is_sub: bool,
        rm: u5,
        ra: u5,
        rn: u5,
        rd: u5,
    },
    // Core NEON Vector Ops (v128)
    neon_bitwise: struct {
        is_128: bool,
        kind: enum(u3) { bit_and = 0, bic = 1, orr = 2, orn = 3, eor = 4 },
        rm: u5,
        rn: u5,
        rd: u5,
    },
    neon_arith: struct {
        is_128: bool,
        size: u2, // 0=8b/16b, 1=4h/8h, 2=2s/4s, 3=2d
        kind: enum(u2) { add = 0, sub = 1, cmeq = 2, cmeq_zero = 3 },
        rm: u5,
        rn: u5,
        rd: u5,
    },
    neon_dup_umov: struct {
        is_128: bool,
        is_umov: bool,
        imm5: u5,
        rn: u5,
        rd: u5,
    },
    neon_movi: struct {
        is_128: bool,
        is_64_mask: bool,
        imm8: u8,
        rd: u5,
    },
    neon_across: struct {
        is_128: bool,
        size: u2,
        is_min: bool, // false = umaxv, true = uminv
        rn: u5,
        rd: u5,
    },
    nop,
    unknown: u32,
};

inline fn sext(comptime bits: comptime_int, raw: u32) i64 {
    const shift: u6 = 64 - bits;
    return @as(i64, @bitCast(@as(u64, raw) << shift)) >> shift;
}

/// ARMv8-A `DecodeBitMasks(N, imms, immr)` -> 64-bit bitmask immediate.
pub fn decodeBitmask(sf: u1, n_bit: u1, imms: u6, immr: u6) ?u64 {
    if (sf == 0 and n_bit != 0) return null;
    const len: u6 = if (n_bit == 1) 6 else blk: {
        const inv: u6 = ~imms;
        if (inv == 0) return null;
        break :blk @intCast(5 - @clz(inv));
    };
    if (len < 1) return null;
    const esize: u7 = @as(u7, 1) << @as(u3, @intCast(len));
    const levels: u6 = @truncate(esize - 1);
    const s = imms & levels;
    const r = immr & levels;
    if (s == levels) return null;
    const ones: u64 = (@as(u64, 1) << @as(u6, @truncate(s + 1))) - 1;
    // Rotate `ones` right within `esize` bits by `r`.
    var elem: u64 = if (r == 0) ones else blk_r: {
        const sh_r: u6 = @truncate(r);
        const sh_l: u6 = @truncate(esize - r);
        const emask: u64 = if (esize == 64) ~@as(u64, 0) else ((@as(u64, 1) << @as(u6, @truncate(esize))) - 1);
        break :blk_r ((ones >> sh_r) | (ones << sh_l)) & emask;
    };
    // Replicate `elem` across 64 bits.
    var sz: u7 = esize;
    while (sz < 64) : (sz <<= 1) {
        elem |= elem << @as(u6, @truncate(sz));
    }
    return if (sf == 0) (elem & 0xFFFF_FFFF) else elem;
}

pub fn decode(word: u32) A64Insn {
    // NOP / HINT / DMB / DSB / ISB / BTI / PRFM (all memory hints -> nop)
    if (word == 0xD503_201F or (word & 0xFFFF_F01F) == 0xD503_301F or (word & 0xFFFF_F01F) == 0xD503_201F or (word & 0xFF00_0000) == 0xF980_0000) return .nop;

    // DC ZVA, Xt (SYS #3, c7, c4, #1, Xt): 0xD50B7420 | rt
    if ((word & 0xFFFF_FFE0) == 0xD50B_7420) {
        return .{ .dc_zva = .{ .rt = @truncate(word & 0x1F) } };
    }

    // MRS Xt, DCZID_EL0: 0xD53B00E0 | rt (BS=4 => 64-byte DC ZVA block)
    if ((word & 0xFFFF_FFE0) == 0xD53B_00E0) {
        return .{ .mrs_const = .{ .rt = @truncate(word & 0x1F), .val = 4 } };
    }
    // MRS Xt, CTR_EL0: 0xD53B0020 | rt (64-byte I/D cache lines)
    if ((word & 0xFFFF_FFE0) == 0xD53B_0020) {
        return .{ .mrs_const = .{ .rt = @truncate(word & 0x1F), .val = 0x8444_C004 } };
    }
    // MRS Xt, CNTFRQ_EL0: 0xD53BE000 | rt (100 MHz nominal)
    if ((word & 0xFFFF_FFE0) == 0xD53B_E000) {
        return .{ .mrs_const = .{ .rt = @truncate(word & 0x1F), .val = 100_000_000 } };
    }
    // MRS Xt, CNTVCT_EL0: 0xD53BE040 | rt (virtual counter placeholder)
    if ((word & 0xFFFF_FFE0) == 0xD53B_E040) {
        return .{ .mrs_const = .{ .rt = @truncate(word & 0x1F), .val = 0 } };
    }

    // SVC #imm16: 11010100 000 imm16 00001
    if ((word & 0xFFE0_001F) == 0xD400_0001) {
        return .{ .svc = .{ .imm16 = @truncate((word >> 5) & 0xFFFF) } };
    }

    // MRS Xt, TPIDR_EL0: 0xD53BD040 | rt
    if ((word & 0xFFFF_FFE0) == 0xD53B_D040) {
        return .{ .mrs_tpidr = .{ .rt = @truncate(word & 0x1F) } };
    }
    // MSR TPIDR_EL0, Xt: 0xD51BD040 | rt
    if ((word & 0xFFFF_FFE0) == 0xD51B_D040) {
        return .{ .msr_tpidr = .{ .rt = @truncate(word & 0x1F) } };
    }

    // Unconditional branch imm: B / BL (op=0/1, 00101, imm26)
    if ((word & 0x7C00_0000) == 0x1400_0000) {
        return .{ .branch_imm = .{
            .is_link = (word >> 31) != 0,
            .offset = sext(26, word) << 2,
        } };
    }

    // Unconditional branch reg: BR / BLR / RET
    if ((word & 0xFE1F_FC1F) == 0xD61F_0000) {
        const opc: u2 = @truncate((word >> 21) & 3);
        const rn: u5 = @truncate((word >> 5) & 0x1F);
        if (opc == 0) return .{ .branch_reg = .{ .kind = .br, .rn = rn } };
        if (opc == 1) return .{ .branch_reg = .{ .kind = .blr, .rn = rn } };
        if (opc == 2) return .{ .branch_reg = .{ .kind = .ret, .rn = rn } };
    }

    // Conditional branch: B.cond (01010100 imm19 0 cond)
    if ((word & 0xFF00_0010) == 0x5400_0000) {
        return .{ .b_cond = .{
            .cond = @truncate(word & 0xF),
            .offset = sext(19, word >> 5) << 2,
        } };
    }

    // CBZ / CBNZ (sf 011010 op imm19 rt)
    if ((word & 0x7E00_0000) == 0x3400_0000) {
        return .{ .cbz_cbnz = .{
            .sf = @truncate(word >> 31),
            .is_nz = ((word >> 24) & 1) != 0,
            .rt = @truncate(word & 0x1F),
            .offset = sext(19, word >> 5) << 2,
        } };
    }

    // TBZ / TBNZ (b5 011011 op b40 imm14 rt)
    if ((word & 0x7E00_0000) == 0x3600_0000) {
        const bit: u6 = @truncate(((word >> 31) << 5) | ((word >> 19) & 0x1F));
        return .{ .tbz_tbnz = .{
            .is_nz = ((word >> 24) & 1) != 0,
            .bit = bit,
            .rt = @truncate(word & 0x1F),
            .offset = sext(14, word >> 5) << 2,
        } };
    }

    // ADR / ADRP (op immlo:2 10000 immhi:19 rd:5)
    if ((word & 0x1F00_0000) == 0x1000_0000) {
        const is_page = (word >> 31) != 0;
        const imm21: u32 = (((word >> 5) & 0x7FFFF) << 2) | ((word >> 29) & 3);
        const s = sext(21, imm21);
        return .{ .adr = .{
            .is_page = is_page,
            .imm = if (is_page) s << 12 else s,
            .rd = @truncate(word & 0x1F),
        } };
    }

    // ADD/SUB (immediate): sf op S 100010 sh imm12 rn rd
    if ((word & 0x1F80_0000) == 0x1100_0000) {
        const sh: u1 = @truncate((word >> 22) & 1);
        const imm12: u32 = (word >> 10) & 0xFFF;
        return .{ .add_sub_imm = .{
            .sf = @truncate(word >> 31),
            .is_sub = ((word >> 30) & 1) != 0,
            .set_flags = ((word >> 29) & 1) != 0,
            .imm = if (sh == 1) imm12 << 12 else imm12,
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }

    // Logical (immediate): sf opc 100100 N immr imms rn rd
    if ((word & 0x1F80_0000) == 0x1200_0000) {
        const sf: u1 = @truncate(word >> 31);
        const n_bit: u1 = @truncate((word >> 22) & 1);
        const immr: u6 = @truncate((word >> 16) & 0x3F);
        const imms: u6 = @truncate((word >> 10) & 0x3F);
        if (decodeBitmask(sf, n_bit, imms, immr)) |imm| {
            return .{ .logical_imm = .{
                .sf = sf,
                .opc = @truncate((word >> 29) & 3),
                .imm = imm,
                .rn = @truncate((word >> 5) & 0x1F),
                .rd = @truncate(word & 0x1F),
            } };
        }
    }

    // Bitfield (SBFM / BFM / UBFM): sf opc 100110 N immr imms rn rd
    if ((word & 0x1F80_0000) == 0x1300_0000) {
        const opc: u2 = @truncate((word >> 29) & 3);
        if (opc <= 2) {
            return .{ .bitfield = .{
                .sf = @truncate(word >> 31),
                .opc = opc,
                .immr = @truncate((word >> 16) & 0x3F),
                .imms = @truncate((word >> 10) & 0x3F),
                .rn = @truncate((word >> 5) & 0x1F),
                .rd = @truncate(word & 0x1F),
            } };
        }
    }

    // Extract (EXTR): sf 00 100111 N 0 rm imms rn rd
    if ((word & 0x7FA0_0000) == 0x1380_0000) {
        return .{ .extr = .{
            .sf = @truncate(word >> 31),
            .rm = @truncate((word >> 16) & 0x1F),
            .imms = @truncate((word >> 10) & 0x3F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }

    // ADD/SUB (extended register): sf op S 01011 00 1 rm option imm3 rn rd
    if ((word & 0x1FE0_0000) == 0x0B20_0000) {
        return .{ .add_sub_ext = .{
            .sf = @truncate(word >> 31),
            .is_sub = ((word >> 30) & 1) != 0,
            .set_flags = ((word >> 29) & 1) != 0,
            .option = @truncate((word >> 13) & 7),
            .shift_amt = @truncate((word >> 10) & 7),
            .rm = @truncate((word >> 16) & 0x1F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }

    // Data-processing (1 source): RBIT / REV16 / REV32 / REV / CLZ
    if ((word & 0x5FFF_E000) == 0x5AC0_0000) {
        const sf: u1 = @truncate(word >> 31);
        const opc: u6 = @truncate((word >> 10) & 0x3F);
        const rn: u5 = @truncate((word >> 5) & 0x1F);
        const rd: u5 = @truncate(word & 0x1F);
        switch (opc) {
            0x00 => return .{ .data1 = .{ .sf = sf, .kind = .rbit, .rn = rn, .rd = rd } },
            0x01 => return .{ .data1 = .{ .sf = sf, .kind = .rev16, .rn = rn, .rd = rd } },
            0x02 => return .{ .data1 = .{ .sf = sf, .kind = if (sf == 0) .rev else .rev32, .rn = rn, .rd = rd } },
            0x03 => return .{ .data1 = .{ .sf = sf, .kind = .rev, .rn = rn, .rd = rd } },
            0x04 => return .{ .data1 = .{ .sf = sf, .kind = .clz, .rn = rn, .rd = rd } },
            else => {},
        }
    }

    // Load register (literal): opc 011 0 00 imm19 rt
    if ((word & 0x3F00_0000) == 0x1800_0000) {
        const opc: u2 = @truncate(word >> 30);
        if (opc <= 2) {
            return .{ .ldr_literal = .{
                .is_signed = (opc == 2),
                .width = if (opc == 1) 8 else 4,
                .offset = sext(19, word >> 5) << 2,
                .rt = @truncate(word & 0x1F),
            } };
        }
    }

    // Load/Store unscaled (LDUR/STUR) and pre/post-indexed imm9: size 111 0 00 opc 0 imm9 mode rn rt
    if ((word & 0x3F20_0000) == 0x3800_0000) {
        const mode_bits: u2 = @truncate((word >> 10) & 3);
        if (mode_bits == 0 or mode_bits == 1 or mode_bits == 3) {
            const size: u2 = @truncate(word >> 30);
            const opc: u2 = @truncate((word >> 22) & 3);
            const width: u8 = @as(u8, 1) << size;
            return .{ .ldr_str_imm9 = .{
                .is_load = opc != 0,
                .is_signed = opc >= 2,
                .width = width,
                .dst_64 = (size == 3) or (opc == 2),
                .mode = @enumFromInt(mode_bits),
                .offset = @intCast(sext(9, word >> 12)),
                .rn = @truncate((word >> 5) & 0x1F),
                .rt = @truncate(word & 0x1F),
            } };
        }
    }

    // Load/Store register offset: size 111 0 00 opc 1 rm option S 10 rn rt
    if ((word & 0x3F20_0C00) == 0x3820_0800) {
        const size: u2 = @truncate(word >> 30);
        const opc: u2 = @truncate((word >> 22) & 3);
        const width: u8 = @as(u8, 1) << size;
        const s_bit: u1 = @truncate((word >> 12) & 1);
        return .{ .ldr_str_reg = .{
            .is_load = opc != 0,
            .is_signed = opc >= 2,
            .width = width,
            .dst_64 = (size == 3) or (opc == 2),
            .option = @truncate((word >> 13) & 7),
            .scale_shift = if (s_bit == 1) @as(u3, size) else 0,
            .rm = @truncate((word >> 16) & 0x1F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rt = @truncate(word & 0x1F),
        } };
    }

    // Load/Store exclusive & acquire/release (LDXR/LDAXR/LDAR, STXR/STLXR/STLR)
    if ((word & 0x3F00_0000) == 0x0800_0000) {
        const size: u2 = @truncate(word >> 30);
        const o2: u1 = @truncate((word >> 23) & 1);
        const l_bit: u1 = @truncate((word >> 22) & 1);
        const o1: u1 = @truncate((word >> 21) & 1);
        if (o1 == 0) {
            return .{ .exclusive = .{
                .is_load = (l_bit == 1),
                .is_exclusive = (o2 == 0),
                .width = @as(u8, 1) << size,
                .rs = @truncate((word >> 16) & 0x1F),
                .rn = @truncate((word >> 5) & 0x1F),
                .rt = @truncate(word & 0x1F),
            } };
        }
    }

    // LSE Atomics: LDADD/LDCLR/LDEOR/LDSET/SWP (size 111 0 00 A R 1 rs 0 opc 00 rn rt)
    if ((word & 0x3F20_0C00) == 0x3820_0000) {
        const size: u2 = @truncate(word >> 30);
        const opc: u3 = @truncate((word >> 12) & 7);
        const kind_opt: ?@FieldType(@FieldType(A64Insn, "lse_atomic"), "kind") = switch (opc) {
            0 => .add,
            1 => .clr,
            2 => .eor,
            3 => .set,
            else => if ((word & 0x0000_FC00) == 0x0000_8000) .swp else null,
        };
        if (kind_opt) |k| {
            return .{ .lse_atomic = .{
                .kind = k,
                .width = @as(u8, 1) << size,
                .rs = @truncate((word >> 16) & 0x1F),
                .rn = @truncate((word >> 5) & 0x1F),
                .rt = @truncate(word & 0x1F),
            } };
        }
    }

    // LSE CAS: size 001000 1 L 1 rs o0 11111 rn rt
    if ((word & 0x3FA0_7C00) == 0x08A0_7C00) {
        const size: u2 = @truncate(word >> 30);
        return .{ .lse_atomic = .{
            .kind = .cas,
            .width = @as(u8, 1) << size,
            .rs = @truncate((word >> 16) & 0x1F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rt = @truncate(word & 0x1F),
        } };
    }

    // MOVZ / MOVN / MOVK: sf opc 100101 hw imm16 rd
    if ((word & 0x1F80_0000) == 0x1280_0000) {
        return .{ .mov_wide = .{
            .sf = @truncate(word >> 31),
            .opc = @truncate((word >> 29) & 3),
            .hw = @truncate((word >> 21) & 3),
            .imm16 = @truncate((word >> 5) & 0xFFFF),
            .rd = @truncate(word & 0x1F),
        } };
    }

    // ADD/SUB (shifted register): sf op S 01011 shift 0 rm imm6 rn rd
    if ((word & 0x1F20_0000) == 0x0B00_0000) {
        return .{ .add_sub_reg = .{
            .sf = @truncate(word >> 31),
            .is_sub = ((word >> 30) & 1) != 0,
            .set_flags = ((word >> 29) & 1) != 0,
            .shift = @enumFromInt(@as(u2, @truncate((word >> 22) & 3))),
            .shift_amt = @truncate((word >> 10) & 0x3F),
            .rm = @truncate((word >> 16) & 0x1F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }

    // Logical (shifted register): sf opc 01010 shift N rm imm6 rn rd
    if ((word & 0x1F00_0000) == 0x0A00_0000) {
        return .{ .logical_reg = .{
            .sf = @truncate(word >> 31),
            .opc = @truncate((word >> 29) & 3),
            .invert = ((word >> 21) & 1) != 0,
            .shift = @enumFromInt(@as(u2, @truncate((word >> 22) & 3))),
            .shift_amt = @truncate((word >> 10) & 0x3F),
            .rm = @truncate((word >> 16) & 0x1F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }

    // Data-processing (2 source): UDIV / SDIV / LSLV / LSRV / ASRV / RORV
    if ((word & 0x5FE0_0000) == 0x1AC0_0000) {
        const opcode2: u6 = @truncate((word >> 10) & 0x3F);
        const sf: u1 = @truncate(word >> 31);
        const rm: u5 = @truncate((word >> 16) & 0x1F);
        const rn: u5 = @truncate((word >> 5) & 0x1F);
        const rd: u5 = @truncate(word & 0x1F);
        switch (opcode2) {
            0x02 => return .{ .mul_div = .{ .sf = sf, .kind = .udiv, .rm = rm, .ra = 31, .rn = rn, .rd = rd } },
            0x03 => return .{ .mul_div = .{ .sf = sf, .kind = .sdiv, .rm = rm, .ra = 31, .rn = rn, .rd = rd } },
            0x08 => return .{ .shift_reg = .{ .sf = sf, .kind = .lsl, .rm = rm, .rn = rn, .rd = rd } },
            0x09 => return .{ .shift_reg = .{ .sf = sf, .kind = .lsr, .rm = rm, .rn = rn, .rd = rd } },
            0x0A => return .{ .shift_reg = .{ .sf = sf, .kind = .asr, .rm = rm, .rn = rn, .rd = rd } },
            0x0B => return .{ .shift_reg = .{ .sf = sf, .kind = .ror, .rm = rm, .rn = rn, .rd = rd } },
            else => {},
        }
    }

    // MADD / MSUB (covers MUL when ra == 31): sf 0011011000 rm o0 ra rn rd
    if ((word & 0x7FE0_0000) == 0x1B00_0000) {
        return .{ .mul_div = .{
            .sf = @truncate(word >> 31),
            .kind = if (((word >> 15) & 1) != 0) .msub else .madd,
            .rm = @truncate((word >> 16) & 0x1F),
            .ra = @truncate((word >> 10) & 0x1F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }

    // Widening & high multiply: SMADDL / SMSUBL / UMADDL / UMSUBL / SMULH / UMULH
    if ((word & 0xFF00_0000) == 0x9B00_0000) {
        const op31: u3 = @truncate((word >> 21) & 7);
        const o0: u1 = @truncate((word >> 15) & 1);
        const kind_opt: ?@FieldType(@FieldType(A64Insn, "mul_wide"), "kind") = switch (op31) {
            1 => if (o0 == 0) .smaddl else .smsubl,
            5 => if (o0 == 0) .umaddl else .umsubl,
            2 => if (o0 == 0) .smulh else null,
            6 => if (o0 == 0) .umulh else null,
            else => null,
        };
        if (kind_opt) |k| {
            return .{ .mul_wide = .{
                .kind = k,
                .rm = @truncate((word >> 16) & 0x1F),
                .ra = @truncate((word >> 10) & 0x1F),
                .rn = @truncate((word >> 5) & 0x1F),
                .rd = @truncate(word & 0x1F),
            } };
        }
    }

    // ADC / ADCS / SBC / SBCS: sf op S 11010000 rm 000000 rn rd
    if ((word & 0x1FE0_FC00) == 0x1A00_0000) {
        return .{ .adc_sbc = .{
            .sf = @truncate(word >> 31),
            .is_sub = ((word >> 30) & 1) != 0,
            .set_flags = ((word >> 29) & 1) != 0,
            .rm = @truncate((word >> 16) & 0x1F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }

    // CCMP / CCMN (reg & imm): sf op 1 11010010 rm/imm5 cond is_imm 0 rn 0 nzcv
    if ((word & 0x3FE0_0410) == 0x3A40_0000) {
        return .{ .ccmp = .{
            .sf = @truncate(word >> 31),
            .is_cmn = ((word >> 30) & 1) == 0,
            .is_imm = ((word >> 11) & 1) != 0,
            .rm_or_imm = @truncate((word >> 16) & 0x1F),
            .cond = @truncate((word >> 12) & 0xF),
            .rn = @truncate((word >> 5) & 0x1F),
            .nzcv = @truncate(word & 0xF),
        } };
    }

    // Conditional select: CSEL / CSINC / CSINV / CSNEG
    if ((word & 0x1FE0_0800) == 0x1A80_0000) {
        return .{ .csel = .{
            .sf = @truncate(word >> 31),
            .is_inv = ((word >> 30) & 1) != 0,
            .is_inc = ((word >> 10) & 1) != 0,
            .cond = @truncate((word >> 12) & 0xF),
            .rm = @truncate((word >> 16) & 0x1F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }

    // Load/Store unsigned offset: size 111 0 01 opc imm12 rn rt
    if ((word & 0x3F00_0000) == 0x3900_0000) {
        const size: u2 = @truncate(word >> 30);
        const opc: u2 = @truncate((word >> 22) & 3);
        const width: u8 = @as(u8, 1) << size;
        const imm12: u32 = (word >> 10) & 0xFFF;
        return .{ .ldr_str_uoff = .{
            .is_load = opc != 0,
            .is_signed = opc >= 2,
            .width = width,
            .dst_64 = (size == 3) or (opc == 2),
            .offset = imm12 * width,
            .rn = @truncate((word >> 5) & 0x1F),
            .rt = @truncate(word & 0x1F),
        } };
    }

    // Load/Store register pair (LDP / STP / LDNP / STNP): opc 101 0 mode L imm7 rt2 rn rt
    if ((word & 0x3E00_0000) == 0x2800_0000) {
        const mode_raw: u2 = @truncate((word >> 23) & 3);
        const is_64 = (word >> 31) != 0;
        const scale: i32 = if (is_64) 8 else 4;
        const imm7: i32 = @intCast(sext(7, word >> 15));
        return .{ .ldp_stp = .{
            .is_load = ((word >> 22) & 1) != 0,
            .is_64 = is_64,
            .mode = if (mode_raw == 0) .signed_off else @enumFromInt(mode_raw),
            .offset = imm7 * scale,
            .rn = @truncate((word >> 5) & 0x1F),
            .rt = @truncate(word & 0x1F),
            .rt2 = @truncate((word >> 10) & 0x1F),
        } };
    }

    // SIMD/FP Load/Store unsigned offset: size 111 1 01 opc imm12 rn rt
    if ((word & 0x3F00_0000) == 0x3D00_0000) {
        const size: u2 = @truncate(word >> 30);
        const opc: u2 = @truncate((word >> 22) & 3);
        const is_q = (size == 0) and ((opc & 2) != 0);
        const width: u8 = if (is_q) 16 else (@as(u8, 1) << size);
        const imm12: u32 = (word >> 10) & 0xFFF;
        return .{ .fp_ldr_str_uoff = .{
            .is_load = (opc & 1) != 0,
            .width = width,
            .offset = imm12 * width,
            .rn = @truncate((word >> 5) & 0x1F),
            .rt = @truncate(word & 0x1F),
        } };
    }

    // SIMD/FP Load/Store imm9 (unscaled / pre / post): size 111 1 00 opc 0 imm9 mode rn rt
    if ((word & 0x3F20_0000) == 0x3C00_0000) {
        const mode_bits: u2 = @truncate((word >> 10) & 3);
        if (mode_bits == 0 or mode_bits == 1 or mode_bits == 3) {
            const size: u2 = @truncate(word >> 30);
            const opc: u2 = @truncate((word >> 22) & 3);
            const is_q = (size == 0) and ((opc & 2) != 0);
            const width: u8 = if (is_q) 16 else (@as(u8, 1) << size);
            return .{ .fp_ldr_str_imm9 = .{
                .is_load = (opc & 1) != 0,
                .width = width,
                .mode = @enumFromInt(mode_bits),
                .offset = @intCast(sext(9, word >> 12)),
                .rn = @truncate((word >> 5) & 0x1F),
                .rt = @truncate(word & 0x1F),
            } };
        }
    }

    // SIMD/FP Load/Store register offset: size 111 1 00 opc 1 rm option S 10 rn rt
    if ((word & 0x3F20_0C00) == 0x3C20_0800) {
        const size: u2 = @truncate(word >> 30);
        const opc: u2 = @truncate((word >> 22) & 3);
        const is_q = (size == 0) and ((opc & 2) != 0);
        const width: u8 = if (is_q) 16 else (@as(u8, 1) << size);
        const s_bit: u1 = @truncate((word >> 12) & 1);
        const shift: u3 = if (s_bit == 1) (if (is_q) 4 else @as(u3, size)) else 0;
        return .{ .fp_ldr_str_reg = .{
            .is_load = (opc & 1) != 0,
            .width = width,
            .option = @truncate((word >> 13) & 7),
            .scale_shift = shift,
            .rm = @truncate((word >> 16) & 0x1F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rt = @truncate(word & 0x1F),
        } };
    }

    // SIMD/FP Load/Store pair (LDP / STP / LDNP / STNP S/D/Q): opc 101 1 mode L imm7 rt2 rn rt
    if ((word & 0x3E00_0000) == 0x2C00_0000) {
        const mode_raw: u2 = @truncate((word >> 23) & 3);
        const opc: u2 = @truncate(word >> 30);
        if (opc <= 2) {
            const width: u8 = @as(u8, 4) << opc;
            const imm7: i32 = @intCast(sext(7, word >> 15));
            return .{ .fp_ldp_stp = .{
                .is_load = ((word >> 22) & 1) != 0,
                .width = width,
                .mode = if (mode_raw == 0) .signed_off else @enumFromInt(mode_raw),
                .offset = imm7 * @as(i32, width),
                .rn = @truncate((word >> 5) & 0x1F),
                .rt = @truncate(word & 0x1F),
                .rt2 = @truncate((word >> 10) & 0x1F),
            } };
        }
    }

    // Scalar FP 2-source: FMUL / FDIV / FADD / FSUB / FMAX / FMIN
    if ((word & 0xFF20_0C00) == 0x1E20_0800) {
        const ftype: u2 = @truncate((word >> 22) & 3);
        const opcode: u4 = @truncate((word >> 12) & 0xF);
        if (ftype <= 1 and opcode <= 5) {
            return .{ .fp_binop = .{
                .is_f64 = (ftype == 1),
                .kind = @enumFromInt(@as(u3, @truncate(opcode))),
                .rm = @truncate((word >> 16) & 0x1F),
                .rn = @truncate((word >> 5) & 0x1F),
                .rd = @truncate(word & 0x1F),
            } };
        }
    }

    // Scalar FP 1-source: FMOV / FABS / FNEG / FSQRT / FCVT / FRINT{N,P,M,Z,A}
    if ((word & 0xFF20_7C00) == 0x1E20_4000) {
        const ftype: u2 = @truncate((word >> 22) & 3);
        const opcode: u6 = @truncate((word >> 15) & 0x3F);
        if (ftype <= 1 and (opcode <= 5 or (opcode >= 8 and opcode <= 12))) {
            return .{ .fp_unop = .{
                .is_f64 = (ftype == 1),
                .kind = @enumFromInt(@as(u4, @truncate(opcode))),
                .rn = @truncate((word >> 5) & 0x1F),
                .rd = @truncate(word & 0x1F),
            } };
        }
    }

    // Scalar FP Compare: FCMP / FCMPE
    if ((word & 0xFF20_FC07) == 0x1E20_2000) {
        const ftype: u2 = @truncate((word >> 22) & 3);
        if (ftype <= 1) {
            return .{ .fp_cmp = .{
                .is_f64 = (ftype == 1),
                .is_zero = ((word >> 3) & 1) != 0,
                .rm = @truncate((word >> 16) & 0x1F),
                .rn = @truncate((word >> 5) & 0x1F),
            } };
        }
    }

    // Scalar FP Conditional Select: FCSEL
    if ((word & 0xFF20_0C00) == 0x1E20_0C00) {
        const ftype: u2 = @truncate((word >> 22) & 3);
        if (ftype <= 1) {
            return .{ .fp_csel = .{
                .is_f64 = (ftype == 1),
                .cond = @truncate((word >> 12) & 0xF),
                .rm = @truncate((word >> 16) & 0x1F),
                .rn = @truncate((word >> 5) & 0x1F),
                .rd = @truncate(word & 0x1F),
            } };
        }
    }

    // Scalar FP <-> Integer Convert & Move: SCVTF / UCVTF / FCVTZS / FCVTZU / FMOV
    if ((word & 0x7F20_FC00) == 0x1E20_0000) {
        const sf: u1 = @truncate(word >> 31);
        const ftype: u2 = @truncate((word >> 22) & 3);
        const rmode: u2 = @truncate((word >> 19) & 3);
        const opcode: u3 = @truncate((word >> 16) & 7);
        if (ftype <= 1) {
            const kind_opt: ?@FieldType(@FieldType(A64Insn, "fp_int_cvt"), "kind") =
                if (rmode == 0 and opcode == 2) .scvtf else if (rmode == 0 and opcode == 3) .ucvtf else if (rmode == 3 and opcode == 0) .fcvtzs else if (rmode == 3 and opcode == 1) .fcvtzu else if (rmode == 0 and opcode == 6) .fmov_to_gpr else if (rmode == 0 and opcode == 7) .fmov_to_fp else null;
            if (kind_opt) |k| {
                return .{ .fp_int_cvt = .{
                    .sf = sf,
                    .is_f64 = (ftype == 1),
                    .kind = k,
                    .rn = @truncate((word >> 5) & 0x1F),
                    .rd = @truncate(word & 0x1F),
                } };
            }
        }
    }

    // Scalar FP 3-source: FMADD / FMSUB
    if ((word & 0xFFA0_0000) == 0x1F00_0000) {
        const ftype: u2 = @truncate((word >> 22) & 3);
        if (ftype <= 1) {
            return .{ .fp_madd = .{
                .is_f64 = (ftype == 1),
                .is_sub = ((word >> 15) & 1) != 0,
                .rm = @truncate((word >> 16) & 0x1F),
                .ra = @truncate((word >> 10) & 0x1F),
                .rn = @truncate((word >> 5) & 0x1F),
                .rd = @truncate(word & 0x1F),
            } };
        }
    }

    // NEON Bitwise: AND / BIC / ORR (MOV) / ORN / EOR
    if ((word & 0x9F20_FC00) == 0x0E20_1C00) {
        const q: u1 = @truncate((word >> 30) & 1);
        const u_bit: u1 = @truncate((word >> 29) & 1);
        const size: u2 = @truncate((word >> 22) & 3);
        const kind_opt: ?@FieldType(@FieldType(A64Insn, "neon_bitwise"), "kind") =
            if (u_bit == 0 and size == 0) .bit_and else if (u_bit == 0 and size == 1) .bic else if (u_bit == 0 and size == 2) .orr else if (u_bit == 0 and size == 3) .orn else if (u_bit == 1 and size == 0) .eor else null;
        if (kind_opt) |k| {
            return .{ .neon_bitwise = .{
                .is_128 = (q == 1),
                .kind = k,
                .rm = @truncate((word >> 16) & 0x1F),
                .rn = @truncate((word >> 5) & 0x1F),
                .rd = @truncate(word & 0x1F),
            } };
        }
    }

    // NEON ADD / SUB / CMEQ (vector)
    if ((word & 0xBF20_FC00) == 0x0E20_8400) {
        return .{ .neon_arith = .{
            .is_128 = ((word >> 30) & 1) != 0,
            .size = @truncate((word >> 22) & 3),
            .kind = .add,
            .rm = @truncate((word >> 16) & 0x1F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }
    if ((word & 0xBF20_FC00) == 0x2E20_8400) {
        return .{ .neon_arith = .{
            .is_128 = ((word >> 30) & 1) != 0,
            .size = @truncate((word >> 22) & 3),
            .kind = .sub,
            .rm = @truncate((word >> 16) & 0x1F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }
    if ((word & 0xBF20_FC00) == 0x2E20_8C00) {
        return .{ .neon_arith = .{
            .is_128 = ((word >> 30) & 1) != 0,
            .size = @truncate((word >> 22) & 3),
            .kind = .cmeq,
            .rm = @truncate((word >> 16) & 0x1F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }
    if ((word & 0xBF3F_FC00) == 0x0E20_9800) {
        return .{ .neon_arith = .{
            .is_128 = ((word >> 30) & 1) != 0,
            .size = @truncate((word >> 22) & 3),
            .kind = .cmeq_zero,
            .rm = 0,
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }

    // NEON DUP (general) & UMOV
    if ((word & 0xBFE0_FC00) == 0x0E00_0C00 or (word & 0xBFE0_FC00) == 0x0E00_3C00) {
        return .{ .neon_dup_umov = .{
            .is_128 = ((word >> 30) & 1) != 0,
            .is_umov = ((word >> 12) & 3) == 3,
            .imm5 = @truncate((word >> 16) & 0x1F),
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }

    // NEON MOVI (8-bit splat cmode=1110 op=0, or 64-bit byte-mask cmode=1110 op=1)
    if ((word & 0x9FF8_FC00) == 0x0F00_E400) {
        const abc: u8 = @truncate((word >> 16) & 7);
        const defgh: u8 = @truncate((word >> 5) & 0x1F);
        return .{ .neon_movi = .{
            .is_128 = ((word >> 30) & 1) != 0,
            .is_64_mask = ((word >> 29) & 1) != 0,
            .imm8 = (abc << 5) | defgh,
            .rd = @truncate(word & 0x1F),
        } };
    }

    // NEON UMINV / UMAXV (across vector)
    if ((word & 0xBF3F_FC00) == 0x2E31_A800 or (word & 0xBF3F_FC00) == 0x2E30_A800) {
        return .{ .neon_across = .{
            .is_128 = ((word >> 30) & 1) != 0,
            .size = @truncate((word >> 22) & 3),
            .is_min = ((word >> 16) & 1) != 0,
            .rn = @truncate((word >> 5) & 0x1F),
            .rd = @truncate(word & 0x1F),
        } };
    }

    return .{ .unknown = word };
}

test "A64 decoder decodes ALU, branches, loads/stores, and SVC accurately" {
    const a64 = @import("../../backend/aarch64.zig");
    const add_w = a64.encodeAddImm(1, .x0, .x1, 42);
    const d1 = decode(add_w);
    try std.testing.expectEqual(@as(u32, 42), d1.add_sub_imm.imm);
    try std.testing.expectEqual(@as(u5, 0), d1.add_sub_imm.rd);
    try std.testing.expectEqual(@as(u5, 1), d1.add_sub_imm.rn);

    const svc_w: u32 = 0xD400_0001; // svc #0
    try std.testing.expectEqual(@as(u16, 0), decode(svc_w).svc.imm16);

    const ldr_w = a64.encodeLdrUoff64(.x2, .sp_xzr, 3);
    const d3 = decode(ldr_w);
    try std.testing.expect(d3.ldr_str_uoff.is_load);
    try std.testing.expectEqual(@as(u32, 24), d3.ldr_str_uoff.offset);

    // Logical immediate: `and x0, x1, #0xFF` -> sf=1, opc=0, N=1, immr=0, imms=7
    try std.testing.expectEqual(@as(?u64, 0xFF), decodeBitmask(1, 1, 7, 0));
    try std.testing.expectEqual(@as(?u64, 0xFFFF_FFFF_FFFF_F000), decodeBitmask(1, 1, 51, 52));

    // Bitfield: `lsr x0, x1, #16` = UBFM x0, x1, #16, #63 = 0xD350FC20
    const d_bf = decode(0xD350_FC20);
    try std.testing.expectEqual(@as(u2, 2), d_bf.bitfield.opc);
    try std.testing.expectEqual(@as(u6, 16), d_bf.bitfield.immr);
    try std.testing.expectEqual(@as(u6, 63), d_bf.bitfield.imms);

    // Pre-index store: `str x19, [sp, #-16]!` = 0xF81F0FF3
    const d_pre = decode(0xF81F_0FF3);
    try std.testing.expect(!d_pre.ldr_str_imm9.is_load);
    try std.testing.expectEqual(@as(i32, -16), d_pre.ldr_str_imm9.offset);
}
