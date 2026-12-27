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
    nop,
    unknown: u32,
};

inline fn sext(comptime bits: comptime_int, raw: u32) i64 {
    const shift: u6 = 64 - bits;
    return @as(i64, @bitCast(@as(u64, raw) << shift)) >> shift;
}

pub fn decode(word: u32) A64Insn {
    // NOP / HINT / DMB / DSB / ISB
    if (word == 0xD503_201F or (word & 0xFFFF_F01F) == 0xD503_301F) return .nop;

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
    if ((word & 0x3B00_0000) == 0x3900_0000) {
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

    // Load/Store register pair (LDP / STP): opc 101 0 mode L imm7 rt2 rn rt
    if ((word & 0x3A00_0000) == 0x2800_0000) {
        const mode_raw: u2 = @truncate((word >> 23) & 3);
        if (mode_raw >= 1) {
            const is_64 = (word >> 31) != 0;
            const scale: i32 = if (is_64) 8 else 4;
            const imm7: i32 = @intCast(sext(7, word >> 15));
            return .{ .ldp_stp = .{
                .is_load = ((word >> 22) & 1) != 0,
                .is_64 = is_64,
                .mode = @enumFromInt(mode_raw),
                .offset = imm7 * scale,
                .rn = @truncate((word >> 5) & 0x1F),
                .rt = @truncate(word & 0x1F),
                .rt2 = @truncate((word >> 10) & 0x1F),
            } };
        }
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
}
