//! AArch64 (A64) basic-block lifter into the SSA Runtime Kernel (`IrFunc`) and
//! ELF64 AArch64 loader over `Sv48Mmu` + `SoftTlb`.
//! Zero relocations; backed by concrete `*PalArena`.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const errors = @import("../../core/errors.zig");
const op_mod = @import("../../ir/opcode.zig");
const func_mod = @import("../../ir/func.zig");
const soft_tlb = @import("../../mem/soft_tlb.zig");
const sv48 = @import("../../mem/sv48_mmu.zig");
const decoder = @import("decoder.zig");

const ValueId = op_mod.ValueId;
const BlockId = op_mod.BlockId;
const Opcode = op_mod.Opcode;

/// Guest AArch64 architectural register file stored in `InterpEnv.globals[0..38]`
/// so lifted `IrFunc`s access registers via `global_get`/`global_set` in both
/// the Cold Interpreter and the Dynamic Despatch Lowering JIT.
pub const CpuSlots = struct {
    pub const X0: u32 = 0; // x0..x30 -> slots 0..30
    pub const SP: u32 = 31;
    pub const PC: u32 = 32;
    pub const NF: u32 = 33;
    pub const ZF: u32 = 34;
    pub const CF: u32 = 35;
    pub const VF: u32 = 36;
    pub const TPIDR_EL0: u32 = 37;
    pub const TOTAL_SLOTS: usize = 38;
};

pub const MAX_BLOCK_INSNS: usize = 64;

fn emitReadReg(arena: *arena_mod.PalArena, f: *func_mod.IrFunc, blk: BlockId, reg: u5, allow_sp: bool) ?ValueId {
    if (reg == 31) {
        if (allow_sp) {
            return f.appendInst(arena, blk, .{ .op = .global_get, .ty = .i64, .flags = Opcode.global_get.defaultFlags(), .aux = CpuSlots.SP });
        }
        return f.emitConstI64(arena, blk, 0);
    }
    return f.appendInst(arena, blk, .{ .op = .global_get, .ty = .i64, .flags = Opcode.global_get.defaultFlags(), .aux = reg });
}

fn emitWriteReg(arena: *arena_mod.PalArena, f: *func_mod.IrFunc, blk: BlockId, reg: u5, val: ValueId, sf: u1, allow_sp: bool) bool {
    if (reg == 31 and !allow_sp) return true;
    var v = val;
    if (sf == 0) {
        const mask = f.emitConstI64(arena, blk, 0xFFFF_FFFF) orelse return false;
        v = f.emitBinary(arena, blk, .bit_and, .i64, v, mask) orelse return false;
    }
    const slot: u32 = if (reg == 31) CpuSlots.SP else reg;
    return f.appendInst(arena, blk, .{
        .op = .global_set,
        .ty = .void,
        .flags = Opcode.global_set.defaultFlags(),
        .arg0 = v,
        .aux = slot,
    }) != null;
}

fn emitGetSlot(arena: *arena_mod.PalArena, f: *func_mod.IrFunc, blk: BlockId, slot: u32) ?ValueId {
    return f.appendInst(arena, blk, .{ .op = .global_get, .ty = .i64, .flags = Opcode.global_get.defaultFlags(), .aux = slot });
}

fn emitSetSlot(arena: *arena_mod.PalArena, f: *func_mod.IrFunc, blk: BlockId, slot: u32, val: ValueId) bool {
    return f.appendInst(arena, blk, .{ .op = .global_set, .ty = .void, .flags = Opcode.global_set.defaultFlags(), .arg0 = val, .aux = slot }) != null;
}

fn emitUpdateFlagsAddSub(
    arena: *arena_mod.PalArena,
    f: *func_mod.IrFunc,
    blk: BlockId,
    sf: u1,
    is_sub: bool,
    lhs: ValueId,
    rhs: ValueId,
    res: ValueId,
) bool {
    // Mask to 32 bits if sf == 0.
    var l = lhs;
    var r = rhs;
    var d = res;
    if (sf == 0) {
        const m = f.emitConstI64(arena, blk, 0xFFFF_FFFF) orelse return false;
        l = f.emitBinary(arena, blk, .bit_and, .i64, l, m) orelse return false;
        r = f.emitBinary(arena, blk, .bit_and, .i64, r, m) orelse return false;
        d = f.emitBinary(arena, blk, .bit_and, .i64, d, m) orelse return false;
    }
    const zero = f.emitConstI64(arena, blk, 0) orelse return false;
    const zf_i32 = f.emitBinary(arena, blk, .icmp_eq, .i32, d, zero) orelse return false;
    const zf = f.appendInst(arena, blk, .{ .op = .zext, .ty = .i64, .flags = Opcode.zext.defaultFlags(), .arg0 = zf_i32 }) orelse return false;

    const sign_shift = f.emitConstI64(arena, blk, if (sf == 1) 63 else 31) orelse return false;
    const nf = f.emitBinary(arena, blk, .shr_u, .i64, d, sign_shift) orelse return false;

    // Carry: for sub, CF = (lhs >=u rhs); for add, CF = (res <u lhs).
    const cf_i32 = if (is_sub)
        f.emitBinary(arena, blk, .icmp_uge, .i32, l, r) orelse return false
    else
        f.emitBinary(arena, blk, .icmp_ult, .i32, d, l) orelse return false;
    const cf = f.appendInst(arena, blk, .{ .op = .zext, .ty = .i64, .flags = Opcode.zext.defaultFlags(), .arg0 = cf_i32 }) orelse return false;

    // Overflow:
    //   sub: ((lhs ^ rhs) & (lhs ^ res)) >> (bits-1)
    //   add: (~(lhs ^ rhs) & (lhs ^ res)) >> (bits-1)
    const lr_xor = f.emitBinary(arena, blk, .bit_xor, .i64, l, r) orelse return false;
    const ld_xor = f.emitBinary(arena, blk, .bit_xor, .i64, l, d) orelse return false;
    const vf_raw = if (is_sub)
        f.emitBinary(arena, blk, .bit_and, .i64, lr_xor, ld_xor) orelse return false
    else blk_add: {
        const all1 = f.emitConstI64(arena, blk, -1) orelse return false;
        const n_lr = f.emitBinary(arena, blk, .bit_xor, .i64, lr_xor, all1) orelse return false;
        break :blk_add f.emitBinary(arena, blk, .bit_and, .i64, n_lr, ld_xor) orelse return false;
    };
    const vf = f.emitBinary(arena, blk, .shr_u, .i64, vf_raw, sign_shift) orelse return false;

    return emitSetSlot(arena, f, blk, CpuSlots.NF, nf) and
        emitSetSlot(arena, f, blk, CpuSlots.ZF, zf) and
        emitSetSlot(arena, f, blk, CpuSlots.CF, cf) and
        emitSetSlot(arena, f, blk, CpuSlots.VF, vf);
}

fn emitEvalCond(arena: *arena_mod.PalArena, f: *func_mod.IrFunc, blk: BlockId, cond: u4) ?ValueId {
    const base = cond >> 1;
    const invert = (cond & 1) != 0;
    const one = f.emitConstI64(arena, blk, 1) orelse return null;
    const c_val: ValueId = switch (base) {
        0 => emitGetSlot(arena, f, blk, CpuSlots.ZF) orelse return null, // eq / ne
        1 => emitGetSlot(arena, f, blk, CpuSlots.CF) orelse return null, // cs / cc
        2 => emitGetSlot(arena, f, blk, CpuSlots.NF) orelse return null, // mi / pl
        3 => emitGetSlot(arena, f, blk, CpuSlots.VF) orelse return null, // vs / vc
        4 => blk_hi: { // hi: C==1 && Z==0
            const cf = emitGetSlot(arena, f, blk, CpuSlots.CF) orelse return null;
            const zf = emitGetSlot(arena, f, blk, CpuSlots.ZF) orelse return null;
            const nz = f.emitBinary(arena, blk, .bit_xor, .i64, zf, one) orelse return null;
            break :blk_hi f.emitBinary(arena, blk, .bit_and, .i64, cf, nz) orelse return null;
        },
        5 => blk_ge: { // ge: N == V
            const nf = emitGetSlot(arena, f, blk, CpuSlots.NF) orelse return null;
            const vf = emitGetSlot(arena, f, blk, CpuSlots.VF) orelse return null;
            const neq = f.emitBinary(arena, blk, .bit_xor, .i64, nf, vf) orelse return null;
            break :blk_ge f.emitBinary(arena, blk, .bit_xor, .i64, neq, one) orelse return null;
        },
        6 => blk_gt: { // gt: Z==0 && N==V
            const nf = emitGetSlot(arena, f, blk, CpuSlots.NF) orelse return null;
            const vf = emitGetSlot(arena, f, blk, CpuSlots.VF) orelse return null;
            const zf = emitGetSlot(arena, f, blk, CpuSlots.ZF) orelse return null;
            const neq = f.emitBinary(arena, blk, .bit_xor, .i64, nf, vf) orelse return null;
            const eq = f.emitBinary(arena, blk, .bit_xor, .i64, neq, one) orelse return null;
            const nz = f.emitBinary(arena, blk, .bit_xor, .i64, zf, one) orelse return null;
            break :blk_gt f.emitBinary(arena, blk, .bit_and, .i64, eq, nz) orelse return null;
        },
        else => one, // al / nv
    };
    const final64 = if (invert and base != 7)
        (f.emitBinary(arena, blk, .bit_xor, .i64, c_val, one) orelse return null)
    else
        c_val;
    return f.appendInst(arena, blk, .{ .op = .trunc, .ty = .i32, .flags = Opcode.trunc.defaultFlags(), .arg0 = final64 });
}

fn emitApplyShift(arena: *arena_mod.PalArena, f: *func_mod.IrFunc, blk: BlockId, val: ValueId, kind: decoder.ShiftKind, amt: u6, sf: u1) ?ValueId {
    if (amt == 0) return val;
    const c = f.emitConstI64(arena, blk, amt) orelse return null;
    if (sf == 0) {
        const v32 = f.appendInst(arena, blk, .{ .op = .trunc, .ty = .i32, .flags = Opcode.trunc.defaultFlags(), .arg0 = val }) orelse return null;
        const c32 = f.emitConstI32(arena, blk, amt) orelse return null;
        const op: Opcode = switch (kind) {
            .lsl => .shl,
            .lsr => .shr_u,
            .asr => .shr_s,
            .ror => .rotr,
        };
        const r32 = f.emitBinary(arena, blk, op, .i32, v32, c32) orelse return null;
        return f.appendInst(arena, blk, .{ .op = .zext, .ty = .i64, .flags = Opcode.zext.defaultFlags(), .arg0 = r32 });
    }
    const op: Opcode = switch (kind) {
        .lsl => .shl,
        .lsr => .shr_u,
        .asr => .shr_s,
        .ror => .rotr,
    };
    return f.emitBinary(arena, blk, op, .i64, val, c);
}

fn emitExtend(arena: *arena_mod.PalArena, f: *func_mod.IrFunc, blk: BlockId, val: ValueId, option: u3, shift_amt: u3) ?ValueId {
    var v: ValueId = switch (option) {
        0 => blk_0: { // UXTB
            const m = f.emitConstI64(arena, blk, 0xFF) orelse return null;
            break :blk_0 f.emitBinary(arena, blk, .bit_and, .i64, val, m) orelse return null;
        },
        1 => blk_1: { // UXTH
            const m = f.emitConstI64(arena, blk, 0xFFFF) orelse return null;
            break :blk_1 f.emitBinary(arena, blk, .bit_and, .i64, val, m) orelse return null;
        },
        2 => blk_2: { // UXTW
            const m = f.emitConstI64(arena, blk, 0xFFFF_FFFF) orelse return null;
            break :blk_2 f.emitBinary(arena, blk, .bit_and, .i64, val, m) orelse return null;
        },
        3 => val, // UXTX
        4 => f.appendInst(arena, blk, .{ .op = .extend8_s, .ty = .i64, .flags = Opcode.extend8_s.defaultFlags(), .arg0 = val }) orelse return null,
        5 => f.appendInst(arena, blk, .{ .op = .extend16_s, .ty = .i64, .flags = Opcode.extend16_s.defaultFlags(), .arg0 = val }) orelse return null,
        6 => f.appendInst(arena, blk, .{ .op = .extend32_s, .ty = .i64, .flags = Opcode.extend32_s.defaultFlags(), .arg0 = val }) orelse return null,
        7 => val, // SXTX
    };
    if (shift_amt > 0) {
        const sh = f.emitConstI64(arena, blk, shift_amt) orelse return null;
        v = f.emitBinary(arena, blk, .shl, .i64, v, sh) orelse return null;
    }
    return v;
}

/// Lifts a single AArch64 basic block starting at `start_pc` from `mmu` into
/// `out_func` (which takes 0 params and returns the next guest `pc` as `i64`).
pub fn liftBasicBlock(
    arena: *arena_mod.PalArena,
    mmu: *sv48.AddressSpace,
    phys: *sv48.PhysAlloc,
    tlb: *soft_tlb.SoftTlb,
    start_pc: u64,
    out_func: *func_mod.IrFunc,
) errors.VmError {
    out_func.* = .{
        .id = @truncate(start_pc >> 2),
        .param_count = 0,
        .local_count = 0,
        .result_type = .i64,
    };
    const b0 = out_func.createBlock(arena) orelse return .out_of_memory;
    _ = out_func.emitSafepointPoll(arena, b0) orelse return .out_of_memory;

    var cur_pc = start_pc;
    var count: usize = 0;

    while (count < MAX_BLOCK_INSNS) : (count += 1) {
        var raw_insn: [4]u8 = undefined;
        const haddr = tlb.lookup(cur_pc, .exec) orelse
            mmu.resolveFault(phys, tlb, cur_pc, .exec) orelse
            return .tlb_fault;
        const p: [*]const u8 = @ptrFromInt(@as(usize, @intCast(haddr)));
        @memcpy(&raw_insn, p[0..4]);
        const word = std.mem.readInt(u32, &raw_insn, .little);
        const insn = decoder.decode(word);
        const next_pc = cur_pc + 4;

        switch (insn) {
            .nop => {},
            .add_sub_imm => |d| {
                const rn = emitReadReg(arena, out_func, b0, d.rn, true) orelse return .out_of_memory;
                const imm = out_func.emitConstI64(arena, b0, d.imm) orelse return .out_of_memory;
                const op: Opcode = if (d.is_sub) .sub else .add;
                const res = out_func.emitBinary(arena, b0, op, .i64, rn, imm) orelse return .out_of_memory;
                if (d.set_flags) {
                    if (!emitUpdateFlagsAddSub(arena, out_func, b0, d.sf, d.is_sub, rn, imm, res)) return .out_of_memory;
                }
                if (!emitWriteReg(arena, out_func, b0, d.rd, res, d.sf, !d.set_flags)) return .out_of_memory;
            },
            .add_sub_reg => |d| {
                const rn = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                const rm0 = emitReadReg(arena, out_func, b0, d.rm, false) orelse return .out_of_memory;
                const rm = emitApplyShift(arena, out_func, b0, rm0, d.shift, d.shift_amt, d.sf) orelse return .out_of_memory;
                const op: Opcode = if (d.is_sub) .sub else .add;
                const res = out_func.emitBinary(arena, b0, op, .i64, rn, rm) orelse return .out_of_memory;
                if (d.set_flags) {
                    if (!emitUpdateFlagsAddSub(arena, out_func, b0, d.sf, d.is_sub, rn, rm, res)) return .out_of_memory;
                }
                if (!emitWriteReg(arena, out_func, b0, d.rd, res, d.sf, false)) return .out_of_memory;
            },
            .logical_reg => |d| {
                const rn = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                const rm0 = emitReadReg(arena, out_func, b0, d.rm, false) orelse return .out_of_memory;
                var rm = emitApplyShift(arena, out_func, b0, rm0, d.shift, d.shift_amt, d.sf) orelse return .out_of_memory;
                if (d.invert) {
                    const all1 = out_func.emitConstI64(arena, b0, -1) orelse return .out_of_memory;
                    rm = out_func.emitBinary(arena, b0, .bit_xor, .i64, rm, all1) orelse return .out_of_memory;
                }
                const op: Opcode = switch (d.opc) {
                    0, 3 => .bit_and,
                    1 => .bit_or,
                    2 => .bit_xor,
                };
                const res = out_func.emitBinary(arena, b0, op, .i64, rn, rm) orelse return .out_of_memory;
                if (d.opc == 3) {
                    const zero = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                    if (!emitUpdateFlagsAddSub(arena, out_func, b0, d.sf, false, res, zero, res)) return .out_of_memory;
                }
                if (!emitWriteReg(arena, out_func, b0, d.rd, res, d.sf, false)) return .out_of_memory;
            },
            .logical_imm => |d| {
                const rn = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                const imm = out_func.emitConstI64(arena, b0, @bitCast(d.imm)) orelse return .out_of_memory;
                const op: Opcode = switch (d.opc) {
                    0, 3 => .bit_and,
                    1 => .bit_or,
                    2 => .bit_xor,
                };
                const res = out_func.emitBinary(arena, b0, op, .i64, rn, imm) orelse return .out_of_memory;
                if (d.opc == 3) {
                    const zero = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                    if (!emitUpdateFlagsAddSub(arena, out_func, b0, d.sf, false, res, zero, res)) return .out_of_memory;
                }
                if (!emitWriteReg(arena, out_func, b0, d.rd, res, d.sf, d.opc != 3)) return .out_of_memory;
            },
            .add_sub_ext => |d| {
                const rn = emitReadReg(arena, out_func, b0, d.rn, true) orelse return .out_of_memory;
                const rm0 = emitReadReg(arena, out_func, b0, d.rm, false) orelse return .out_of_memory;
                const rm = emitExtend(arena, out_func, b0, rm0, d.option, d.shift_amt) orelse return .out_of_memory;
                const op: Opcode = if (d.is_sub) .sub else .add;
                const res = out_func.emitBinary(arena, b0, op, .i64, rn, rm) orelse return .out_of_memory;
                if (d.set_flags) {
                    if (!emitUpdateFlagsAddSub(arena, out_func, b0, d.sf, d.is_sub, rn, rm, res)) return .out_of_memory;
                }
                if (!emitWriteReg(arena, out_func, b0, d.rd, res, d.sf, !d.set_flags)) return .out_of_memory;
            },
            .bitfield => |d| {
                const bits: u7 = if (d.sf == 1) 64 else 32;
                const rn = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                const r: u7 = d.immr;
                const s: u7 = d.imms;
                var res: ValueId = undefined;
                if (s >= r) {
                    // Extract bits [r .. s] (width = s - r + 1), shifted right by r.
                    const width: u7 = s - r + 1;
                    var shifted = rn;
                    if (r > 0) {
                        const rc = out_func.emitConstI64(arena, b0, r) orelse return .out_of_memory;
                        shifted = out_func.emitBinary(arena, b0, .shr_u, .i64, rn, rc) orelse return .out_of_memory;
                    }
                    const wmask: u64 = if (width >= 64) ~@as(u64, 0) else ((@as(u64, 1) << @as(u6, @truncate(width))) - 1);
                    if (d.opc == 2) { // UBFM
                        const mc = out_func.emitConstI64(arena, b0, @bitCast(wmask)) orelse return .out_of_memory;
                        res = out_func.emitBinary(arena, b0, .bit_and, .i64, shifted, mc) orelse return .out_of_memory;
                    } else if (d.opc == 0) { // SBFM
                        const shl_amt: u6 = @truncate(64 - width);
                        const sc = out_func.emitConstI64(arena, b0, shl_amt) orelse return .out_of_memory;
                        const up = out_func.emitBinary(arena, b0, .shl, .i64, shifted, sc) orelse return .out_of_memory;
                        res = out_func.emitBinary(arena, b0, .shr_s, .i64, up, sc) orelse return .out_of_memory;
                    } else { // BFM: insert into rd
                        const cur = emitReadReg(arena, out_func, b0, d.rd, false) orelse return .out_of_memory;
                        const mc = out_func.emitConstI64(arena, b0, @bitCast(wmask)) orelse return .out_of_memory;
                        const nmc = out_func.emitConstI64(arena, b0, @bitCast(~wmask)) orelse return .out_of_memory;
                        const lo = out_func.emitBinary(arena, b0, .bit_and, .i64, shifted, mc) orelse return .out_of_memory;
                        const hi = out_func.emitBinary(arena, b0, .bit_and, .i64, cur, nmc) orelse return .out_of_memory;
                        res = out_func.emitBinary(arena, b0, .bit_or, .i64, hi, lo) orelse return .out_of_memory;
                    }
                } else {
                    // Left-shift insert: width = s + 1, lshift = bits - r.
                    const width: u7 = s + 1;
                    const lshift: u7 = bits - r;
                    const wmask: u64 = if (width >= 64) ~@as(u64, 0) else ((@as(u64, 1) << @as(u6, @truncate(width))) - 1);
                    const mc = out_func.emitConstI64(arena, b0, @bitCast(wmask)) orelse return .out_of_memory;
                    const masked = out_func.emitBinary(arena, b0, .bit_and, .i64, rn, mc) orelse return .out_of_memory;
                    const lsc = out_func.emitConstI64(arena, b0, lshift) orelse return .out_of_memory;
                    const shifted = out_func.emitBinary(arena, b0, .shl, .i64, masked, lsc) orelse return .out_of_memory;
                    if (d.opc == 2) {
                        res = shifted;
                    } else if (d.opc == 0) {
                        const top_sh: u6 = @truncate(64 - (lshift + width));
                        if (top_sh == 0) {
                            res = shifted;
                        } else {
                            const tsc = out_func.emitConstI64(arena, b0, top_sh) orelse return .out_of_memory;
                            const up = out_func.emitBinary(arena, b0, .shl, .i64, shifted, tsc) orelse return .out_of_memory;
                            res = out_func.emitBinary(arena, b0, .shr_s, .i64, up, tsc) orelse return .out_of_memory;
                        }
                    } else {
                        const cur = emitReadReg(arena, out_func, b0, d.rd, false) orelse return .out_of_memory;
                        const ins_mask: u64 = wmask << @as(u6, @truncate(lshift));
                        const nmc = out_func.emitConstI64(arena, b0, @bitCast(~ins_mask)) orelse return .out_of_memory;
                        const cleared = out_func.emitBinary(arena, b0, .bit_and, .i64, cur, nmc) orelse return .out_of_memory;
                        res = out_func.emitBinary(arena, b0, .bit_or, .i64, cleared, shifted) orelse return .out_of_memory;
                    }
                }
                if (!emitWriteReg(arena, out_func, b0, d.rd, res, d.sf, false)) return .out_of_memory;
            },
            .extr => |d| {
                const rn = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                const rm = emitReadReg(arena, out_func, b0, d.rm, false) orelse return .out_of_memory;
                const bits: u7 = if (d.sf == 1) 64 else 32;
                const sh: u7 = d.imms;
                const res: ValueId = if (sh == 0) rm else blk_e: {
                    const rc = out_func.emitConstI64(arena, b0, sh) orelse return .out_of_memory;
                    const lc = out_func.emitConstI64(arena, b0, bits - sh) orelse return .out_of_memory;
                    const lo = out_func.emitBinary(arena, b0, .shr_u, .i64, rm, rc) orelse return .out_of_memory;
                    const hi = out_func.emitBinary(arena, b0, .shl, .i64, rn, lc) orelse return .out_of_memory;
                    break :blk_e out_func.emitBinary(arena, b0, .bit_or, .i64, hi, lo) orelse return .out_of_memory;
                };
                if (!emitWriteReg(arena, out_func, b0, d.rd, res, d.sf, false)) return .out_of_memory;
            },
            .data1 => |d| {
                const rn = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                const res: ValueId = switch (d.kind) {
                    .clz => if (d.sf == 1)
                        (out_func.appendInst(arena, b0, .{ .op = .clz, .ty = .i64, .flags = Opcode.clz.defaultFlags(), .arg0 = rn }) orelse return .out_of_memory)
                    else blk_c32: {
                        const t32 = out_func.appendInst(arena, b0, .{ .op = .trunc, .ty = .i32, .flags = Opcode.trunc.defaultFlags(), .arg0 = rn }) orelse return .out_of_memory;
                        const c32 = out_func.appendInst(arena, b0, .{ .op = .clz, .ty = .i32, .flags = Opcode.clz.defaultFlags(), .arg0 = t32 }) orelse return .out_of_memory;
                        break :blk_c32 out_func.appendInst(arena, b0, .{ .op = .zext, .ty = .i64, .flags = Opcode.zext.defaultFlags(), .arg0 = c32 }) orelse return .out_of_memory;
                    },
                    .rev16 => blk_r16: {
                        const m_lo = out_func.emitConstI64(arena, b0, @bitCast(@as(u64, 0x00FF_00FF_00FF_00FF))) orelse return .out_of_memory;
                        const m_hi = out_func.emitConstI64(arena, b0, @bitCast(@as(u64, 0xFF00_FF00_FF00_FF00))) orelse return .out_of_memory;
                        const s8 = out_func.emitConstI64(arena, b0, 8) orelse return .out_of_memory;
                        const lo = out_func.emitBinary(arena, b0, .bit_and, .i64, rn, m_lo) orelse return .out_of_memory;
                        const hi = out_func.emitBinary(arena, b0, .bit_and, .i64, rn, m_hi) orelse return .out_of_memory;
                        const shl8 = out_func.emitBinary(arena, b0, .shl, .i64, lo, s8) orelse return .out_of_memory;
                        const shr8 = out_func.emitBinary(arena, b0, .shr_u, .i64, hi, s8) orelse return .out_of_memory;
                        break :blk_r16 out_func.emitBinary(arena, b0, .bit_or, .i64, shl8, shr8) orelse return .out_of_memory;
                    },
                    .rev32 => blk_r32: {
                        const m1 = out_func.emitConstI64(arena, b0, @bitCast(@as(u64, 0x00FF_00FF_00FF_00FF))) orelse return .out_of_memory;
                        const m2 = out_func.emitConstI64(arena, b0, @bitCast(@as(u64, 0x0000_FFFF_0000_FFFF))) orelse return .out_of_memory;
                        const s8 = out_func.emitConstI64(arena, b0, 8) orelse return .out_of_memory;
                        const s16 = out_func.emitConstI64(arena, b0, 16) orelse return .out_of_memory;
                        const a = out_func.emitBinary(arena, b0, .bit_and, .i64, out_func.emitBinary(arena, b0, .shr_u, .i64, rn, s8) orelse return .out_of_memory, m1) orelse return .out_of_memory;
                        const b = out_func.emitBinary(arena, b0, .shl, .i64, out_func.emitBinary(arena, b0, .bit_and, .i64, rn, m1) orelse return .out_of_memory, s8) orelse return .out_of_memory;
                        const sw1 = out_func.emitBinary(arena, b0, .bit_or, .i64, a, b) orelse return .out_of_memory;
                        const c = out_func.emitBinary(arena, b0, .bit_and, .i64, out_func.emitBinary(arena, b0, .shr_u, .i64, sw1, s16) orelse return .out_of_memory, m2) orelse return .out_of_memory;
                        const e = out_func.emitBinary(arena, b0, .shl, .i64, out_func.emitBinary(arena, b0, .bit_and, .i64, sw1, m2) orelse return .out_of_memory, s16) orelse return .out_of_memory;
                        break :blk_r32 out_func.emitBinary(arena, b0, .bit_or, .i64, c, e) orelse return .out_of_memory;
                    },
                    .rev => blk_rv: {
                        const m1 = out_func.emitConstI64(arena, b0, @bitCast(@as(u64, 0x00FF_00FF_00FF_00FF))) orelse return .out_of_memory;
                        const m2 = out_func.emitConstI64(arena, b0, @bitCast(@as(u64, 0x0000_FFFF_0000_FFFF))) orelse return .out_of_memory;
                        const s8 = out_func.emitConstI64(arena, b0, 8) orelse return .out_of_memory;
                        const s16 = out_func.emitConstI64(arena, b0, 16) orelse return .out_of_memory;
                        const a = out_func.emitBinary(arena, b0, .bit_and, .i64, out_func.emitBinary(arena, b0, .shr_u, .i64, rn, s8) orelse return .out_of_memory, m1) orelse return .out_of_memory;
                        const b = out_func.emitBinary(arena, b0, .shl, .i64, out_func.emitBinary(arena, b0, .bit_and, .i64, rn, m1) orelse return .out_of_memory, s8) orelse return .out_of_memory;
                        const sw1 = out_func.emitBinary(arena, b0, .bit_or, .i64, a, b) orelse return .out_of_memory;
                        const c = out_func.emitBinary(arena, b0, .bit_and, .i64, out_func.emitBinary(arena, b0, .shr_u, .i64, sw1, s16) orelse return .out_of_memory, m2) orelse return .out_of_memory;
                        const e = out_func.emitBinary(arena, b0, .shl, .i64, out_func.emitBinary(arena, b0, .bit_and, .i64, sw1, m2) orelse return .out_of_memory, s16) orelse return .out_of_memory;
                        const sw2 = out_func.emitBinary(arena, b0, .bit_or, .i64, c, e) orelse return .out_of_memory;
                        if (d.sf == 0) break :blk_rv sw2;
                        const s32 = out_func.emitConstI64(arena, b0, 32) orelse return .out_of_memory;
                        break :blk_rv out_func.emitBinary(arena, b0, .rotr, .i64, sw2, s32) orelse return .out_of_memory;
                    },
                    .rbit => blk_rb: {
                        const pairs = [_]struct { mask: u64, shift: u6 }{
                            .{ .mask = 0x5555_5555_5555_5555, .shift = 1 },
                            .{ .mask = 0x3333_3333_3333_3333, .shift = 2 },
                            .{ .mask = 0x0F0F_0F0F_0F0F_0F0F, .shift = 4 },
                            .{ .mask = 0x00FF_00FF_00FF_00FF, .shift = 8 },
                            .{ .mask = 0x0000_FFFF_0000_FFFF, .shift = 16 },
                        };
                        var cur = rn;
                        for (pairs) |pr| {
                            const mc = out_func.emitConstI64(arena, b0, @bitCast(pr.mask)) orelse return .out_of_memory;
                            const sc = out_func.emitConstI64(arena, b0, pr.shift) orelse return .out_of_memory;
                            const lo = out_func.emitBinary(arena, b0, .bit_and, .i64, out_func.emitBinary(arena, b0, .shr_u, .i64, cur, sc) orelse return .out_of_memory, mc) orelse return .out_of_memory;
                            const hi = out_func.emitBinary(arena, b0, .shl, .i64, out_func.emitBinary(arena, b0, .bit_and, .i64, cur, mc) orelse return .out_of_memory, sc) orelse return .out_of_memory;
                            cur = out_func.emitBinary(arena, b0, .bit_or, .i64, lo, hi) orelse return .out_of_memory;
                        }
                        if (d.sf == 0) break :blk_rb cur;
                        const s32 = out_func.emitConstI64(arena, b0, 32) orelse return .out_of_memory;
                        break :blk_rb out_func.emitBinary(arena, b0, .rotr, .i64, cur, s32) orelse return .out_of_memory;
                    },
                };
                if (!emitWriteReg(arena, out_func, b0, d.rd, res, d.sf, false)) return .out_of_memory;
            },
            .mov_wide => |d| {
                const shift: u6 = @as(u6, d.hw) * 16;
                const shifted: u64 = @as(u64, d.imm16) << shift;
                const res: ValueId = switch (d.opc) {
                    2 => out_func.emitConstI64(arena, b0, @bitCast(shifted)) orelse return .out_of_memory, // movz
                    0 => out_func.emitConstI64(arena, b0, @bitCast(~shifted)) orelse return .out_of_memory, // movn
                    3 => blk_k: { // movk
                        const cur = emitReadReg(arena, out_func, b0, d.rd, false) orelse return .out_of_memory;
                        const mask = out_func.emitConstI64(arena, b0, @bitCast(~(@as(u64, 0xFFFF) << shift))) orelse return .out_of_memory;
                        const cleared = out_func.emitBinary(arena, b0, .bit_and, .i64, cur, mask) orelse return .out_of_memory;
                        const ins = out_func.emitConstI64(arena, b0, @bitCast(shifted)) orelse return .out_of_memory;
                        break :blk_k out_func.emitBinary(arena, b0, .bit_or, .i64, cleared, ins) orelse return .out_of_memory;
                    },
                    else => return .unimplemented,
                };
                if (!emitWriteReg(arena, out_func, b0, d.rd, res, d.sf, false)) return .out_of_memory;
            },
            .mul_div => |d| {
                const rn = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                const rm = emitReadReg(arena, out_func, b0, d.rm, false) orelse return .out_of_memory;
                const res: ValueId = switch (d.kind) {
                    .madd, .msub => blk_m: {
                        const prod = out_func.emitBinary(arena, b0, .mul, .i64, rn, rm) orelse return .out_of_memory;
                        if (d.ra == 31 and d.kind == .madd) break :blk_m prod;
                        const ra = emitReadReg(arena, out_func, b0, d.ra, false) orelse return .out_of_memory;
                        break :blk_m out_func.emitBinary(arena, b0, if (d.kind == .madd) .add else .sub, .i64, ra, prod) orelse return .out_of_memory;
                    },
                    .udiv => out_func.emitBinary(arena, b0, .udiv, .i64, rn, rm) orelse return .out_of_memory,
                    .sdiv => out_func.emitBinary(arena, b0, .sdiv, .i64, rn, rm) orelse return .out_of_memory,
                };
                if (!emitWriteReg(arena, out_func, b0, d.rd, res, d.sf, false)) return .out_of_memory;
            },
            .shift_reg => |d| {
                const rn = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                const rm = emitReadReg(arena, out_func, b0, d.rm, false) orelse return .out_of_memory;
                const op: Opcode = switch (d.kind) {
                    .lsl => .shl,
                    .lsr => .shr_u,
                    .asr => .shr_s,
                    .ror => .rotr,
                };
                const res = out_func.emitBinary(arena, b0, op, .i64, rn, rm) orelse return .out_of_memory;
                if (!emitWriteReg(arena, out_func, b0, d.rd, res, d.sf, false)) return .out_of_memory;
            },
            .adr => |d| {
                const base = if (d.is_page) (cur_pc & ~@as(u64, 0xFFF)) else cur_pc;
                const target = base +% @as(u64, @bitCast(d.imm));
                const cv = out_func.emitConstI64(arena, b0, @bitCast(target)) orelse return .out_of_memory;
                if (!emitWriteReg(arena, out_func, b0, d.rd, cv, 1, false)) return .out_of_memory;
            },
            .csel => |d| {
                const rn = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                var rm = emitReadReg(arena, out_func, b0, d.rm, false) orelse return .out_of_memory;
                if (d.is_inv) {
                    const all1 = out_func.emitConstI64(arena, b0, -1) orelse return .out_of_memory;
                    rm = out_func.emitBinary(arena, b0, .bit_xor, .i64, rm, all1) orelse return .out_of_memory;
                }
                if (d.is_inc) {
                    const one = out_func.emitConstI64(arena, b0, 1) orelse return .out_of_memory;
                    rm = out_func.emitBinary(arena, b0, .add, .i64, rm, one) orelse return .out_of_memory;
                }
                const c = emitEvalCond(arena, out_func, b0, d.cond) orelse return .out_of_memory;
                const res = out_func.appendInst(arena, b0, .{
                    .op = .select,
                    .ty = .i64,
                    .flags = Opcode.select.defaultFlags(),
                    .arg0 = rn,
                    .arg1 = rm,
                    .aux = @intFromEnum(c),
                }) orelse return .out_of_memory;
                if (!emitWriteReg(arena, out_func, b0, d.rd, res, d.sf, false)) return .out_of_memory;
            },
            .ldr_str_uoff => |d| {
                const base = emitReadReg(arena, out_func, b0, d.rn, true) orelse return .out_of_memory;
                const addr = if (d.offset == 0) base else blk_a: {
                    const off = out_func.emitConstI64(arena, b0, d.offset) orelse return .out_of_memory;
                    break :blk_a out_func.emitBinary(arena, b0, .add, .i64, base, off) orelse return .out_of_memory;
                };
                const aux: u32 = @as(u32, d.width) | (if (d.is_signed) @as(u32, 0x100) else 0);
                if (d.is_load) {
                    const lv = out_func.appendInst(arena, b0, .{
                        .op = .tlb_load,
                        .ty = .i64,
                        .flags = Opcode.tlb_load.defaultFlags(),
                        .arg0 = addr,
                        .aux = aux,
                    }) orelse return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, d.rt, lv, if (d.dst_64) 1 else 0, false)) return .out_of_memory;
                } else {
                    const sv = emitReadReg(arena, out_func, b0, d.rt, false) orelse return .out_of_memory;
                    _ = out_func.appendInst(arena, b0, .{
                        .op = .tlb_store,
                        .ty = .void,
                        .flags = Opcode.tlb_store.defaultFlags(),
                        .arg0 = addr,
                        .arg1 = sv,
                        .aux = d.width,
                    }) orelse return .out_of_memory;
                }
            },
            .ldr_str_imm9 => |d| {
                const base = emitReadReg(arena, out_func, b0, d.rn, true) orelse return .out_of_memory;
                const off_v = out_func.emitConstI64(arena, b0, @as(i64, d.offset)) orelse return .out_of_memory;
                const ea = if (d.mode == .post) base else (out_func.emitBinary(arena, b0, .add, .i64, base, off_v) orelse return .out_of_memory);
                const aux: u32 = @as(u32, d.width) | (if (d.is_signed) @as(u32, 0x100) else 0);
                if (d.is_load) {
                    const lv = out_func.appendInst(arena, b0, .{ .op = .tlb_load, .ty = .i64, .flags = Opcode.tlb_load.defaultFlags(), .arg0 = ea, .aux = aux }) orelse return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, d.rt, lv, if (d.dst_64) 1 else 0, false)) return .out_of_memory;
                } else {
                    const sv = emitReadReg(arena, out_func, b0, d.rt, false) orelse return .out_of_memory;
                    _ = out_func.appendInst(arena, b0, .{ .op = .tlb_store, .ty = .void, .flags = Opcode.tlb_store.defaultFlags(), .arg0 = ea, .arg1 = sv, .aux = d.width }) orelse return .out_of_memory;
                }
                if (d.mode == .pre or d.mode == .post) {
                    const wb = out_func.emitBinary(arena, b0, .add, .i64, base, off_v) orelse return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, d.rn, wb, 1, true)) return .out_of_memory;
                }
            },
            .ldr_str_reg => |d| {
                const base = emitReadReg(arena, out_func, b0, d.rn, true) orelse return .out_of_memory;
                const rm0 = emitReadReg(arena, out_func, b0, d.rm, false) orelse return .out_of_memory;
                const idx_v = emitExtend(arena, out_func, b0, rm0, d.option, d.scale_shift) orelse return .out_of_memory;
                const ea = out_func.emitBinary(arena, b0, .add, .i64, base, idx_v) orelse return .out_of_memory;
                const aux: u32 = @as(u32, d.width) | (if (d.is_signed) @as(u32, 0x100) else 0);
                if (d.is_load) {
                    const lv = out_func.appendInst(arena, b0, .{ .op = .tlb_load, .ty = .i64, .flags = Opcode.tlb_load.defaultFlags(), .arg0 = ea, .aux = aux }) orelse return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, d.rt, lv, if (d.dst_64) 1 else 0, false)) return .out_of_memory;
                } else {
                    const sv = emitReadReg(arena, out_func, b0, d.rt, false) orelse return .out_of_memory;
                    _ = out_func.appendInst(arena, b0, .{ .op = .tlb_store, .ty = .void, .flags = Opcode.tlb_store.defaultFlags(), .arg0 = ea, .arg1 = sv, .aux = d.width }) orelse return .out_of_memory;
                }
            },
            .ldr_literal => |d| {
                const target_va = cur_pc +% @as(u64, @bitCast(d.offset));
                const ea = out_func.emitConstI64(arena, b0, @bitCast(target_va)) orelse return .out_of_memory;
                const aux: u32 = @as(u32, d.width) | (if (d.is_signed) @as(u32, 0x100) else 0);
                const lv = out_func.appendInst(arena, b0, .{ .op = .tlb_load, .ty = .i64, .flags = Opcode.tlb_load.defaultFlags(), .arg0 = ea, .aux = aux }) orelse return .out_of_memory;
                if (!emitWriteReg(arena, out_func, b0, d.rt, lv, if (d.width == 8 or d.is_signed) 1 else 0, false)) return .out_of_memory;
            },
            .exclusive => |d| {
                const ea = emitReadReg(arena, out_func, b0, d.rn, true) orelse return .out_of_memory;
                if (d.is_load) {
                    const lv = out_func.appendInst(arena, b0, .{ .op = .tlb_load, .ty = .i64, .flags = Opcode.tlb_load.defaultFlags(), .arg0 = ea, .aux = d.width }) orelse return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, d.rt, lv, if (d.width == 8) 1 else 0, false)) return .out_of_memory;
                } else {
                    const sv = emitReadReg(arena, out_func, b0, d.rt, false) orelse return .out_of_memory;
                    _ = out_func.appendInst(arena, b0, .{ .op = .tlb_store, .ty = .void, .flags = Opcode.tlb_store.defaultFlags(), .arg0 = ea, .arg1 = sv, .aux = d.width }) orelse return .out_of_memory;
                    if (d.is_exclusive) {
                        const ok0 = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                        if (!emitWriteReg(arena, out_func, b0, d.rs, ok0, 0, false)) return .out_of_memory;
                    }
                }
            },
            .lse_atomic => |d| {
                const ea = emitReadReg(arena, out_func, b0, d.rn, true) orelse return .out_of_memory;
                const old = out_func.appendInst(arena, b0, .{ .op = .tlb_load, .ty = .i64, .flags = Opcode.tlb_load.defaultFlags(), .arg0 = ea, .aux = d.width }) orelse return .out_of_memory;
                const rs_v = emitReadReg(arena, out_func, b0, d.rs, false) orelse return .out_of_memory;
                const sf: u1 = if (d.width == 8) 1 else 0;
                if (d.kind == .cas) {
                    const rt_v = emitReadReg(arena, out_func, b0, d.rt, false) orelse return .out_of_memory;
                    const eq = out_func.emitBinary(arena, b0, .icmp_eq, .i32, old, rs_v) orelse return .out_of_memory;
                    const new_v = out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = rt_v, .arg1 = old, .aux = @intFromEnum(eq) }) orelse return .out_of_memory;
                    _ = out_func.appendInst(arena, b0, .{ .op = .tlb_store, .ty = .void, .flags = Opcode.tlb_store.defaultFlags(), .arg0 = ea, .arg1 = new_v, .aux = d.width }) orelse return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, d.rs, old, sf, false)) return .out_of_memory;
                } else {
                    const new_v: ValueId = switch (d.kind) {
                        .add => out_func.emitBinary(arena, b0, .add, .i64, old, rs_v) orelse return .out_of_memory,
                        .clr => blk_cl: {
                            const all1 = out_func.emitConstI64(arena, b0, -1) orelse return .out_of_memory;
                            const nrs = out_func.emitBinary(arena, b0, .bit_xor, .i64, rs_v, all1) orelse return .out_of_memory;
                            break :blk_cl out_func.emitBinary(arena, b0, .bit_and, .i64, old, nrs) orelse return .out_of_memory;
                        },
                        .eor => out_func.emitBinary(arena, b0, .bit_xor, .i64, old, rs_v) orelse return .out_of_memory,
                        .set => out_func.emitBinary(arena, b0, .bit_or, .i64, old, rs_v) orelse return .out_of_memory,
                        .swp => rs_v,
                        .cas => unreachable,
                    };
                    _ = out_func.appendInst(arena, b0, .{ .op = .tlb_store, .ty = .void, .flags = Opcode.tlb_store.defaultFlags(), .arg0 = ea, .arg1 = new_v, .aux = d.width }) orelse return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, d.rt, old, sf, false)) return .out_of_memory;
                }
            },
            .ldp_stp => |d| {
                const base = emitReadReg(arena, out_func, b0, d.rn, true) orelse return .out_of_memory;
                const off_v = out_func.emitConstI64(arena, b0, @as(i64, d.offset)) orelse return .out_of_memory;
                const ea = if (d.mode == .post) base else (out_func.emitBinary(arena, b0, .add, .i64, base, off_v) orelse return .out_of_memory);
                const w: u32 = if (d.is_64) 8 else 4;
                const w_v = out_func.emitConstI64(arena, b0, w) orelse return .out_of_memory;
                const ea2 = out_func.emitBinary(arena, b0, .add, .i64, ea, w_v) orelse return .out_of_memory;
                if (d.is_load) {
                    const v1 = out_func.appendInst(arena, b0, .{ .op = .tlb_load, .ty = .i64, .flags = Opcode.tlb_load.defaultFlags(), .arg0 = ea, .aux = w }) orelse return .out_of_memory;
                    const v2 = out_func.appendInst(arena, b0, .{ .op = .tlb_load, .ty = .i64, .flags = Opcode.tlb_load.defaultFlags(), .arg0 = ea2, .aux = w }) orelse return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, d.rt, v1, if (d.is_64) 1 else 0, false)) return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, d.rt2, v2, if (d.is_64) 1 else 0, false)) return .out_of_memory;
                } else {
                    const v1 = emitReadReg(arena, out_func, b0, d.rt, false) orelse return .out_of_memory;
                    const v2 = emitReadReg(arena, out_func, b0, d.rt2, false) orelse return .out_of_memory;
                    _ = out_func.appendInst(arena, b0, .{ .op = .tlb_store, .ty = .void, .flags = Opcode.tlb_store.defaultFlags(), .arg0 = ea, .arg1 = v1, .aux = w }) orelse return .out_of_memory;
                    _ = out_func.appendInst(arena, b0, .{ .op = .tlb_store, .ty = .void, .flags = Opcode.tlb_store.defaultFlags(), .arg0 = ea2, .arg1 = v2, .aux = w }) orelse return .out_of_memory;
                }
                if (d.mode == .pre or d.mode == .post) {
                    const wb = out_func.emitBinary(arena, b0, .add, .i64, base, off_v) orelse return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, d.rn, wb, 1, true)) return .out_of_memory;
                }
            },
            .mrs_tpidr => |d| {
                const v = emitGetSlot(arena, out_func, b0, CpuSlots.TPIDR_EL0) orelse return .out_of_memory;
                if (!emitWriteReg(arena, out_func, b0, d.rt, v, 1, false)) return .out_of_memory;
            },
            .msr_tpidr => |d| {
                const v = emitReadReg(arena, out_func, b0, d.rt, false) orelse return .out_of_memory;
                if (!emitSetSlot(arena, out_func, b0, CpuSlots.TPIDR_EL0, v)) return .out_of_memory;
            },
            // Block terminators:
            .branch_imm => |d| {
                if (d.is_link) {
                    const lr = out_func.emitConstI64(arena, b0, @bitCast(next_pc)) orelse return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, 30, lr, 1, false)) return .out_of_memory;
                }
                const target = cur_pc +% @as(u64, @bitCast(d.offset));
                const tv = out_func.emitConstI64(arena, b0, @bitCast(target)) orelse return .out_of_memory;
                if (!emitSetSlot(arena, out_func, b0, CpuSlots.PC, tv)) return .out_of_memory;
                _ = out_func.emitRet(arena, b0, tv) orelse return .out_of_memory;
                return .none;
            },
            .branch_reg => |d| {
                const target = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                if (d.kind == .blr) {
                    const lr = out_func.emitConstI64(arena, b0, @bitCast(next_pc)) orelse return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, 30, lr, 1, false)) return .out_of_memory;
                }
                if (!emitSetSlot(arena, out_func, b0, CpuSlots.PC, target)) return .out_of_memory;
                _ = out_func.emitRet(arena, b0, target) orelse return .out_of_memory;
                return .none;
            },
            .b_cond => |d| {
                const c = emitEvalCond(arena, out_func, b0, d.cond) orelse return .out_of_memory;
                const t_pc = out_func.emitConstI64(arena, b0, @bitCast(cur_pc +% @as(u64, @bitCast(d.offset)))) orelse return .out_of_memory;
                const f_pc = out_func.emitConstI64(arena, b0, @bitCast(next_pc)) orelse return .out_of_memory;
                const sel = out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = t_pc, .arg1 = f_pc, .aux = @intFromEnum(c) }) orelse return .out_of_memory;
                if (!emitSetSlot(arena, out_func, b0, CpuSlots.PC, sel)) return .out_of_memory;
                _ = out_func.emitRet(arena, b0, sel) orelse return .out_of_memory;
                return .none;
            },
            .cbz_cbnz => |d| {
                var rt = emitReadReg(arena, out_func, b0, d.rt, false) orelse return .out_of_memory;
                if (d.sf == 0) {
                    const m = out_func.emitConstI64(arena, b0, 0xFFFF_FFFF) orelse return .out_of_memory;
                    rt = out_func.emitBinary(arena, b0, .bit_and, .i64, rt, m) orelse return .out_of_memory;
                }
                const zero = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                const c = out_func.emitBinary(arena, b0, if (d.is_nz) .icmp_ne else .icmp_eq, .i32, rt, zero) orelse return .out_of_memory;
                const t_pc = out_func.emitConstI64(arena, b0, @bitCast(cur_pc +% @as(u64, @bitCast(d.offset)))) orelse return .out_of_memory;
                const f_pc = out_func.emitConstI64(arena, b0, @bitCast(next_pc)) orelse return .out_of_memory;
                const sel = out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = t_pc, .arg1 = f_pc, .aux = @intFromEnum(c) }) orelse return .out_of_memory;
                if (!emitSetSlot(arena, out_func, b0, CpuSlots.PC, sel)) return .out_of_memory;
                _ = out_func.emitRet(arena, b0, sel) orelse return .out_of_memory;
                return .none;
            },
            .tbz_tbnz => |d| {
                const rt = emitReadReg(arena, out_func, b0, d.rt, false) orelse return .out_of_memory;
                const mask = out_func.emitConstI64(arena, b0, @bitCast(@as(u64, 1) << d.bit)) orelse return .out_of_memory;
                const masked = out_func.emitBinary(arena, b0, .bit_and, .i64, rt, mask) orelse return .out_of_memory;
                const zero = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                const c = out_func.emitBinary(arena, b0, if (d.is_nz) .icmp_ne else .icmp_eq, .i32, masked, zero) orelse return .out_of_memory;
                const t_pc = out_func.emitConstI64(arena, b0, @bitCast(cur_pc +% @as(u64, @bitCast(d.offset)))) orelse return .out_of_memory;
                const f_pc = out_func.emitConstI64(arena, b0, @bitCast(next_pc)) orelse return .out_of_memory;
                const sel = out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = t_pc, .arg1 = f_pc, .aux = @intFromEnum(c) }) orelse return .out_of_memory;
                if (!emitSetSlot(arena, out_func, b0, CpuSlots.PC, sel)) return .out_of_memory;
                _ = out_func.emitRet(arena, b0, sel) orelse return .out_of_memory;
                return .none;
            },
            .svc => |d| {
                const npc = out_func.emitConstI64(arena, b0, @bitCast(next_pc)) orelse return .out_of_memory;
                if (!emitSetSlot(arena, out_func, b0, CpuSlots.PC, npc)) return .out_of_memory;
                const imm_v = out_func.emitConstI32(arena, b0, d.imm16) orelse return .out_of_memory;
                _ = out_func.emitCallHost(arena, b0, 0, .void, &.{imm_v}) orelse return .out_of_memory;
                _ = out_func.emitRet(arena, b0, npc) orelse return .out_of_memory;
                return .none;
            },
            .unknown => return .unimplemented,
        }

        cur_pc = next_pc;
    }

    const end_pc = out_func.emitConstI64(arena, b0, @bitCast(cur_pc)) orelse return .out_of_memory;
    if (!emitSetSlot(arena, out_func, b0, CpuSlots.PC, end_pc)) return .out_of_memory;
    _ = out_func.emitRet(arena, b0, end_pc) orelse return .out_of_memory;
    return .none;
}

test "ARM64 Frontend lifts and executes A64 loop + stack store + SVC #0 over Sv48Mmu and SoftTlb" {
    const a64 = @import("../../backend/aarch64.zig");
    const frame_mod = @import("../../interp/frame.zig");
    const dispatch = @import("../../interp/dispatch.zig");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var phys = sv48.PhysAlloc.init(arena_mod.TestBacking.vtable(), 2 * 1024 * 1024).?;
    defer phys.deinit();
    var tlb_buf: [64]soft_tlb.SoftTlbEntry = undefined;
    var tlb = soft_tlb.SoftTlb.init(&tlb_buf).?;
    var mmu = sv48.AddressSpace.init(&phys).?;
    defer mmu.deinit(&arena, &phys, &tlb);

    const code_va: u64 = 0x0040_0000;
    const stack_va: u64 = 0x0080_0000;
    try std.testing.expect(mmu.mapAnonRange(&phys, &tlb, code_va, sv48.PAGE, sv48.PTE_R | sv48.PTE_W | sv48.PTE_X));
    try std.testing.expect(mmu.mapAnonRange(&phys, &tlb, stack_va, sv48.PAGE, sv48.PTE_R | sv48.PTE_W));

    // Assemble real AArch64 machine code:
    //   0x00: movz x0, #0          (sum = 0)
    //   0x04: movz x1, #10         (i = 10)
    //   0x08: add  x0, x0, x1      (loop: sum += i)
    //   0x0C: sub  x1, x1, #1      (i -= 1)
    //   0x10: cbnz x1, -2          (if i != 0 goto 0x08)
    //   0x14: str  x0, [sp, #0]    (store sum onto guest stack)
    //   0x18: movz x8, #93         (Linux arm64 SYS_exit)
    //   0x1C: svc  #0
    const insns = [_]u32{
        a64.encodeMovz(1, .x0, 0, 0),
        a64.encodeMovz(1, .x1, 10, 0),
        a64.encodeAddReg(1, .x0, .x0, .x1),
        a64.encodeSubImm(1, .x1, .x1, 1),
        a64.encodeCbnz(1, .x1, -2),
        a64.encodeStrUoff64(.x0, .sp_xzr, 0),
        a64.encodeMovz(1, .x8, 93, 0),
        0xD400_0001, // svc #0
    };
    var code_bytes: [insns.len * 4]u8 = undefined;
    for (insns, 0..) |w, idx| {
        std.mem.writeInt(u32, code_bytes[idx * 4 ..][0..4], w, .little);
    }
    try std.testing.expectEqual(errors.VmError.none, mmu.copyIn(&phys, &tlb, code_va, &code_bytes));

    const FaultCtx = struct {
        mmu: *sv48.AddressSpace,
        phys: *sv48.PhysAlloc,
        tlb: *soft_tlb.SoftTlb,
        fn fill(ctx: ?*anyopaque, va: u64, access: soft_tlb.AccessKind) ?u64 {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            return s.mmu.resolveFault(s.phys, s.tlb, va, access);
        }
    };
    var fctx: FaultCtx = .{ .mmu = &mmu, .phys = &phys, .tlb = &tlb };

    const SyscallCtx = struct {
        exited: bool = false,
        exit_code: u64 = 0,
        globals: *[CpuSlots.TOTAL_SLOTS]u64,
        fn onSvc(ctx: ?*anyopaque, _: u16, _: []const u64, _: *u64) dispatch.HostCallOutcome {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            if (s.globals[8] == 93) {
                s.exited = true;
                s.exit_code = s.globals[0];
            }
            return .completed;
        }
    };

    var cpu_globals: [CpuSlots.TOTAL_SLOTS]u64 = @splat(0);
    cpu_globals[CpuSlots.SP] = stack_va + 256;
    cpu_globals[CpuSlots.PC] = code_va;
    var sctx: SyscallCtx = .{ .globals = &cpu_globals };

    var env: dispatch.InterpEnv = .{
        .arena = &arena,
        .globals = &cpu_globals,
        .soft_tlb = &tlb,
        .tlb_fill_ctx = &fctx,
        .tlb_fill_fn = FaultCtx.fill,
        .host = .{ .ctx = &sctx, .call_fn = SyscallCtx.onSvc },
    };

    var pc: u64 = code_va;
    var steps: usize = 0;
    while (!sctx.exited and steps < 32) : (steps += 1) {
        var blk_fn: func_mod.IrFunc = .{};
        defer blk_fn.deinit(&arena);
        try std.testing.expectEqual(errors.VmError.none, liftBasicBlock(&arena, &mmu, &phys, &tlb, pc, &blk_fn));

        var fiber: frame_mod.Fiber = .{};
        defer fiber.deinit(&arena);
        try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, &blk_fn, &.{}, 0, false));
        try std.testing.expectEqual(frame_mod.FiberState.completed, dispatch.runFiber(&env, &fiber));
        pc = fiber.return_value;
    }

    try std.testing.expect(sctx.exited);
    try std.testing.expectEqual(@as(u64, 55), sctx.exit_code);

    // Verify guest stack `[sp]` holds 55 via Sv48Mmu.
    var st_buf: [8]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, mmu.copyOut(&phys, &tlb, stack_va + 256, &st_buf));
    try std.testing.expectEqual(@as(u64, 55), std.mem.readInt(u64, &st_buf, .little));
}
