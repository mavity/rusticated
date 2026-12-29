//! AArch64 (A64) basic-block lifter into the SSA Runtime Kernel (`IrFunc`) and
//! ELF64 AArch64 loader over `Sv48Mmu` + `SoftTlb`.
//! Zero relocations; backed by concrete `*PalArena`.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const errors = @import("../../core/errors.zig");
const op_mod = @import("../../srk/opcode.zig");
const types_mod = @import("../../srk/types.zig");
const func_mod = @import("../../srk/func.zig");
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
    pub const V_BASE: u32 = 38; // v0..v31 -> 2 x u64 slots each (lo, hi)
    pub const TOTAL_SLOTS: usize = 38 + 64;

    pub inline fn vLo(reg: u5) u32 {
        return V_BASE + @as(u32, reg) * 2;
    }
    pub inline fn vHi(reg: u5) u32 {
        return V_BASE + @as(u32, reg) * 2 + 1;
    }
};

pub const MAX_BLOCK_INSNS: usize = 64;

fn emitReadReg(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc, blk: BlockId, reg: u5, allow_sp: bool) ?ValueId {
    if (reg == 31) {
        if (allow_sp) {
            return f.appendInst(arena, blk, .{ .op = .global_get, .ty = .i64, .flags = Opcode.global_get.defaultFlags(), .aux = CpuSlots.SP });
        }
        return f.emitConstI64(arena, blk, 0);
    }
    return f.appendInst(arena, blk, .{ .op = .global_get, .ty = .i64, .flags = Opcode.global_get.defaultFlags(), .aux = reg });
}

fn emitWriteReg(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc, blk: BlockId, reg: u5, val: ValueId, sf: u1, allow_sp: bool) bool {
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

fn emitGetSlot(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc, blk: BlockId, slot: u32) ?ValueId {
    return f.appendInst(arena, blk, .{ .op = .global_get, .ty = .i64, .flags = Opcode.global_get.defaultFlags(), .aux = slot });
}

fn emitSetSlot(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc, blk: BlockId, slot: u32, val: ValueId) bool {
    return f.appendInst(arena, blk, .{ .op = .global_set, .ty = .void, .flags = Opcode.global_set.defaultFlags(), .arg0 = val, .aux = slot }) != null;
}

fn emitWriteV(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc, blk: BlockId, reg: u5, lo: ValueId, hi_opt: ?ValueId) bool {
    if (!emitSetSlot(arena, f, blk, CpuSlots.vLo(reg), lo)) return false;
    const hi = hi_opt orelse (f.emitConstI64(arena, blk, 0) orelse return false);
    return emitSetSlot(arena, f, blk, CpuSlots.vHi(reg), hi);
}

fn emitReadFp(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc, blk: BlockId, reg: u5, is_f64: bool) ?ValueId {
    const raw = emitGetSlot(arena, f, blk, CpuSlots.vLo(reg)) orelse return null;
    if (is_f64) {
        return f.appendInst(arena, blk, .{ .op = .bitcast, .ty = .f64, .flags = Opcode.bitcast.defaultFlags(), .arg0 = raw });
    }
    const r32 = f.appendInst(arena, blk, .{ .op = .trunc, .ty = .i32, .flags = Opcode.trunc.defaultFlags(), .arg0 = raw }) orelse return null;
    return f.appendInst(arena, blk, .{ .op = .bitcast, .ty = .f32, .flags = Opcode.bitcast.defaultFlags(), .arg0 = r32 });
}

fn emitWriteFp(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc, blk: BlockId, reg: u5, val: ValueId, is_f64: bool) bool {
    const raw = if (is_f64)
        (f.appendInst(arena, blk, .{ .op = .bitcast, .ty = .i64, .flags = Opcode.bitcast.defaultFlags(), .arg0 = val }) orelse return false)
    else blk_s: {
        const b32 = f.appendInst(arena, blk, .{ .op = .bitcast, .ty = .i32, .flags = Opcode.bitcast.defaultFlags(), .arg0 = val }) orelse return false;
        break :blk_s f.appendInst(arena, blk, .{ .op = .zext, .ty = .i64, .flags = Opcode.zext.defaultFlags(), .arg0 = b32 }) orelse return false;
    };
    return emitWriteV(arena, f, blk, reg, raw, null);
}

fn emitFpMemOp(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc, blk: BlockId, is_load: bool, width: u8, addr: ValueId, rt: u5) bool {
    if (width == 16) {
        const c8 = f.emitConstI64(arena, blk, 8) orelse return false;
        const addr_hi = f.emitBinary(arena, blk, .add, .i64, addr, c8) orelse return false;
        if (is_load) {
            const lo = f.appendInst(arena, blk, .{ .op = .tlb_load, .ty = .i64, .flags = Opcode.tlb_load.defaultFlags(), .arg0 = addr, .aux = 8 }) orelse return false;
            const hi = f.appendInst(arena, blk, .{ .op = .tlb_load, .ty = .i64, .flags = Opcode.tlb_load.defaultFlags(), .arg0 = addr_hi, .aux = 8 }) orelse return false;
            return emitWriteV(arena, f, blk, rt, lo, hi);
        } else {
            const lo = emitGetSlot(arena, f, blk, CpuSlots.vLo(rt)) orelse return false;
            const hi = emitGetSlot(arena, f, blk, CpuSlots.vHi(rt)) orelse return false;
            _ = f.appendInst(arena, blk, .{ .op = .tlb_store, .ty = .void, .flags = Opcode.tlb_store.defaultFlags(), .arg0 = addr, .arg1 = lo, .aux = 8 }) orelse return false;
            _ = f.appendInst(arena, blk, .{ .op = .tlb_store, .ty = .void, .flags = Opcode.tlb_store.defaultFlags(), .arg0 = addr_hi, .arg1 = hi, .aux = 8 }) orelse return false;
            return true;
        }
    }
    if (is_load) {
        const loaded = f.appendInst(arena, blk, .{ .op = .tlb_load, .ty = .i64, .flags = Opcode.tlb_load.defaultFlags(), .arg0 = addr, .aux = width }) orelse return false;
        return emitWriteV(arena, f, blk, rt, loaded, null);
    } else {
        const lo = emitGetSlot(arena, f, blk, CpuSlots.vLo(rt)) orelse return false;
        _ = f.appendInst(arena, blk, .{ .op = .tlb_store, .ty = .void, .flags = Opcode.tlb_store.defaultFlags(), .arg0 = addr, .arg1 = lo, .aux = width }) orelse return false;
        return true;
    }
}

fn emitNeonHalfOp(
    arena: *arena_mod.PalArena,
    f: *func_mod.SrkFunc,
    blk: BlockId,
    size: u2,
    kind: @FieldType(@FieldType(decoder.A64Insn, "neon_arith"), "kind"),
    lhs: ValueId,
    rhs: ValueId,
) ?ValueId {
    if (size == 3) {
        return switch (kind) {
            .add => f.emitBinary(arena, blk, .add, .i64, lhs, rhs),
            .sub => f.emitBinary(arena, blk, .sub, .i64, lhs, rhs),
            .cmeq, .cmeq_zero, .cmgt_zero, .cmge_zero, .cmlt_zero, .cmle_zero => blk_eq: {
                const cmp_op: Opcode = switch (kind) {
                    .cmgt_zero => .icmp_sgt,
                    .cmge_zero => .icmp_sge,
                    .cmlt_zero => .icmp_slt,
                    .cmle_zero => .icmp_sle,
                    else => .icmp_eq,
                };
                const eq = f.emitBinary(arena, blk, cmp_op, .i32, lhs, rhs) orelse return null;
                const all1 = f.emitConstI64(arena, blk, -1) orelse return null;
                const z = f.emitConstI64(arena, blk, 0) orelse return null;
                break :blk_eq f.appendInst(arena, blk, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = all1, .arg1 = z, .aux = @intFromEnum(eq) });
            },
        };
    }
    const lane_bits: u6 = @as(u6, 8) << size;
    const lane_count: usize = @as(usize, 64) / lane_bits;
    const lane_mask: u64 = (@as(u64, 1) << lane_bits) - 1;
    const mask_v = f.emitConstI64(arena, blk, @bitCast(lane_mask)) orelse return null;
    const zero_v = f.emitConstI64(arena, blk, 0) orelse return null;
    var acc = zero_v;
    for (0..lane_count) |lane| {
        const sh_amt: u64 = @as(u64, @intCast(lane)) * lane_bits;
        const sh_v = f.emitConstI64(arena, blk, @bitCast(sh_amt)) orelse return null;
        const a_sh = if (sh_amt == 0) lhs else (f.emitBinary(arena, blk, .shr_u, .i64, lhs, sh_v) orelse return null);
        const b_sh = if (sh_amt == 0) rhs else (f.emitBinary(arena, blk, .shr_u, .i64, rhs, sh_v) orelse return null);
        const a_l = f.emitBinary(arena, blk, .bit_and, .i64, a_sh, mask_v) orelse return null;
        const b_l = f.emitBinary(arena, blk, .bit_and, .i64, b_sh, mask_v) orelse return null;
        const r_l = switch (kind) {
            .add => blk_a: {
                const s = f.emitBinary(arena, blk, .add, .i64, a_l, b_l) orelse return null;
                break :blk_a f.emitBinary(arena, blk, .bit_and, .i64, s, mask_v) orelse return null;
            },
            .sub => blk_s: {
                const s = f.emitBinary(arena, blk, .sub, .i64, a_l, b_l) orelse return null;
                break :blk_s f.emitBinary(arena, blk, .bit_and, .i64, s, mask_v) orelse return null;
            },
            .cmeq, .cmeq_zero, .cmgt_zero, .cmge_zero, .cmlt_zero, .cmle_zero => blk_c: {
                var cmp_a = a_l;
                var cmp_op: Opcode = .icmp_eq;
                switch (kind) {
                    .cmgt_zero => cmp_op = .icmp_sgt,
                    .cmge_zero => cmp_op = .icmp_sge,
                    .cmlt_zero => cmp_op = .icmp_slt,
                    .cmle_zero => cmp_op = .icmp_sle,
                    else => {},
                }
                if (cmp_op != .icmp_eq) {
                    const sx_sh = f.emitConstI64(arena, blk, 64 - @as(i64, lane_bits)) orelse return null;
                    const up = f.emitBinary(arena, blk, .shl, .i64, cmp_a, sx_sh) orelse return null;
                    cmp_a = f.emitBinary(arena, blk, .shr_s, .i64, up, sx_sh) orelse return null;
                }
                const cond = f.emitBinary(arena, blk, cmp_op, .i32, cmp_a, b_l) orelse return null;
                break :blk_c f.appendInst(arena, blk, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = mask_v, .arg1 = zero_v, .aux = @intFromEnum(cond) }) orelse return null;
            },
        };
        const placed = if (sh_amt == 0) r_l else (f.emitBinary(arena, blk, .shl, .i64, r_l, sh_v) orelse return null);
        acc = if (lane == 0) placed else (f.emitBinary(arena, blk, .bit_or, .i64, acc, placed) orelse return null);
    }
    return acc;
}

fn emitUpdateFlagsAddSub(
    arena: *arena_mod.PalArena,
    f: *func_mod.SrkFunc,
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

fn emitEvalCond(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc, blk: BlockId, cond: u4) ?ValueId {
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

fn emitApplyShift(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc, blk: BlockId, val: ValueId, kind: decoder.ShiftKind, amt: u6, sf: u1) ?ValueId {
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

fn emitExtend(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc, blk: BlockId, val: ValueId, option: u3, shift_amt: u3) ?ValueId {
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
pub const LiftDiag = struct {
    bad_pc: u64 = 0,
    bad_word: u32 = 0,
};

pub fn liftBasicBlock(
    arena: *arena_mod.PalArena,
    mmu: *sv48.AddressSpace,
    phys: *sv48.PhysAlloc,
    tlb: *soft_tlb.SoftTlb,
    start_pc: u64,
    out_func: *func_mod.SrkFunc,
) errors.VmError {
    return liftBasicBlockDiag(arena, mmu, phys, tlb, start_pc, out_func, null);
}

fn optimizeSingleBlockGlobals(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc) void {
    if (f.blocks.items.len != 1) return;
    const n = f.insts.items.len;
    if (n == 0) return;

    const remap = arena.allocSlice(ValueId, n) orelse return;
    defer arena.freeSlice(remap);
    for (0..n) |i| remap[i] = ValueId.fromIndex(@intCast(i));

    var last_val: [CpuSlots.TOTAL_SLOTS]ValueId = @splat(.none);
    var last_store: [CpuSlots.TOTAL_SLOTS]u32 = @splat(std.math.maxInt(u32));

    for (0..n) |i| {
        const inst = &f.insts.items[i];
        if (!inst.arg0.isNone()) inst.arg0 = remap[inst.arg0.index()];
        if (!inst.arg1.isNone()) inst.arg1 = remap[inst.arg1.index()];
        if (inst.op == .select and inst.aux != 0) {
            const cv: ValueId = @enumFromInt(inst.aux);
            if (!cv.isNone()) inst.aux = @intFromEnum(remap[cv.index()]);
        } else if (inst.op == .call or inst.op == .call_indirect or inst.op == .call_host) {
            if (inst.aux < f.call_spans.items.len) {
                const sp = f.call_spans.items[inst.aux];
                for (f.arg_pool.items[sp.start .. sp.start + sp.count]) |*av| {
                    if (!av.isNone()) av.* = remap[av.index()];
                }
            }
            @memset(&last_val, .none);
            @memset(&last_store, std.math.maxInt(u32));
            continue;
        }

        switch (inst.op) {
            .global_get => {
                const slot = inst.aux;
                if (slot < CpuSlots.TOTAL_SLOTS) {
                    const prev = last_val[slot];
                    if (!prev.isNone() and f.getInst(prev).ty == inst.ty) {
                        remap[i] = prev;
                        inst.* = .{ .op = .nop, .ty = .void, .flags = .{} };
                    } else {
                        last_val[slot] = ValueId.fromIndex(@intCast(i));
                    }
                }
            },
            .global_set => {
                const slot = inst.aux;
                if (slot < CpuSlots.TOTAL_SLOTS) {
                    if (last_store[slot] != std.math.maxInt(u32)) {
                        f.insts.items[last_store[slot]] = .{ .op = .nop, .ty = .void, .flags = .{} };
                    }
                    last_val[slot] = inst.arg0;
                    last_store[slot] = @intCast(i);
                }
            },
            else => {},
        }
    }
}

pub fn liftBasicBlockDiag(
    arena: *arena_mod.PalArena,
    mmu: *sv48.AddressSpace,
    phys: *sv48.PhysAlloc,
    tlb: *soft_tlb.SoftTlb,
    start_pc: u64,
    out_func: *func_mod.SrkFunc,
    diag: ?*LiftDiag,
) errors.VmError {
    const err = liftBasicBlockDiagInner(arena, mmu, phys, tlb, start_pc, out_func, diag);
    if (err == .none) {
        optimizeSingleBlockGlobals(arena, out_func);
    }
    return err;
}

fn liftBasicBlockDiagInner(
    arena: *arena_mod.PalArena,
    mmu: *sv48.AddressSpace,
    phys: *sv48.PhysAlloc,
    tlb: *soft_tlb.SoftTlb,
    start_pc: u64,
    out_func: *func_mod.SrkFunc,
    diag: ?*LiftDiag,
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
    var branch_hops: usize = 0;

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
            .mrs_const => |d| {
                const v = out_func.emitConstI64(arena, b0, @bitCast(d.val)) orelse return .out_of_memory;
                if (!emitWriteReg(arena, out_func, b0, d.rt, v, 1, false)) return .out_of_memory;
            },
            .dc_zva => |d| {
                const base = emitReadReg(arena, out_func, b0, d.rt, false) orelse return .out_of_memory;
                const mask64 = out_func.emitConstI64(arena, b0, @bitCast(~@as(u64, 63))) orelse return .out_of_memory;
                const aligned = out_func.emitBinary(arena, b0, .bit_and, .i64, base, mask64) orelse return .out_of_memory;
                const zero = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                for (0..8) |i| {
                    const off = out_func.emitConstI64(arena, b0, @intCast(i * 8)) orelse return .out_of_memory;
                    const ea = out_func.emitBinary(arena, b0, .add, .i64, aligned, off) orelse return .out_of_memory;
                    _ = out_func.appendInst(arena, b0, .{ .op = .tlb_store, .ty = .void, .flags = Opcode.tlb_store.defaultFlags(), .arg0 = ea, .arg1 = zero, .aux = 8 }) orelse return .out_of_memory;
                }
            },
            // Block terminators:
            .branch_imm => |d| {
                if (d.is_link) {
                    const lr = out_func.emitConstI64(arena, b0, @bitCast(next_pc)) orelse return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, 30, lr, 1, false)) return .out_of_memory;
                }
                const target = cur_pc +% @as(u64, @bitCast(d.offset));
                // Superblock fusion: follow intra-page unconditional `b` up to 4 hops.
                if (!d.is_link and branch_hops < 4 and count + 1 < MAX_BLOCK_INSNS and target != cur_pc and target != start_pc and (target >> 12) == (cur_pc >> 12)) {
                    branch_hops += 1;
                    cur_pc = target;
                    continue;
                }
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
                const target = cur_pc +% @as(u64, @bitCast(d.offset));
                if (target == start_pc and count > 0) {
                    const b_exit = out_func.createBlock(arena) orelse return .out_of_memory;
                    _ = out_func.emitBrIf(arena, b0, c, b0, b_exit) orelse return .out_of_memory;
                    out_func.beginBlock(b_exit);
                    const f_pc = out_func.emitConstI64(arena, b_exit, @bitCast(next_pc)) orelse return .out_of_memory;
                    if (!emitSetSlot(arena, out_func, b_exit, CpuSlots.PC, f_pc)) return .out_of_memory;
                    _ = out_func.emitRet(arena, b_exit, f_pc) orelse return .out_of_memory;
                    return .none;
                }
                const t_pc = out_func.emitConstI64(arena, b0, @bitCast(target)) orelse return .out_of_memory;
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
                const target = cur_pc +% @as(u64, @bitCast(d.offset));
                if (target == start_pc and count > 0) {
                    const b_exit = out_func.createBlock(arena) orelse return .out_of_memory;
                    _ = out_func.emitBrIf(arena, b0, c, b0, b_exit) orelse return .out_of_memory;
                    out_func.beginBlock(b_exit);
                    const f_pc = out_func.emitConstI64(arena, b_exit, @bitCast(next_pc)) orelse return .out_of_memory;
                    if (!emitSetSlot(arena, out_func, b_exit, CpuSlots.PC, f_pc)) return .out_of_memory;
                    _ = out_func.emitRet(arena, b_exit, f_pc) orelse return .out_of_memory;
                    return .none;
                }
                const t_pc = out_func.emitConstI64(arena, b0, @bitCast(target)) orelse return .out_of_memory;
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
                const target = cur_pc +% @as(u64, @bitCast(d.offset));
                if (target == start_pc and count > 0) {
                    const b_exit = out_func.createBlock(arena) orelse return .out_of_memory;
                    _ = out_func.emitBrIf(arena, b0, c, b0, b_exit) orelse return .out_of_memory;
                    out_func.beginBlock(b_exit);
                    const f_pc = out_func.emitConstI64(arena, b_exit, @bitCast(next_pc)) orelse return .out_of_memory;
                    if (!emitSetSlot(arena, out_func, b_exit, CpuSlots.PC, f_pc)) return .out_of_memory;
                    _ = out_func.emitRet(arena, b_exit, f_pc) orelse return .out_of_memory;
                    return .none;
                }
                const t_pc = out_func.emitConstI64(arena, b0, @bitCast(target)) orelse return .out_of_memory;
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
            .fp_ldr_str_uoff => |d| {
                const base = emitReadReg(arena, out_func, b0, d.rn, true) orelse return .out_of_memory;
                const off = out_func.emitConstI64(arena, b0, d.offset) orelse return .out_of_memory;
                const addr = out_func.emitBinary(arena, b0, .add, .i64, base, off) orelse return .out_of_memory;
                if (!emitFpMemOp(arena, out_func, b0, d.is_load, d.width, addr, d.rt)) return .out_of_memory;
            },
            .fp_ldr_str_imm9 => |d| {
                const base = emitReadReg(arena, out_func, b0, d.rn, true) orelse return .out_of_memory;
                const off = out_func.emitConstI64(arena, b0, d.offset) orelse return .out_of_memory;
                const updated = out_func.emitBinary(arena, b0, .add, .i64, base, off) orelse return .out_of_memory;
                const addr = if (d.mode == .post) base else updated;
                if (!emitFpMemOp(arena, out_func, b0, d.is_load, d.width, addr, d.rt)) return .out_of_memory;
                if (d.mode == .pre or d.mode == .post) {
                    if (!emitWriteReg(arena, out_func, b0, d.rn, updated, 1, true)) return .out_of_memory;
                }
            },
            .fp_ldr_str_reg => |d| {
                const base = emitReadReg(arena, out_func, b0, d.rn, true) orelse return .out_of_memory;
                const rm = emitReadReg(arena, out_func, b0, d.rm, false) orelse return .out_of_memory;
                const ext = emitExtend(arena, out_func, b0, rm, d.option, d.scale_shift) orelse return .out_of_memory;
                const addr = out_func.emitBinary(arena, b0, .add, .i64, base, ext) orelse return .out_of_memory;
                if (!emitFpMemOp(arena, out_func, b0, d.is_load, d.width, addr, d.rt)) return .out_of_memory;
            },
            .fp_ldp_stp => |d| {
                const base = emitReadReg(arena, out_func, b0, d.rn, true) orelse return .out_of_memory;
                const off = out_func.emitConstI64(arena, b0, d.offset) orelse return .out_of_memory;
                const updated = out_func.emitBinary(arena, b0, .add, .i64, base, off) orelse return .out_of_memory;
                const addr1 = if (d.mode == .post) base else updated;
                const stride = out_func.emitConstI64(arena, b0, d.width) orelse return .out_of_memory;
                const addr2 = out_func.emitBinary(arena, b0, .add, .i64, addr1, stride) orelse return .out_of_memory;
                if (!emitFpMemOp(arena, out_func, b0, d.is_load, d.width, addr1, d.rt)) return .out_of_memory;
                if (!emitFpMemOp(arena, out_func, b0, d.is_load, d.width, addr2, d.rt2)) return .out_of_memory;
                if (d.mode == .pre or d.mode == .post) {
                    if (!emitWriteReg(arena, out_func, b0, d.rn, updated, 1, true)) return .out_of_memory;
                }
            },
            .fp_binop => |d| {
                const ty: types_mod.SrkType = if (d.is_f64) .f64 else .f32;
                const a = emitReadFp(arena, out_func, b0, d.rn, d.is_f64) orelse return .out_of_memory;
                const b = emitReadFp(arena, out_func, b0, d.rm, d.is_f64) orelse return .out_of_memory;
                const ir_op: Opcode = switch (d.kind) {
                    .fmul => .fmul,
                    .fdiv => .fdiv,
                    .fadd => .fadd,
                    .fsub => .fsub,
                    .fmax => .fmax,
                    .fmin => .fmin,
                };
                const res = out_func.emitBinary(arena, b0, ir_op, ty, a, b) orelse return .out_of_memory;
                if (!emitWriteFp(arena, out_func, b0, d.rd, res, d.is_f64)) return .out_of_memory;
            },
            .fp_unop => |d| {
                const a = emitReadFp(arena, out_func, b0, d.rn, d.is_f64) orelse return .out_of_memory;
                switch (d.kind) {
                    .fmov => if (!emitWriteFp(arena, out_func, b0, d.rd, a, d.is_f64)) return .out_of_memory,
                    .fabs => {
                        const res = out_func.appendInst(arena, b0, .{ .op = .fabs, .ty = if (d.is_f64) .f64 else .f32, .flags = Opcode.fabs.defaultFlags(), .arg0 = a }) orelse return .out_of_memory;
                        if (!emitWriteFp(arena, out_func, b0, d.rd, res, d.is_f64)) return .out_of_memory;
                    },
                    .fneg => {
                        const res = out_func.appendInst(arena, b0, .{ .op = .fneg, .ty = if (d.is_f64) .f64 else .f32, .flags = Opcode.fneg.defaultFlags(), .arg0 = a }) orelse return .out_of_memory;
                        if (!emitWriteFp(arena, out_func, b0, d.rd, res, d.is_f64)) return .out_of_memory;
                    },
                    .fsqrt => {
                        const res = out_func.appendInst(arena, b0, .{ .op = .fsqrt, .ty = if (d.is_f64) .f64 else .f32, .flags = Opcode.fsqrt.defaultFlags(), .arg0 = a }) orelse return .out_of_memory;
                        if (!emitWriteFp(arena, out_func, b0, d.rd, res, d.is_f64)) return .out_of_memory;
                    },
                    .fcvt_to_s => {
                        const res = if (d.is_f64)
                            (out_func.appendInst(arena, b0, .{ .op = .fdemote, .ty = .f32, .flags = Opcode.fdemote.defaultFlags(), .arg0 = a }) orelse return .out_of_memory)
                        else
                            a;
                        if (!emitWriteFp(arena, out_func, b0, d.rd, res, false)) return .out_of_memory;
                    },
                    .fcvt_to_d => {
                        const res = if (!d.is_f64)
                            (out_func.appendInst(arena, b0, .{ .op = .fpromote, .ty = .f64, .flags = Opcode.fpromote.defaultFlags(), .arg0 = a }) orelse return .out_of_memory)
                        else
                            a;
                        if (!emitWriteFp(arena, out_func, b0, d.rd, res, true)) return .out_of_memory;
                    },
                    .frintn, .frinta => {
                        const res = out_func.appendInst(arena, b0, .{ .op = .fnearest, .ty = if (d.is_f64) .f64 else .f32, .flags = Opcode.fnearest.defaultFlags(), .arg0 = a }) orelse return .out_of_memory;
                        if (!emitWriteFp(arena, out_func, b0, d.rd, res, d.is_f64)) return .out_of_memory;
                    },
                    .frintp => {
                        const res = out_func.appendInst(arena, b0, .{ .op = .fceil, .ty = if (d.is_f64) .f64 else .f32, .flags = Opcode.fceil.defaultFlags(), .arg0 = a }) orelse return .out_of_memory;
                        if (!emitWriteFp(arena, out_func, b0, d.rd, res, d.is_f64)) return .out_of_memory;
                    },
                    .frintm => {
                        const res = out_func.appendInst(arena, b0, .{ .op = .ffloor, .ty = if (d.is_f64) .f64 else .f32, .flags = Opcode.ffloor.defaultFlags(), .arg0 = a }) orelse return .out_of_memory;
                        if (!emitWriteFp(arena, out_func, b0, d.rd, res, d.is_f64)) return .out_of_memory;
                    },
                    .frintz => {
                        const res = out_func.appendInst(arena, b0, .{ .op = .ftrunc, .ty = if (d.is_f64) .f64 else .f32, .flags = Opcode.ftrunc.defaultFlags(), .arg0 = a }) orelse return .out_of_memory;
                        if (!emitWriteFp(arena, out_func, b0, d.rd, res, d.is_f64)) return .out_of_memory;
                    },
                }
            },
            .fp_cmp => |d| {
                // ARMv8-A FCMP NZCV:
                //   ==  : 0110 (Z=1, C=1)
                //   <   : 1000 (N=1)
                //   >   : 0010 (C=1)
                //   NaN : 0011 (C=1, V=1)
                const a = emitReadFp(arena, out_func, b0, d.rn, d.is_f64) orelse return .out_of_memory;
                const b = if (d.is_zero)
                    (if (d.is_f64) blk_z64: {
                        const z = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                        break :blk_z64 out_func.appendInst(arena, b0, .{ .op = .bitcast, .ty = .f64, .flags = Opcode.bitcast.defaultFlags(), .arg0 = z }) orelse return .out_of_memory;
                    } else blk_z32: {
                        const z = out_func.emitConstI32(arena, b0, 0) orelse return .out_of_memory;
                        break :blk_z32 out_func.appendInst(arena, b0, .{ .op = .bitcast, .ty = .f32, .flags = Opcode.bitcast.defaultFlags(), .arg0 = z }) orelse return .out_of_memory;
                    })
                else
                    (emitReadFp(arena, out_func, b0, d.rm, d.is_f64) orelse return .out_of_memory);
                const lt = out_func.emitBinary(arena, b0, .fcmp_lt, .i32, a, b) orelse return .out_of_memory;
                const eq = out_func.emitBinary(arena, b0, .fcmp_eq, .i32, a, b) orelse return .out_of_memory;
                const gt = out_func.emitBinary(arena, b0, .fcmp_gt, .i32, a, b) orelse return .out_of_memory;
                const one32 = out_func.emitConstI32(arena, b0, 1) orelse return .out_of_memory;
                const ord1 = out_func.emitBinary(arena, b0, .bit_or, .i32, lt, eq) orelse return .out_of_memory;
                const ord = out_func.emitBinary(arena, b0, .bit_or, .i32, ord1, gt) orelse return .out_of_memory;
                const unord = out_func.emitBinary(arena, b0, .bit_xor, .i32, ord, one32) orelse return .out_of_memory;
                const ge_or_u = out_func.emitBinary(arena, b0, .bit_xor, .i32, lt, one32) orelse return .out_of_memory;

                const nf = out_func.appendInst(arena, b0, .{ .op = .zext, .ty = .i64, .flags = Opcode.zext.defaultFlags(), .arg0 = lt }) orelse return .out_of_memory;
                const zf = out_func.appendInst(arena, b0, .{ .op = .zext, .ty = .i64, .flags = Opcode.zext.defaultFlags(), .arg0 = eq }) orelse return .out_of_memory;
                const cf = out_func.appendInst(arena, b0, .{ .op = .zext, .ty = .i64, .flags = Opcode.zext.defaultFlags(), .arg0 = ge_or_u }) orelse return .out_of_memory;
                const vf = out_func.appendInst(arena, b0, .{ .op = .zext, .ty = .i64, .flags = Opcode.zext.defaultFlags(), .arg0 = unord }) orelse return .out_of_memory;
                if (!emitSetSlot(arena, out_func, b0, CpuSlots.NF, nf) or
                    !emitSetSlot(arena, out_func, b0, CpuSlots.ZF, zf) or
                    !emitSetSlot(arena, out_func, b0, CpuSlots.CF, cf) or
                    !emitSetSlot(arena, out_func, b0, CpuSlots.VF, vf)) return .out_of_memory;
            },
            .fp_csel => |d| {
                const c = emitEvalCond(arena, out_func, b0, d.cond) orelse return .out_of_memory;
                const a = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                const b = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rm)) orelse return .out_of_memory;
                var sel = out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = a, .arg1 = b, .aux = @intFromEnum(c) }) orelse return .out_of_memory;
                if (!d.is_f64) {
                    const m = out_func.emitConstI64(arena, b0, 0xFFFF_FFFF) orelse return .out_of_memory;
                    sel = out_func.emitBinary(arena, b0, .bit_and, .i64, sel, m) orelse return .out_of_memory;
                }
                if (!emitWriteV(arena, out_func, b0, d.rd, sel, null)) return .out_of_memory;
            },
            .fp_int_cvt => |d| {
                const fty: types_mod.SrkType = if (d.is_f64) .f64 else .f32;
                switch (d.kind) {
                    .scvtf, .ucvtf => {
                        var src = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                        if (d.sf == 0) {
                            src = out_func.appendInst(arena, b0, .{ .op = .trunc, .ty = .i32, .flags = Opcode.trunc.defaultFlags(), .arg0 = src }) orelse return .out_of_memory;
                        }
                        const cvt_op: Opcode = if (d.kind == .scvtf) .fcvt_from_sint else .fcvt_from_uint;
                        const fv = out_func.appendInst(arena, b0, .{ .op = cvt_op, .ty = fty, .flags = cvt_op.defaultFlags(), .arg0 = src }) orelse return .out_of_memory;
                        if (!emitWriteFp(arena, out_func, b0, d.rd, fv, d.is_f64)) return .out_of_memory;
                    },
                    .fcvtzs, .fcvtzu => {
                        const fv = emitReadFp(arena, out_func, b0, d.rn, d.is_f64) orelse return .out_of_memory;
                        const cvt_op: Opcode = if (d.kind == .fcvtzs) .fcvt_to_sint_sat else .fcvt_to_uint_sat;
                        const ity: types_mod.SrkType = if (d.sf == 1) .i64 else .i32;
                        var iv = out_func.appendInst(arena, b0, .{ .op = cvt_op, .ty = ity, .flags = cvt_op.defaultFlags(), .arg0 = fv }) orelse return .out_of_memory;
                        if (d.sf == 0) {
                            iv = out_func.appendInst(arena, b0, .{ .op = .zext, .ty = .i64, .flags = Opcode.zext.defaultFlags(), .arg0 = iv }) orelse return .out_of_memory;
                        }
                        if (!emitWriteReg(arena, out_func, b0, d.rd, iv, d.sf, false)) return .out_of_memory;
                    },
                    .fmov_to_gpr => {
                        const raw = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                        if (!emitWriteReg(arena, out_func, b0, d.rd, raw, d.sf, false)) return .out_of_memory;
                    },
                    .fmov_to_fp => {
                        var raw = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                        if (!d.is_f64) {
                            const m = out_func.emitConstI64(arena, b0, 0xFFFF_FFFF) orelse return .out_of_memory;
                            raw = out_func.emitBinary(arena, b0, .bit_and, .i64, raw, m) orelse return .out_of_memory;
                        }
                        if (!emitWriteV(arena, out_func, b0, d.rd, raw, null)) return .out_of_memory;
                    },
                    .fmov_hi_to_gpr => {
                        const raw = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory;
                        if (!emitWriteReg(arena, out_func, b0, d.rd, raw, 1, false)) return .out_of_memory;
                    },
                    .fmov_hi_to_fp => {
                        const raw = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                        if (!emitSetSlot(arena, out_func, b0, CpuSlots.vHi(d.rd), raw)) return .out_of_memory;
                    },
                }
            },
            .fp_madd => |d| {
                const ty: types_mod.SrkType = if (d.is_f64) .f64 else .f32;
                const rn_v = emitReadFp(arena, out_func, b0, d.rn, d.is_f64) orelse return .out_of_memory;
                const rm_v = emitReadFp(arena, out_func, b0, d.rm, d.is_f64) orelse return .out_of_memory;
                const ra_v = emitReadFp(arena, out_func, b0, d.ra, d.is_f64) orelse return .out_of_memory;
                const prod = out_func.emitBinary(arena, b0, .fmul, ty, rn_v, rm_v) orelse return .out_of_memory;
                const res = out_func.emitBinary(arena, b0, if (d.is_sub) .fsub else .fadd, ty, ra_v, prod) orelse return .out_of_memory;
                if (!emitWriteFp(arena, out_func, b0, d.rd, res, d.is_f64)) return .out_of_memory;
            },
            .neon_bitwise => |d| {
                const a_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                const b_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rm)) orelse return .out_of_memory;
                const all1 = out_func.emitConstI64(arena, b0, -1) orelse return .out_of_memory;
                const r_lo = switch (d.kind) {
                    .bit_and => out_func.emitBinary(arena, b0, .bit_and, .i64, a_lo, b_lo) orelse return .out_of_memory,
                    .bic => blk_b: {
                        const nb = out_func.emitBinary(arena, b0, .bit_xor, .i64, b_lo, all1) orelse return .out_of_memory;
                        break :blk_b out_func.emitBinary(arena, b0, .bit_and, .i64, a_lo, nb) orelse return .out_of_memory;
                    },
                    .orr => out_func.emitBinary(arena, b0, .bit_or, .i64, a_lo, b_lo) orelse return .out_of_memory,
                    .orn => blk_o: {
                        const nb = out_func.emitBinary(arena, b0, .bit_xor, .i64, b_lo, all1) orelse return .out_of_memory;
                        break :blk_o out_func.emitBinary(arena, b0, .bit_or, .i64, a_lo, nb) orelse return .out_of_memory;
                    },
                    .eor => out_func.emitBinary(arena, b0, .bit_xor, .i64, a_lo, b_lo) orelse return .out_of_memory,
                };
                var r_hi: ?ValueId = null;
                if (d.is_128) {
                    const a_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory;
                    const b_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rm)) orelse return .out_of_memory;
                    r_hi = switch (d.kind) {
                        .bit_and => out_func.emitBinary(arena, b0, .bit_and, .i64, a_hi, b_hi) orelse return .out_of_memory,
                        .bic => blk_bh: {
                            const nb = out_func.emitBinary(arena, b0, .bit_xor, .i64, b_hi, all1) orelse return .out_of_memory;
                            break :blk_bh out_func.emitBinary(arena, b0, .bit_and, .i64, a_hi, nb) orelse return .out_of_memory;
                        },
                        .orr => out_func.emitBinary(arena, b0, .bit_or, .i64, a_hi, b_hi) orelse return .out_of_memory,
                        .orn => blk_oh: {
                            const nb = out_func.emitBinary(arena, b0, .bit_xor, .i64, b_hi, all1) orelse return .out_of_memory;
                            break :blk_oh out_func.emitBinary(arena, b0, .bit_or, .i64, a_hi, nb) orelse return .out_of_memory;
                        },
                        .eor => out_func.emitBinary(arena, b0, .bit_xor, .i64, a_hi, b_hi) orelse return .out_of_memory,
                    };
                }
                if (!emitWriteV(arena, out_func, b0, d.rd, r_lo, r_hi)) return .out_of_memory;
            },
            .neon_arith => |d| {
                const a_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                const zero_v = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                const is_zero_cmp = (d.kind == .cmeq_zero or d.kind == .cmgt_zero or d.kind == .cmge_zero or d.kind == .cmlt_zero or d.kind == .cmle_zero);
                const b_lo = if (is_zero_cmp) zero_v else (emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rm)) orelse return .out_of_memory);
                const r_lo = emitNeonHalfOp(arena, out_func, b0, d.size, d.kind, a_lo, b_lo) orelse return .out_of_memory;
                var r_hi: ?ValueId = null;
                if (d.is_128) {
                    const a_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory;
                    const b_hi = if (is_zero_cmp) zero_v else (emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rm)) orelse return .out_of_memory);
                    r_hi = emitNeonHalfOp(arena, out_func, b0, d.size, d.kind, a_hi, b_hi) orelse return .out_of_memory;
                }
                if (!emitWriteV(arena, out_func, b0, d.rd, r_lo, r_hi)) return .out_of_memory;
            },
            .neon_dup_umov => |d| {
                const size: u2 = if ((d.imm5 & 1) != 0) 0 else if ((d.imm5 & 2) != 0) 1 else if ((d.imm5 & 4) != 0) 2 else 3;
                const lane_bits: u7 = @as(u7, 8) << size;
                if (d.is_umov) {
                    const idx: u5 = d.imm5 >> (@as(u3, size) + 1);
                    const bit_off: u7 = @as(u7, idx) * lane_bits;
                    const half = if (bit_off >= 64)
                        (emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory)
                    else
                        (emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory);
                    const sh: u64 = bit_off & 63;
                    const shifted = if (sh == 0) half else blk_sh: {
                        const sv = out_func.emitConstI64(arena, b0, @bitCast(sh)) orelse return .out_of_memory;
                        break :blk_sh out_func.emitBinary(arena, b0, .shr_u, .i64, half, sv) orelse return .out_of_memory;
                    };
                    const res = if (lane_bits == 64) shifted else blk_m: {
                        const mv = out_func.emitConstI64(arena, b0, @bitCast((@as(u64, 1) << @as(u6, @truncate(lane_bits))) - 1)) orelse return .out_of_memory;
                        break :blk_m out_func.emitBinary(arena, b0, .bit_and, .i64, shifted, mv) orelse return .out_of_memory;
                    };
                    if (!emitWriteReg(arena, out_func, b0, d.rd, res, if (size == 3) 1 else 0, false)) return .out_of_memory;
                } else {
                    const src = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                    var splat = src;
                    if (lane_bits < 64) {
                        const mv = out_func.emitConstI64(arena, b0, @bitCast((@as(u64, 1) << @as(u6, @truncate(lane_bits))) - 1)) orelse return .out_of_memory;
                        splat = out_func.emitBinary(arena, b0, .bit_and, .i64, src, mv) orelse return .out_of_memory;
                        var cur_w: u7 = lane_bits;
                        while (cur_w < 64) : (cur_w <<= 1) {
                            const sv = out_func.emitConstI64(arena, b0, cur_w) orelse return .out_of_memory;
                            const hi_p = out_func.emitBinary(arena, b0, .shl, .i64, splat, sv) orelse return .out_of_memory;
                            splat = out_func.emitBinary(arena, b0, .bit_or, .i64, splat, hi_p) orelse return .out_of_memory;
                        }
                    }
                    if (!emitWriteV(arena, out_func, b0, d.rd, splat, if (d.is_128) splat else null)) return .out_of_memory;
                }
            },
            .neon_movi => |d| {
                const c = out_func.emitConstI64(arena, b0, @bitCast(d.val64)) orelse return .out_of_memory;
                if (d.op_kind == .mov) {
                    if (!emitWriteV(arena, out_func, b0, d.rd, c, if (d.is_128) c else null)) return .out_of_memory;
                } else {
                    const cur_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rd)) orelse return .out_of_memory;
                    const mask_c = if (d.op_kind == .bic) (out_func.emitConstI64(arena, b0, @bitCast(~d.val64)) orelse return .out_of_memory) else c;
                    const op_ir: Opcode = if (d.op_kind == .bic) .bit_and else .bit_or;
                    const n_lo = out_func.emitBinary(arena, b0, op_ir, .i64, cur_lo, mask_c) orelse return .out_of_memory;
                    var n_hi: ?ValueId = null;
                    if (d.is_128) {
                        const cur_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rd)) orelse return .out_of_memory;
                        n_hi = out_func.emitBinary(arena, b0, op_ir, .i64, cur_hi, mask_c) orelse return .out_of_memory;
                    }
                    if (!emitWriteV(arena, out_func, b0, d.rd, n_lo, n_hi)) return .out_of_memory;
                }
            },
            .neon_across => |d| {
                // Scalar ADDP Dd, Vn.2D
                if (d.op == .addp_2d) {
                    const lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                    const hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory;
                    const sum = out_func.emitBinary(arena, b0, .add, .i64, lo, hi) orelse return .out_of_memory;
                    if (!emitWriteV(arena, out_func, b0, d.rd, sum, null)) return .out_of_memory;
                } else {
                    // UMINV / UMAXV / UADDLV / SADDLV / ADDV across 8/16/32-bit lanes.
                    if (d.size > 2) return .unimplemented;
                    const lane_bits: u6 = @as(u6, 8) << d.size;
                    const lanes_per_half: usize = @as(usize, 64) / lane_bits;
                    const lane_mask: u64 = (@as(u64, 1) << lane_bits) - 1;
                    const mask_v = out_func.emitConstI64(arena, b0, @bitCast(lane_mask)) orelse return .out_of_memory;
                    const lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                    const hi = if (d.is_128) (emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory) else lo;
                    const total_lanes: usize = if (d.is_128) lanes_per_half * 2 else lanes_per_half;
                    const is_add = (d.op == .uaddlv or d.op == .saddlv or d.op == .addv);
                    const is_signed = (d.op == .saddlv);
                    var acc = out_func.emitBinary(arena, b0, .bit_and, .i64, lo, mask_v) orelse return .out_of_memory;
                    if (is_signed) {
                        const sx_sh = out_func.emitConstI64(arena, b0, 64 - @as(i64, lane_bits)) orelse return .out_of_memory;
                        const up = out_func.emitBinary(arena, b0, .shl, .i64, acc, sx_sh) orelse return .out_of_memory;
                        acc = out_func.emitBinary(arena, b0, .shr_s, .i64, up, sx_sh) orelse return .out_of_memory;
                    }
                    const cmp_op: Opcode = if (d.op == .uminv) .icmp_ult else .icmp_ugt;
                    for (1..total_lanes) |lane| {
                        const half = if (lane >= lanes_per_half) hi else lo;
                        const sh_amt: u64 = @as(u64, @intCast(lane % lanes_per_half)) * lane_bits;
                        const sh_v = out_func.emitConstI64(arena, b0, @bitCast(sh_amt)) orelse return .out_of_memory;
                        const shifted = if (sh_amt == 0) half else (out_func.emitBinary(arena, b0, .shr_u, .i64, half, sh_v) orelse return .out_of_memory);
                        var cur = out_func.emitBinary(arena, b0, .bit_and, .i64, shifted, mask_v) orelse return .out_of_memory;
                        if (is_add) {
                            if (is_signed) {
                                const sx_sh = out_func.emitConstI64(arena, b0, 64 - @as(i64, lane_bits)) orelse return .out_of_memory;
                                const up = out_func.emitBinary(arena, b0, .shl, .i64, cur, sx_sh) orelse return .out_of_memory;
                                cur = out_func.emitBinary(arena, b0, .shr_s, .i64, up, sx_sh) orelse return .out_of_memory;
                            }
                            acc = out_func.emitBinary(arena, b0, .add, .i64, acc, cur) orelse return .out_of_memory;
                        } else {
                            const take = out_func.emitBinary(arena, b0, cmp_op, .i32, cur, acc) orelse return .out_of_memory;
                            acc = out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = cur, .arg1 = acc, .aux = @intFromEnum(take) }) orelse return .out_of_memory;
                        }
                    }
                    if (is_add) {
                        const out_bits: u7 = if (d.op == .addv) @as(u7, lane_bits) else @as(u7, lane_bits) * 2;
                        if (out_bits < 64) {
                            const om = out_func.emitConstI64(arena, b0, @bitCast((@as(u64, 1) << @as(u6, @truncate(out_bits))) - 1)) orelse return .out_of_memory;
                            acc = out_func.emitBinary(arena, b0, .bit_and, .i64, acc, om) orelse return .out_of_memory;
                        }
                    }
                    if (!emitWriteV(arena, out_func, b0, d.rd, acc, null)) return .out_of_memory;
                }
            },
            .neon_shift_imm => |d| {
                if (d.kind == .sshll or d.kind == .ushll) {
                    // Widen 64-bit half (lo if !is_128, hi if is_128) -> 128-bit shifted lanes.
                    const src_half = emitGetSlot(arena, out_func, b0, if (d.is_128) CpuSlots.vHi(d.rn) else CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                    const src_bits: u7 = @as(u7, 8) << d.size;
                    const dst_bits: u7 = src_bits * 2;
                    const count_lanes: usize = @as(usize, 64) / src_bits;
                    const half_lanes: usize = count_lanes / 2;
                    const smask: u64 = (@as(u64, 1) << @as(u6, @truncate(src_bits))) - 1;
                    const dmask: u64 = if (dst_bits == 64) ~@as(u64, 0) else ((@as(u64, 1) << @as(u6, @truncate(dst_bits))) - 1);
                    const smask_v = out_func.emitConstI64(arena, b0, @bitCast(smask)) orelse return .out_of_memory;
                    const dmask_v = out_func.emitConstI64(arena, b0, @bitCast(dmask)) orelse return .out_of_memory;
                    const sh_v = out_func.emitConstI64(arena, b0, d.shift) orelse return .out_of_memory;
                    var r_lo = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                    var r_hi = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                    for (0..count_lanes) |lane| {
                        const s_sh: i64 = @as(i64, @intCast(lane)) * src_bits;
                        const s_shifted = if (s_sh == 0) src_half else (out_func.emitBinary(arena, b0, .shr_u, .i64, src_half, out_func.emitConstI64(arena, b0, s_sh) orelse return .out_of_memory) orelse return .out_of_memory);
                        var elem = out_func.emitBinary(arena, b0, .bit_and, .i64, s_shifted, smask_v) orelse return .out_of_memory;
                        if (d.kind == .sshll) {
                            const sx = out_func.emitConstI64(arena, b0, 64 - @as(i64, src_bits)) orelse return .out_of_memory;
                            elem = out_func.emitBinary(arena, b0, .shr_s, .i64, out_func.emitBinary(arena, b0, .shl, .i64, elem, sx) orelse return .out_of_memory, sx) orelse return .out_of_memory;
                        }
                        if (d.shift != 0) elem = out_func.emitBinary(arena, b0, .shl, .i64, elem, sh_v) orelse return .out_of_memory;
                        if (dst_bits < 64) elem = out_func.emitBinary(arena, b0, .bit_and, .i64, elem, dmask_v) orelse return .out_of_memory;
                        const d_sh: i64 = @as(i64, @intCast(lane % half_lanes)) * dst_bits;
                        const placed = if (d_sh == 0) elem else (out_func.emitBinary(arena, b0, .shl, .i64, elem, out_func.emitConstI64(arena, b0, d_sh) orelse return .out_of_memory) orelse return .out_of_memory);
                        if (lane >= half_lanes) {
                            r_hi = if (lane == half_lanes) placed else (out_func.emitBinary(arena, b0, .bit_or, .i64, r_hi, placed) orelse return .out_of_memory);
                        } else {
                            r_lo = if (lane == 0) placed else (out_func.emitBinary(arena, b0, .bit_or, .i64, r_lo, placed) orelse return .out_of_memory);
                        }
                    }
                    if (!emitWriteV(arena, out_func, b0, d.rd, r_lo, r_hi)) return .out_of_memory;
                } else {
                const emitHalfShift = struct {
                    fn run(
                        ar: *arena_mod.PalArena,
                        f: *func_mod.SrkFunc,
                        blk: BlockId,
                        sz: u2,
                        sh: u6,
                        kind: @FieldType(@FieldType(decoder.A64Insn, "neon_shift_imm"), "kind"),
                        src: ValueId,
                        acc_in: ValueId,
                    ) ?ValueId {
                        const sh_v = f.emitConstI64(ar, blk, sh) orelse return null;
                        if (sz == 3) {
                            const shifted = switch (kind) {
                                .shl, .sli => f.emitBinary(ar, blk, .shl, .i64, src, sh_v) orelse return null,
                                .ushr, .usra, .sri => f.emitBinary(ar, blk, .shr_u, .i64, src, sh_v) orelse return null,
                                .sshr, .ssra => f.emitBinary(ar, blk, .shr_s, .i64, src, sh_v) orelse return null,
                                else => unreachable,
                            };
                            if (kind == .ssra or kind == .usra) {
                                return f.emitBinary(ar, blk, .add, .i64, acc_in, shifted);
                            }
                            if (kind == .sri or kind == .sli) {
                                const ins_mask: u64 = if (kind == .sri) (~@as(u64, 0) >> sh) else (~@as(u64, 0) << sh);
                                const km = f.emitConstI64(ar, blk, @bitCast(~ins_mask)) orelse return null;
                                const im = f.emitConstI64(ar, blk, @bitCast(ins_mask)) orelse return null;
                                const kept = f.emitBinary(ar, blk, .bit_and, .i64, acc_in, km) orelse return null;
                                const ins_v = f.emitBinary(ar, blk, .bit_and, .i64, shifted, im) orelse return null;
                                return f.emitBinary(ar, blk, .bit_or, .i64, kept, ins_v);
                            }
                            return shifted;
                        }
                        const lbits: u6 = @as(u6, 8) << sz;
                        const lcnt: usize = @as(usize, 64) / lbits;
                        const lmask: u64 = (@as(u64, 1) << lbits) - 1;
                        const mask_v = f.emitConstI64(ar, blk, @bitCast(lmask)) orelse return null;
                        var acc = f.emitConstI64(ar, blk, 0) orelse return null;
                        for (0..lcnt) |lane| {
                            const bit_off: u64 = @as(u64, @intCast(lane)) * lbits;
                            const bo_v = f.emitConstI64(ar, blk, @bitCast(bit_off)) orelse return null;
                            const a_sh = if (bit_off == 0) src else (f.emitBinary(ar, blk, .shr_u, .i64, src, bo_v) orelse return null);
                            var lane_v = f.emitBinary(ar, blk, .bit_and, .i64, a_sh, mask_v) orelse return null;
                            if (kind == .sshr or kind == .ssra) {
                                const sx_sh = f.emitConstI64(ar, blk, 64 - @as(i64, lbits)) orelse return null;
                                const l_up = f.emitBinary(ar, blk, .shl, .i64, lane_v, sx_sh) orelse return null;
                                const l_dn = f.emitBinary(ar, blk, .shr_s, .i64, l_up, sx_sh) orelse return null;
                                lane_v = f.emitBinary(ar, blk, .shr_s, .i64, l_dn, sh_v) orelse return null;
                            } else if (kind == .shl or kind == .sli) {
                                lane_v = f.emitBinary(ar, blk, .shl, .i64, lane_v, sh_v) orelse return null;
                            } else {
                                lane_v = f.emitBinary(ar, blk, .shr_u, .i64, lane_v, sh_v) orelse return null;
                            }
                            if (kind == .ssra or kind == .usra) {
                                const d_sh = if (bit_off == 0) acc_in else (f.emitBinary(ar, blk, .shr_u, .i64, acc_in, bo_v) orelse return null);
                                const d_l = f.emitBinary(ar, blk, .bit_and, .i64, d_sh, mask_v) orelse return null;
                                lane_v = f.emitBinary(ar, blk, .add, .i64, d_l, lane_v) orelse return null;
                            } else if (kind == .sri or kind == .sli) {
                                const d_sh = if (bit_off == 0) acc_in else (f.emitBinary(ar, blk, .shr_u, .i64, acc_in, bo_v) orelse return null);
                                const d_l = f.emitBinary(ar, blk, .bit_and, .i64, d_sh, mask_v) orelse return null;
                                const ins_mask: u64 = if (kind == .sri) (lmask >> sh) else ((lmask << sh) & lmask);
                                const km = f.emitConstI64(ar, blk, @bitCast(~ins_mask & lmask)) orelse return null;
                                const im = f.emitConstI64(ar, blk, @bitCast(ins_mask)) orelse return null;
                                const kept = f.emitBinary(ar, blk, .bit_and, .i64, d_l, km) orelse return null;
                                const ins_v = f.emitBinary(ar, blk, .bit_and, .i64, lane_v, im) orelse return null;
                                lane_v = f.emitBinary(ar, blk, .bit_or, .i64, kept, ins_v) orelse return null;
                            }
                            lane_v = f.emitBinary(ar, blk, .bit_and, .i64, lane_v, mask_v) orelse return null;
                            const placed = if (bit_off == 0) lane_v else (f.emitBinary(ar, blk, .shl, .i64, lane_v, bo_v) orelse return null);
                            acc = if (lane == 0) placed else (f.emitBinary(ar, blk, .bit_or, .i64, acc, placed) orelse return null);
                        }
                        return acc;
                    }
                };
                const s_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                const d_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rd)) orelse return .out_of_memory;
                const r_lo = emitHalfShift.run(arena, out_func, b0, d.size, d.shift, d.kind, s_lo, d_lo) orelse return .out_of_memory;
                var r_hi: ?ValueId = null;
                if (d.is_128) {
                    const s_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory;
                    const d_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rd)) orelse return .out_of_memory;
                    r_hi = emitHalfShift.run(arena, out_func, b0, d.size, d.shift, d.kind, s_hi, d_hi) orelse return .out_of_memory;
                }
                if (!emitWriteV(arena, out_func, b0, d.rd, r_lo, r_hi)) return .out_of_memory;
                }
            },
            .neon_bsl => |d| {
                const all1 = out_func.emitConstI64(arena, b0, -1) orelse return .out_of_memory;
                const bslHalf = struct {
                    fn run(ar: *arena_mod.PalArena, f: *func_mod.SrkFunc, blk: BlockId, kind: @FieldType(@FieldType(decoder.A64Insn, "neon_bsl"), "kind"), vd: ValueId, vn: ValueId, vm: ValueId, ones: ValueId) ?ValueId {
                        const mask = switch (kind) {
                            .bsl => vd,
                            .bit => vm,
                            .bif => f.emitBinary(ar, blk, .bit_xor, .i64, vm, ones) orelse return null,
                        };
                        const t_val = vn;
                        const f_val = if (kind == .bsl) vm else vd;
                        const nmask = f.emitBinary(ar, blk, .bit_xor, .i64, mask, ones) orelse return null;
                        const p1 = f.emitBinary(ar, blk, .bit_and, .i64, t_val, mask) orelse return null;
                        const p2 = f.emitBinary(ar, blk, .bit_and, .i64, f_val, nmask) orelse return null;
                        return f.emitBinary(ar, blk, .bit_or, .i64, p1, p2);
                    }
                };
                const d_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rd)) orelse return .out_of_memory;
                const n_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                const m_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rm)) orelse return .out_of_memory;
                const r_lo = bslHalf.run(arena, out_func, b0, d.kind, d_lo, n_lo, m_lo, all1) orelse return .out_of_memory;
                var r_hi: ?ValueId = null;
                if (d.is_128) {
                    const d_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rd)) orelse return .out_of_memory;
                    const n_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory;
                    const m_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rm)) orelse return .out_of_memory;
                    r_hi = bslHalf.run(arena, out_func, b0, d.kind, d_hi, n_hi, m_hi, all1) orelse return .out_of_memory;
                }
                if (!emitWriteV(arena, out_func, b0, d.rd, r_lo, r_hi)) return .out_of_memory;
            },
            .neon_ext => |d| {
                const n_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                const m_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rm)) orelse return .out_of_memory;
                if (!d.is_128) {
                    const sh: u6 = @as(u6, d.imm4 & 7) * 8;
                    const res = if (sh == 0) n_lo else blk_e8: {
                        const sv = out_func.emitConstI64(arena, b0, sh) orelse return .out_of_memory;
                        const rsv = out_func.emitConstI64(arena, b0, 64 - @as(i64, sh)) orelse return .out_of_memory;
                        const lo_p = out_func.emitBinary(arena, b0, .shr_u, .i64, n_lo, sv) orelse return .out_of_memory;
                        const hi_p = out_func.emitBinary(arena, b0, .shl, .i64, m_lo, rsv) orelse return .out_of_memory;
                        break :blk_e8 out_func.emitBinary(arena, b0, .bit_or, .i64, lo_p, hi_p) orelse return .out_of_memory;
                    };
                    if (!emitWriteV(arena, out_func, b0, d.rd, res, null)) return .out_of_memory;
                } else {
                    const n_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory;
                    const m_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rm)) orelse return .out_of_memory;
                    const idx = d.imm4;
                    var r_lo: ValueId = undefined;
                    var r_hi: ValueId = undefined;
                    if (idx == 0) {
                        r_lo = n_lo;
                        r_hi = n_hi;
                    } else if (idx == 8) {
                        r_lo = n_hi;
                        r_hi = m_lo;
                    } else if (idx < 8) {
                        const sh = out_func.emitConstI64(arena, b0, @as(i64, idx) * 8) orelse return .out_of_memory;
                        const rsh = out_func.emitConstI64(arena, b0, 64 - @as(i64, idx) * 8) orelse return .out_of_memory;
                        const l1 = out_func.emitBinary(arena, b0, .shr_u, .i64, n_lo, sh) orelse return .out_of_memory;
                        const l2 = out_func.emitBinary(arena, b0, .shl, .i64, n_hi, rsh) orelse return .out_of_memory;
                        r_lo = out_func.emitBinary(arena, b0, .bit_or, .i64, l1, l2) orelse return .out_of_memory;
                        const h1 = out_func.emitBinary(arena, b0, .shr_u, .i64, n_hi, sh) orelse return .out_of_memory;
                        const h2 = out_func.emitBinary(arena, b0, .shl, .i64, m_lo, rsh) orelse return .out_of_memory;
                        r_hi = out_func.emitBinary(arena, b0, .bit_or, .i64, h1, h2) orelse return .out_of_memory;
                    } else {
                        const k = idx - 8;
                        const sh = out_func.emitConstI64(arena, b0, @as(i64, k) * 8) orelse return .out_of_memory;
                        const rsh = out_func.emitConstI64(arena, b0, 64 - @as(i64, k) * 8) orelse return .out_of_memory;
                        const l1 = out_func.emitBinary(arena, b0, .shr_u, .i64, n_hi, sh) orelse return .out_of_memory;
                        const l2 = out_func.emitBinary(arena, b0, .shl, .i64, m_lo, rsh) orelse return .out_of_memory;
                        r_lo = out_func.emitBinary(arena, b0, .bit_or, .i64, l1, l2) orelse return .out_of_memory;
                        const h1 = out_func.emitBinary(arena, b0, .shr_u, .i64, m_lo, sh) orelse return .out_of_memory;
                        const h2 = out_func.emitBinary(arena, b0, .shl, .i64, m_hi, rsh) orelse return .out_of_memory;
                        r_hi = out_func.emitBinary(arena, b0, .bit_or, .i64, h1, h2) orelse return .out_of_memory;
                    }
                    if (!emitWriteV(arena, out_func, b0, d.rd, r_lo, r_hi)) return .out_of_memory;
                }
            },
            .neon_ins_elem => |d| {
                const size: u2 = if ((d.imm5 & 1) != 0) 0 else if ((d.imm5 & 2) != 0) 1 else if ((d.imm5 & 4) != 0) 2 else 3;
                const lbits: u7 = @as(u7, 8) << size;
                const dst_idx: u5 = d.imm5 >> (@as(u3, size) + 1);
                const dst_bit: u7 = @as(u7, dst_idx) * lbits;
                const elem_val = if (d.is_gpr)
                    (emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory)
                else blk_el: {
                    const src_idx: u4 = d.imm4 >> @as(u2, size);
                    const src_bit: u7 = @as(u7, src_idx) * lbits;
                    const half = if (src_bit >= 64)
                        (emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory)
                    else
                        (emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory);
                    const sh = src_bit & 63;
                    break :blk_el if (sh == 0) half else blk_s: {
                        const sv = out_func.emitConstI64(arena, b0, sh) orelse return .out_of_memory;
                        break :blk_s out_func.emitBinary(arena, b0, .shr_u, .i64, half, sv) orelse return .out_of_memory;
                    };
                };
                const target_slot = if (dst_bit >= 64) CpuSlots.vHi(d.rd) else CpuSlots.vLo(d.rd);
                if (lbits == 64) {
                    if (!emitSetSlot(arena, out_func, b0, target_slot, elem_val)) return .out_of_memory;
                } else {
                    const sh: u6 = @truncate(dst_bit & 63);
                    const lmask: u64 = (@as(u64, 1) << @as(u6, @truncate(lbits))) - 1;
                    const cur = emitGetSlot(arena, out_func, b0, target_slot) orelse return .out_of_memory;
                    const clr_mask = out_func.emitConstI64(arena, b0, @bitCast(~(lmask << sh))) orelse return .out_of_memory;
                    const val_mask = out_func.emitConstI64(arena, b0, @bitCast(lmask)) orelse return .out_of_memory;
                    const masked_v = out_func.emitBinary(arena, b0, .bit_and, .i64, elem_val, val_mask) orelse return .out_of_memory;
                    const placed = if (sh == 0) masked_v else blk_p: {
                        const sv = out_func.emitConstI64(arena, b0, sh) orelse return .out_of_memory;
                        break :blk_p out_func.emitBinary(arena, b0, .shl, .i64, masked_v, sv) orelse return .out_of_memory;
                    };
                    const cleared = out_func.emitBinary(arena, b0, .bit_and, .i64, cur, clr_mask) orelse return .out_of_memory;
                    const merged = out_func.emitBinary(arena, b0, .bit_or, .i64, cleared, placed) orelse return .out_of_memory;
                    if (!emitSetSlot(arena, out_func, b0, target_slot, merged)) return .out_of_memory;
                }
            },
            .neon_permute => |d| {
                const lbits: u7 = @as(u7, 8) << d.size;
                const lanes_per_half: usize = @as(usize, 64) / lbits;
                const total_lanes: usize = if (d.is_128) lanes_per_half * 2 else lanes_per_half;
                const lmask: u64 = if (lbits == 64) ~@as(u64, 0) else ((@as(u64, 1) << @as(u6, @truncate(lbits))) - 1);
                const mask_v = out_func.emitConstI64(arena, b0, @bitCast(lmask)) orelse return .out_of_memory;
                const n_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                const n_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory;
                const m_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rm)) orelse return .out_of_memory;
                const m_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rm)) orelse return .out_of_memory;

                var r_lo = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                var r_hi = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                const pairs = total_lanes / 2;
                for (0..total_lanes) |dst_lane| {
                    var from_m = false;
                    var src_lane: usize = 0;
                    switch (d.kind) {
                        .zip1 => {
                            from_m = (dst_lane & 1) != 0;
                            src_lane = dst_lane / 2;
                        },
                        .zip2 => {
                            from_m = (dst_lane & 1) != 0;
                            src_lane = pairs + (dst_lane / 2);
                        },
                        .uzp1 => {
                            from_m = dst_lane >= pairs;
                            src_lane = (dst_lane % pairs) * 2;
                        },
                        .uzp2 => {
                            from_m = dst_lane >= pairs;
                            src_lane = (dst_lane % pairs) * 2 + 1;
                        },
                        .trn1 => {
                            from_m = (dst_lane & 1) != 0;
                            src_lane = dst_lane & ~@as(usize, 1);
                        },
                        .trn2 => {
                            from_m = (dst_lane & 1) != 0;
                            src_lane = (dst_lane & ~@as(usize, 1)) + 1;
                        },
                    }
                    const src_half = if (from_m)
                        (if (src_lane >= lanes_per_half) m_hi else m_lo)
                    else
                        (if (src_lane >= lanes_per_half) n_hi else n_lo);
                    const s_sh: u64 = @as(u64, @intCast(src_lane % lanes_per_half)) * lbits;
                    const shifted = if (s_sh == 0) src_half else blk_sh: {
                        const sv = out_func.emitConstI64(arena, b0, @bitCast(s_sh)) orelse return .out_of_memory;
                        break :blk_sh out_func.emitBinary(arena, b0, .shr_u, .i64, src_half, sv) orelse return .out_of_memory;
                    };
                    const elem = if (lbits == 64) shifted else (out_func.emitBinary(arena, b0, .bit_and, .i64, shifted, mask_v) orelse return .out_of_memory);
                    const d_sh: u64 = @as(u64, @intCast(dst_lane % lanes_per_half)) * lbits;
                    const placed = if (d_sh == 0) elem else blk_pl: {
                        const dv = out_func.emitConstI64(arena, b0, @bitCast(d_sh)) orelse return .out_of_memory;
                        break :blk_pl out_func.emitBinary(arena, b0, .shl, .i64, elem, dv) orelse return .out_of_memory;
                    };
                    if (dst_lane >= lanes_per_half) {
                        r_hi = if (dst_lane == lanes_per_half) placed else (out_func.emitBinary(arena, b0, .bit_or, .i64, r_hi, placed) orelse return .out_of_memory);
                    } else {
                        r_lo = if (dst_lane == 0) placed else (out_func.emitBinary(arena, b0, .bit_or, .i64, r_lo, placed) orelse return .out_of_memory);
                    }
                }
                if (!emitWriteV(arena, out_func, b0, d.rd, r_lo, if (d.is_128) r_hi else null)) return .out_of_memory;
            },
            .neon_dup_elem => |d| {
                const size: u2 = if ((d.imm5 & 1) != 0) 0 else if ((d.imm5 & 2) != 0) 1 else if ((d.imm5 & 4) != 0) 2 else 3;
                const lbits: u7 = @as(u7, 8) << size;
                const idx: u5 = d.imm5 >> (@as(u3, size) + 1);
                const bit_off: u7 = @as(u7, idx) * lbits;
                const src_half = if (bit_off >= 64)
                    (emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory)
                else
                    (emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory);
                const sh = bit_off & 63;
                const shifted = if (sh == 0) src_half else blk_s: {
                    const sv = out_func.emitConstI64(arena, b0, sh) orelse return .out_of_memory;
                    break :blk_s out_func.emitBinary(arena, b0, .shr_u, .i64, src_half, sv) orelse return .out_of_memory;
                };
                var elem = if (lbits == 64) shifted else blk_m: {
                    const mv = out_func.emitConstI64(arena, b0, @bitCast((@as(u64, 1) << @as(u6, @truncate(lbits))) - 1)) orelse return .out_of_memory;
                    break :blk_m out_func.emitBinary(arena, b0, .bit_and, .i64, shifted, mv) orelse return .out_of_memory;
                };
                if (d.is_scalar) {
                    if (!emitWriteV(arena, out_func, b0, d.rd, elem, null)) return .out_of_memory;
                } else {
                    var cur_w: u7 = lbits;
                    while (cur_w < 64) : (cur_w <<= 1) {
                        const sv = out_func.emitConstI64(arena, b0, cur_w) orelse return .out_of_memory;
                        const hi_p = out_func.emitBinary(arena, b0, .shl, .i64, elem, sv) orelse return .out_of_memory;
                        elem = out_func.emitBinary(arena, b0, .bit_or, .i64, elem, hi_p) orelse return .out_of_memory;
                    }
                    if (!emitWriteV(arena, out_func, b0, d.rd, elem, if (d.is_128) elem else null)) return .out_of_memory;
                }
            },
            .neon_misc1 => |d| {
                const all1 = out_func.emitConstI64(arena, b0, -1) orelse return .out_of_memory;
                const s_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                const s_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory;
                if (d.kind == .xtn) {
                    // Narrow 128-bit source (8h/4s/2d) -> 64-bit packed result (8b/4h/2s).
                    const dst_bits: u7 = @as(u7, 8) << d.size;
                    const src_bits: u7 = dst_bits * 2;
                    const count_lanes: usize = @as(usize, 64) / dst_bits;
                    const half_lanes: usize = count_lanes / 2;
                    const dmask: u64 = (@as(u64, 1) << @as(u6, @truncate(dst_bits))) - 1;
                    const mask_v = out_func.emitConstI64(arena, b0, @bitCast(dmask)) orelse return .out_of_memory;
                    var packed_v = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                    for (0..count_lanes) |lane| {
                        const sh_half = if (lane >= half_lanes) s_hi else s_lo;
                        const s_sh: i64 = @as(i64, @intCast(lane % half_lanes)) * src_bits;
                        const shifted = if (s_sh == 0) sh_half else (out_func.emitBinary(arena, b0, .shr_u, .i64, sh_half, out_func.emitConstI64(arena, b0, s_sh) orelse return .out_of_memory) orelse return .out_of_memory);
                        const elem = out_func.emitBinary(arena, b0, .bit_and, .i64, shifted, mask_v) orelse return .out_of_memory;
                        const d_sh: i64 = @as(i64, @intCast(lane)) * dst_bits;
                        const placed = if (d_sh == 0) elem else (out_func.emitBinary(arena, b0, .shl, .i64, elem, out_func.emitConstI64(arena, b0, d_sh) orelse return .out_of_memory) orelse return .out_of_memory);
                        packed_v = if (lane == 0) placed else (out_func.emitBinary(arena, b0, .bit_or, .i64, packed_v, placed) orelse return .out_of_memory);
                    }
                    if (d.is_128) {
                        if (!emitSetSlot(arena, out_func, b0, CpuSlots.vHi(d.rd), packed_v)) return .out_of_memory;
                    } else {
                        if (!emitWriteV(arena, out_func, b0, d.rd, packed_v, null)) return .out_of_memory;
                    }
                } else {
                    const miscHalf = struct {
                    fn run(ar: *arena_mod.PalArena, f: *func_mod.SrkFunc, blk: BlockId, sz: u2, kind: @FieldType(@FieldType(decoder.A64Insn, "neon_misc1"), "kind"), src: ValueId, ones: ValueId) ?ValueId {
                        switch (kind) {
                            .not_op => return f.emitBinary(ar, blk, .bit_xor, .i64, src, ones),
                            .fabs_vec, .fneg_vec => {
                                const sign_mask: u64 = if ((sz & 1) != 0) 0x8000_0000_0000_0000 else 0x8000_0000_8000_0000;
                                const mask_v = f.emitConstI64(ar, blk, @bitCast(if (kind == .fabs_vec) ~sign_mask else sign_mask)) orelse return null;
                                return f.emitBinary(ar, blk, if (kind == .fabs_vec) .bit_and else .bit_xor, .i64, src, mask_v);
                            },
                            .rev64 => {
                                if (sz == 0) return f.appendInst(ar, blk, .{ .op = .bswap, .ty = .i64, .flags = Opcode.bswap.defaultFlags(), .arg0 = src });
                                if (sz == 2) {
                                    const c32 = f.emitConstI64(ar, blk, 32) orelse return null;
                                    const lo = f.emitBinary(ar, blk, .shr_u, .i64, src, c32) orelse return null;
                                    const hi = f.emitBinary(ar, blk, .shl, .i64, src, c32) orelse return null;
                                    return f.emitBinary(ar, blk, .bit_or, .i64, lo, hi);
                                }
                                return src;
                            },
                            .cnt => {
                                // Per-byte popcnt across 8 bytes of `src`.
                                const m8 = f.emitConstI64(ar, blk, 0xFF) orelse return null;
                                var acc = f.emitConstI64(ar, blk, 0) orelse return null;
                                for (0..8) |b| {
                                    const sv = f.emitConstI64(ar, blk, @intCast(b * 8)) orelse return null;
                                    const sh = if (b == 0) src else (f.emitBinary(ar, blk, .shr_u, .i64, src, sv) orelse return null);
                                    const byte_v = f.emitBinary(ar, blk, .bit_and, .i64, sh, m8) orelse return null;
                                    const pc_v = f.appendInst(ar, blk, .{ .op = .popcnt, .ty = .i64, .flags = Opcode.popcnt.defaultFlags(), .arg0 = byte_v }) orelse return null;
                                    const placed = if (b == 0) pc_v else (f.emitBinary(ar, blk, .shl, .i64, pc_v, sv) orelse return null);
                                    acc = if (b == 0) placed else (f.emitBinary(ar, blk, .bit_or, .i64, acc, placed) orelse return null);
                                }
                                return acc;
                            },
                            .neg_op, .abs_op => {
                                const zero = f.emitConstI64(ar, blk, 0) orelse return null;
                                if (sz == 3) {
                                    const neg = f.emitBinary(ar, blk, .sub, .i64, zero, src) orelse return null;
                                    if (kind == .neg_op) return neg;
                                    const is_neg = f.emitBinary(ar, blk, .icmp_slt, .i32, src, zero) orelse return null;
                                    return f.appendInst(ar, blk, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = neg, .arg1 = src, .aux = @intFromEnum(is_neg) });
                                }
                                const lbits: u6 = @as(u6, 8) << sz;
                                const lcnt: usize = @as(usize, 64) / lbits;
                                const lmask: u64 = (@as(u64, 1) << lbits) - 1;
                                const mask_v = f.emitConstI64(ar, blk, @bitCast(lmask)) orelse return null;
                                var acc = zero;
                                for (0..lcnt) |lane| {
                                    const bo: i64 = @as(i64, @intCast(lane)) * lbits;
                                    const bo_v = f.emitConstI64(ar, blk, bo) orelse return null;
                                    const sh = if (bo == 0) src else (f.emitBinary(ar, blk, .shr_u, .i64, src, bo_v) orelse return null);
                                    const raw_l = f.emitBinary(ar, blk, .bit_and, .i64, sh, mask_v) orelse return null;
                                    const neg_l = f.emitBinary(ar, blk, .bit_and, .i64, f.emitBinary(ar, blk, .sub, .i64, zero, raw_l) orelse return null, mask_v) orelse return null;
                                    const res_l = if (kind == .neg_op) neg_l else blk_ab: {
                                        const sbit = f.emitConstI64(ar, blk, @bitCast(@as(u64, 1) << (lbits - 1))) orelse return null;
                                        const is_n = f.emitBinary(ar, blk, .icmp_ne, .i32, f.emitBinary(ar, blk, .bit_and, .i64, raw_l, sbit) orelse return null, zero) orelse return null;
                                        break :blk_ab f.appendInst(ar, blk, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = neg_l, .arg1 = raw_l, .aux = @intFromEnum(is_n) }) orelse return null;
                                    };
                                    const placed = if (bo == 0) res_l else (f.emitBinary(ar, blk, .shl, .i64, res_l, bo_v) orelse return null);
                                    acc = if (lane == 0) placed else (f.emitBinary(ar, blk, .bit_or, .i64, acc, placed) orelse return null);
                                }
                                return acc;
                            },
                            else => return src,
                        }
                    }
                };
                    const r_lo = miscHalf.run(arena, out_func, b0, d.size, d.kind, s_lo, all1) orelse return .out_of_memory;
                    const r_hi = if (d.is_128) (miscHalf.run(arena, out_func, b0, d.size, d.kind, s_hi, all1) orelse return .out_of_memory) else null;
                    if (!emitWriteV(arena, out_func, b0, d.rd, r_lo, r_hi)) return .out_of_memory;
                }
            },
            .neon_3same => |d| {
                const lbits: u7 = @as(u7, 8) << d.size;
                const lanes_per_half: usize = @as(usize, 64) / lbits;
                const total_lanes: usize = if (d.is_128) lanes_per_half * 2 else lanes_per_half;
                const lmask: u64 = if (lbits == 64) ~@as(u64, 0) else ((@as(u64, 1) << @as(u6, @truncate(lbits))) - 1);
                const mask_v = out_func.emitConstI64(arena, b0, @bitCast(lmask)) orelse return .out_of_memory;
                const zero_v = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                const n_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                const n_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory;
                const m_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rm)) orelse return .out_of_memory;
                const m_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rm)) orelse return .out_of_memory;

                const is_pairwise = (d.kind == .smaxp or d.kind == .sminp or d.kind == .umaxp or d.kind == .uminp or d.kind == .addp);
                const is_signed = (d.kind == .cmgt or d.kind == .cmge or d.kind == .smax or d.kind == .smin or d.kind == .smaxp or d.kind == .sminp or d.kind == .sshl);
                const pairs = total_lanes / 2;

                var r_lo = zero_v;
                var r_hi = zero_v;
                for (0..total_lanes) |lane| {
                    var a_half: ValueId = undefined;
                    var a_idx: usize = undefined;
                    var b_half: ValueId = undefined;
                    var b_idx: usize = undefined;
                    if (is_pairwise) {
                        const from_m = lane >= pairs;
                        const p_idx = (lane % pairs) * 2;
                        a_half = if (from_m) (if (p_idx >= lanes_per_half) m_hi else m_lo) else (if (p_idx >= lanes_per_half) n_hi else n_lo);
                        a_idx = p_idx % lanes_per_half;
                        b_half = if (from_m) (if (p_idx + 1 >= lanes_per_half) m_hi else m_lo) else (if (p_idx + 1 >= lanes_per_half) n_hi else n_lo);
                        b_idx = (p_idx + 1) % lanes_per_half;
                    } else {
                        a_half = if (lane >= lanes_per_half) n_hi else n_lo;
                        a_idx = lane % lanes_per_half;
                        b_half = if (lane >= lanes_per_half) m_hi else m_lo;
                        b_idx = lane % lanes_per_half;
                    }
                    const a_sh = @as(i64, @intCast(a_idx)) * lbits;
                    const b_sh = @as(i64, @intCast(b_idx)) * lbits;
                    var a_l = if (a_sh == 0) a_half else (out_func.emitBinary(arena, b0, .shr_u, .i64, a_half, out_func.emitConstI64(arena, b0, a_sh) orelse return .out_of_memory) orelse return .out_of_memory);
                    var b_l = if (b_sh == 0) b_half else (out_func.emitBinary(arena, b0, .shr_u, .i64, b_half, out_func.emitConstI64(arena, b0, b_sh) orelse return .out_of_memory) orelse return .out_of_memory);
                    if (lbits < 64) {
                        a_l = out_func.emitBinary(arena, b0, .bit_and, .i64, a_l, mask_v) orelse return .out_of_memory;
                        b_l = out_func.emitBinary(arena, b0, .bit_and, .i64, b_l, mask_v) orelse return .out_of_memory;
                        if (is_signed) {
                            const sx = out_func.emitConstI64(arena, b0, 64 - @as(i64, lbits)) orelse return .out_of_memory;
                            a_l = out_func.emitBinary(arena, b0, .shr_s, .i64, out_func.emitBinary(arena, b0, .shl, .i64, a_l, sx) orelse return .out_of_memory, sx) orelse return .out_of_memory;
                            b_l = out_func.emitBinary(arena, b0, .shr_s, .i64, out_func.emitBinary(arena, b0, .shl, .i64, b_l, sx) orelse return .out_of_memory, sx) orelse return .out_of_memory;
                        }
                    }
                    var res_l: ValueId = switch (d.kind) {
                        .mul => out_func.emitBinary(arena, b0, .mul, .i64, a_l, b_l) orelse return .out_of_memory,
                        .addp => out_func.emitBinary(arena, b0, .add, .i64, a_l, b_l) orelse return .out_of_memory,
                        .cmtst => blk_ct: {
                            const prod = out_func.emitBinary(arena, b0, .bit_and, .i64, a_l, b_l) orelse return .out_of_memory;
                            const nz = out_func.emitBinary(arena, b0, .icmp_ne, .i32, prod, zero_v) orelse return .out_of_memory;
                            break :blk_ct out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = mask_v, .arg1 = zero_v, .aux = @intFromEnum(nz) }) orelse return .out_of_memory;
                        },
                        .cmgt, .cmge, .cmhi, .cmhs => blk_cm: {
                            const cop: Opcode = switch (d.kind) {
                                .cmgt => .icmp_sgt,
                                .cmge => .icmp_sge,
                                .cmhi => .icmp_ugt,
                                .cmhs => .icmp_uge,
                                else => unreachable,
                            };
                            const c = out_func.emitBinary(arena, b0, cop, .i32, a_l, b_l) orelse return .out_of_memory;
                            break :blk_cm out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = mask_v, .arg1 = zero_v, .aux = @intFromEnum(c) }) orelse return .out_of_memory;
                        },
                        .smax, .smin, .umax, .umin, .smaxp, .sminp, .umaxp, .uminp => blk_mm: {
                            const cop: Opcode = switch (d.kind) {
                                .smax, .smaxp => .icmp_sgt,
                                .smin, .sminp => .icmp_slt,
                                .umax, .umaxp => .icmp_ugt,
                                .umin, .uminp => .icmp_ult,
                                else => unreachable,
                            };
                            const c = out_func.emitBinary(arena, b0, cop, .i32, a_l, b_l) orelse return .out_of_memory;
                            break :blk_mm out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = a_l, .arg1 = b_l, .aux = @intFromEnum(c) }) orelse return .out_of_memory;
                        },
                        .sshl, .ushl => blk_shl: {
                            // Low signed 8-bit byte of Rm lane is the shift count:
                            //   shift >= 0: left shift by shift (0 if shift >= lbits)
                            //   shift <  0: right shift by -shift (arithmetic for sshl, logical for ushl)
                            const sh8 = out_func.appendInst(arena, b0, .{ .op = .extend8_s, .ty = .i64, .flags = Opcode.extend8_s.defaultFlags(), .arg0 = b_l }) orelse return .out_of_memory;
                            const is_neg = out_func.emitBinary(arena, b0, .icmp_slt, .i32, sh8, zero_v) orelse return .out_of_memory;
                            const lbits_v = out_func.emitConstI64(arena, b0, @intCast(lbits)) orelse return .out_of_memory;
                            // Left shift path (shift >= 0)
                            const l_in_range = out_func.emitBinary(arena, b0, .icmp_slt, .i32, sh8, lbits_v) orelse return .out_of_memory;
                            const l_val = out_func.emitBinary(arena, b0, .shl, .i64, a_l, sh8) orelse return .out_of_memory;
                            const l_res = out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = l_val, .arg1 = zero_v, .aux = @intFromEnum(l_in_range) }) orelse return .out_of_memory;
                            // Right shift path (shift < 0 -> ramt = -sh8)
                            const ramt = out_func.emitBinary(arena, b0, .sub, .i64, zero_v, sh8) orelse return .out_of_memory;
                            const r_in_range = out_func.emitBinary(arena, b0, .icmp_slt, .i32, ramt, lbits_v) orelse return .out_of_memory;
                            const r_val = out_func.emitBinary(arena, b0, if (d.kind == .sshl) .shr_s else .shr_u, .i64, a_l, ramt) orelse return .out_of_memory;
                            const r_oob = if (d.kind == .sshl) blk_oob: {
                                const c63 = out_func.emitConstI64(arena, b0, 63) orelse return .out_of_memory;
                                break :blk_oob out_func.emitBinary(arena, b0, .shr_s, .i64, a_l, c63) orelse return .out_of_memory;
                            } else zero_v;
                            const r_res = out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = r_val, .arg1 = r_oob, .aux = @intFromEnum(r_in_range) }) orelse return .out_of_memory;
                            break :blk_shl out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = r_res, .arg1 = l_res, .aux = @intFromEnum(is_neg) }) orelse return .out_of_memory;
                        },
                    };
                    if (lbits < 64) {
                        res_l = out_func.emitBinary(arena, b0, .bit_and, .i64, res_l, mask_v) orelse return .out_of_memory;
                    }
                    const d_sh = @as(i64, @intCast(lane % lanes_per_half)) * lbits;
                    const placed = if (d_sh == 0) res_l else (out_func.emitBinary(arena, b0, .shl, .i64, res_l, out_func.emitConstI64(arena, b0, d_sh) orelse return .out_of_memory) orelse return .out_of_memory);
                    if (lane >= lanes_per_half) {
                        r_hi = if (lane == lanes_per_half) placed else (out_func.emitBinary(arena, b0, .bit_or, .i64, r_hi, placed) orelse return .out_of_memory);
                    } else {
                        r_lo = if (lane == 0) placed else (out_func.emitBinary(arena, b0, .bit_or, .i64, r_lo, placed) orelse return .out_of_memory);
                    }
                }
                if (!emitWriteV(arena, out_func, b0, d.rd, r_lo, if (d.is_128) r_hi else null)) return .out_of_memory;
            },
            .neon_3diff => |d| {
                const n_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                const n_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rn)) orelse return .out_of_memory;
                const m_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rm)) orelse return .out_of_memory;
                const m_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rm)) orelse return .out_of_memory;
                const src_bits: u7 = @as(u7, 8) << d.size; // 8, 16, 32
                const dst_bits: u7 = src_bits * 2; // 16, 32, 64
                const dst_lanes: usize = @as(usize, 128) / dst_bits; // 8, 4, 2
                const lanes_per_half = dst_lanes / 2;
                const src_mask: u64 = (@as(u64, 1) << @as(u6, @truncate(src_bits))) - 1;
                const dst_mask: u64 = if (dst_bits == 64) ~@as(u64, 0) else ((@as(u64, 1) << @as(u6, @truncate(dst_bits))) - 1);
                const smask_v = out_func.emitConstI64(arena, b0, @bitCast(src_mask)) orelse return .out_of_memory;
                const dmask_v = out_func.emitConstI64(arena, b0, @bitCast(dst_mask)) orelse return .out_of_memory;
                const zero_v = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                const sx_v = out_func.emitConstI64(arena, b0, 64 - @as(i64, src_bits)) orelse return .out_of_memory;
                const n_narrow = if (d.is_high) n_hi else n_lo;
                const m_narrow = if (d.is_high) m_hi else m_lo;
                var r_lo = zero_v;
                var r_hi = zero_v;
                for (0..dst_lanes) |lane| {
                    var a_l: ValueId = undefined;
                    if (d.is_wide) {
                        const a_half = if (lane >= lanes_per_half) n_hi else n_lo;
                        const a_sh = @as(i64, @intCast(lane % lanes_per_half)) * dst_bits;
                        a_l = if (a_sh == 0) a_half else (out_func.emitBinary(arena, b0, .shr_u, .i64, a_half, out_func.emitConstI64(arena, b0, a_sh) orelse return .out_of_memory) orelse return .out_of_memory);
                        if (dst_bits < 64) {
                            a_l = out_func.emitBinary(arena, b0, .bit_and, .i64, a_l, dmask_v) orelse return .out_of_memory;
                        }
                    } else {
                        const a_sh = @as(i64, @intCast(lane)) * src_bits;
                        a_l = if (a_sh == 0) n_narrow else (out_func.emitBinary(arena, b0, .shr_u, .i64, n_narrow, out_func.emitConstI64(arena, b0, a_sh) orelse return .out_of_memory) orelse return .out_of_memory);
                        a_l = out_func.emitBinary(arena, b0, .bit_and, .i64, a_l, smask_v) orelse return .out_of_memory;
                        if (d.is_signed) {
                            a_l = out_func.emitBinary(arena, b0, .shr_s, .i64, out_func.emitBinary(arena, b0, .shl, .i64, a_l, sx_v) orelse return .out_of_memory, sx_v) orelse return .out_of_memory;
                        }
                    }
                    const b_sh = @as(i64, @intCast(lane)) * src_bits;
                    var b_l = if (b_sh == 0) m_narrow else (out_func.emitBinary(arena, b0, .shr_u, .i64, m_narrow, out_func.emitConstI64(arena, b0, b_sh) orelse return .out_of_memory) orelse return .out_of_memory);
                    b_l = out_func.emitBinary(arena, b0, .bit_and, .i64, b_l, smask_v) orelse return .out_of_memory;
                    if (d.is_signed) {
                        b_l = out_func.emitBinary(arena, b0, .shr_s, .i64, out_func.emitBinary(arena, b0, .shl, .i64, b_l, sx_v) orelse return .out_of_memory, sx_v) orelse return .out_of_memory;
                    }
                    var res_l = out_func.emitBinary(arena, b0, if (d.is_sub) .sub else .add, .i64, a_l, b_l) orelse return .out_of_memory;
                    if (dst_bits < 64) {
                        res_l = out_func.emitBinary(arena, b0, .bit_and, .i64, res_l, dmask_v) orelse return .out_of_memory;
                    }
                    const d_sh = @as(i64, @intCast(lane % lanes_per_half)) * dst_bits;
                    const placed = if (d_sh == 0) res_l else (out_func.emitBinary(arena, b0, .shl, .i64, res_l, out_func.emitConstI64(arena, b0, d_sh) orelse return .out_of_memory) orelse return .out_of_memory);
                    if (lane >= lanes_per_half) {
                        r_hi = if (lane == lanes_per_half) placed else (out_func.emitBinary(arena, b0, .bit_or, .i64, r_hi, placed) orelse return .out_of_memory);
                    } else {
                        r_lo = if (lane == 0) placed else (out_func.emitBinary(arena, b0, .bit_or, .i64, r_lo, placed) orelse return .out_of_memory);
                    }
                }
                if (!emitWriteV(arena, out_func, b0, d.rd, r_lo, r_hi)) return .out_of_memory;
            },
            .neon_scalar_fcvt => |d| {
                const fty: types_mod.SrkType = if (d.is_f64) .f64 else .f32;
                switch (d.kind) {
                    .scvtf, .ucvtf => {
                        var src = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rn)) orelse return .out_of_memory;
                        if (!d.is_f64) {
                            src = out_func.appendInst(arena, b0, .{ .op = .trunc, .ty = .i32, .flags = Opcode.trunc.defaultFlags(), .arg0 = src }) orelse return .out_of_memory;
                        }
                        const cop: Opcode = if (d.kind == .scvtf) .fcvt_from_sint else .fcvt_from_uint;
                        const fv = out_func.appendInst(arena, b0, .{ .op = cop, .ty = fty, .flags = cop.defaultFlags(), .arg0 = src }) orelse return .out_of_memory;
                        if (!emitWriteFp(arena, out_func, b0, d.rd, fv, d.is_f64)) return .out_of_memory;
                    },
                    .fcvtzs, .fcvtzu => {
                        const fv = emitReadFp(arena, out_func, b0, d.rn, d.is_f64) orelse return .out_of_memory;
                        const cop: Opcode = if (d.kind == .fcvtzs) .fcvt_to_sint_sat else .fcvt_to_uint_sat;
                        const ity: types_mod.SrkType = if (d.is_f64) .i64 else .i32;
                        var iv = out_func.appendInst(arena, b0, .{ .op = cop, .ty = ity, .flags = cop.defaultFlags(), .arg0 = fv }) orelse return .out_of_memory;
                        if (!d.is_f64) {
                            iv = out_func.appendInst(arena, b0, .{ .op = .zext, .ty = .i64, .flags = Opcode.zext.defaultFlags(), .arg0 = iv }) orelse return .out_of_memory;
                        }
                        if (!emitWriteV(arena, out_func, b0, d.rd, iv, null)) return .out_of_memory;
                    },
                }
            },
            .fp_mov_imm => |d| {
                const c = out_func.emitConstI64(arena, b0, @bitCast(d.bits)) orelse return .out_of_memory;
                if (!emitWriteV(arena, out_func, b0, d.rd, c, null)) return .out_of_memory;
            },
            .neon_ld1_st1 => |d| {
                const base = emitReadReg(arena, out_func, b0, d.rn, true) orelse return .out_of_memory;
                const width: u8 = @as(u8, 1) << d.size;
                var total_bytes: u64 = 0;
                if (d.is_single) {
                    if (d.is_replicate) {
                        total_bytes = @as(u64, width) * @as(u64, d.n_regs);
                        var r: u8 = 0;
                        while (r < d.n_regs) : (r += 1) {
                            const off = @as(i64, r) * @as(i64, width);
                            const addr = if (off == 0) base else blk: {
                                const o = out_func.emitConstI64(arena, b0, off) orelse return .out_of_memory;
                                break :blk out_func.emitBinary(arena, b0, .add, .i64, base, o) orelse return .out_of_memory;
                            };
                            var val = out_func.appendInst(arena, b0, .{ .op = .tlb_load, .ty = .i64, .flags = Opcode.tlb_load.defaultFlags(), .arg0 = addr, .aux = width }) orelse return .out_of_memory;
                            const lbits: u7 = @as(u7, 8) << d.size;
                            var cur_w: u7 = lbits;
                            while (cur_w < 64) : (cur_w <<= 1) {
                                const sv = out_func.emitConstI64(arena, b0, cur_w) orelse return .out_of_memory;
                                const hi_p = out_func.emitBinary(arena, b0, .shl, .i64, val, sv) orelse return .out_of_memory;
                                val = out_func.emitBinary(arena, b0, .bit_or, .i64, val, hi_p) orelse return .out_of_memory;
                            }
                            const reg: u5 = @truncate(@as(u8, d.rt) + r);
                            if (!emitWriteV(arena, out_func, b0, reg, val, if (d.is_128) val else null)) return .out_of_memory;
                        }
                    } else {
                        total_bytes = width;
                        const lbits: u7 = @as(u7, 8) << d.size;
                        const bit_off: u7 = @as(u7, d.lane) * lbits;
                        const slot = if (bit_off >= 64) CpuSlots.vHi(d.rt) else CpuSlots.vLo(d.rt);
                        const sh: u6 = @truncate(bit_off & 63);
                        if (d.is_load) {
                            const lv = out_func.appendInst(arena, b0, .{ .op = .tlb_load, .ty = .i64, .flags = Opcode.tlb_load.defaultFlags(), .arg0 = base, .aux = width }) orelse return .out_of_memory;
                            if (lbits == 64) {
                                if (!emitSetSlot(arena, out_func, b0, slot, lv)) return .out_of_memory;
                            } else {
                                const lmask: u64 = (@as(u64, 1) << @as(u6, @truncate(lbits))) - 1;
                                const cur = emitGetSlot(arena, out_func, b0, slot) orelse return .out_of_memory;
                                const clr = out_func.emitConstI64(arena, b0, @bitCast(~(lmask << sh))) orelse return .out_of_memory;
                                const placed = if (sh == 0) lv else (out_func.emitBinary(arena, b0, .shl, .i64, lv, out_func.emitConstI64(arena, b0, sh) orelse return .out_of_memory) orelse return .out_of_memory);
                                const merged = out_func.emitBinary(arena, b0, .bit_or, .i64, out_func.emitBinary(arena, b0, .bit_and, .i64, cur, clr) orelse return .out_of_memory, placed) orelse return .out_of_memory;
                                if (!emitSetSlot(arena, out_func, b0, slot, merged)) return .out_of_memory;
                            }
                        } else {
                            const cur = emitGetSlot(arena, out_func, b0, slot) orelse return .out_of_memory;
                            const val = if (sh == 0) cur else (out_func.emitBinary(arena, b0, .shr_u, .i64, cur, out_func.emitConstI64(arena, b0, sh) orelse return .out_of_memory) orelse return .out_of_memory);
                            _ = out_func.appendInst(arena, b0, .{ .op = .tlb_store, .ty = .void, .flags = Opcode.tlb_store.defaultFlags(), .arg0 = base, .arg1 = val, .aux = width }) orelse return .out_of_memory;
                        }
                    }
                } else {
                    const reg_w: u8 = if (d.is_128) 16 else 8;
                    total_bytes = @as(u64, d.n_regs) * reg_w;
                    for (0..d.n_regs) |ri| {
                        const r: u5 = @truncate((@as(usize, d.rt) + ri) & 31);
                        const off_v = out_func.emitConstI64(arena, b0, @intCast(ri * reg_w)) orelse return .out_of_memory;
                        const ea = if (ri == 0) base else (out_func.emitBinary(arena, b0, .add, .i64, base, off_v) orelse return .out_of_memory);
                        if (!emitFpMemOp(arena, out_func, b0, d.is_load, reg_w, ea, r)) return .out_of_memory;
                    }
                }
                if (d.post_idx) {
                    const delta = if (d.rm == 31)
                        (out_func.emitConstI64(arena, b0, @bitCast(total_bytes)) orelse return .out_of_memory)
                    else
                        (emitReadReg(arena, out_func, b0, d.rm, false) orelse return .out_of_memory);
                    const next_base = out_func.emitBinary(arena, b0, .add, .i64, base, delta) orelse return .out_of_memory;
                    if (!emitWriteReg(arena, out_func, b0, d.rn, next_base, 1, true)) return .out_of_memory;
                }
            },
            .neon_tbl => |d| {
                // Table lookup: for each index byte idx in Rm, pick byte `idx` from {Vn..Vn+n_regs-1} (or 0/Vd if out of range).
                var tbl_lo: [4]ValueId = undefined;
                var tbl_hi: [4]ValueId = undefined;
                for (0..d.n_regs) |ri| {
                    const r: u5 = @truncate((@as(usize, d.rn) + ri) & 31);
                    tbl_lo[ri] = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(r)) orelse return .out_of_memory;
                    tbl_hi[ri] = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(r)) orelse return .out_of_memory;
                }
                const m_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rm)) orelse return .out_of_memory;
                const m_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rm)) orelse return .out_of_memory;
                const d_lo = emitGetSlot(arena, out_func, b0, CpuSlots.vLo(d.rd)) orelse return .out_of_memory;
                const d_hi = emitGetSlot(arena, out_func, b0, CpuSlots.vHi(d.rd)) orelse return .out_of_memory;
                const m8 = out_func.emitConstI64(arena, b0, 0xFF) orelse return .out_of_memory;
                const m7 = out_func.emitConstI64(arena, b0, 7) orelse return .out_of_memory;
                const c3 = out_func.emitConstI64(arena, b0, 3) orelse return .out_of_memory;
                const zero = out_func.emitConstI64(arena, b0, 0) orelse return .out_of_memory;
                const total_bytes: usize = if (d.is_128) 16 else 8;
                var r_lo = zero;
                var r_hi = zero;
                for (0..total_bytes) |bi| {
                    const m_half = if (bi >= 8) m_hi else m_lo;
                    const b_sh: i64 = @intCast((bi & 7) * 8);
                    const sh_v = out_func.emitConstI64(arena, b0, b_sh) orelse return .out_of_memory;
                    const idx_raw = if (b_sh == 0) m_half else (out_func.emitBinary(arena, b0, .shr_u, .i64, m_half, sh_v) orelse return .out_of_memory);
                    const idx_b = out_func.emitBinary(arena, b0, .bit_and, .i64, idx_raw, m8) orelse return .out_of_memory;
                    const bit_in_half = out_func.emitBinary(arena, b0, .shl, .i64, out_func.emitBinary(arena, b0, .bit_and, .i64, idx_b, m7) orelse return .out_of_memory, c3) orelse return .out_of_memory;
                    const half_idx = out_func.emitBinary(arena, b0, .shr_u, .i64, idx_b, c3) orelse return .out_of_memory;

                    var picked = if (d.is_tbx) blk_tbx: {
                        const dh = if (bi >= 8) d_hi else d_lo;
                        const ds = if (b_sh == 0) dh else (out_func.emitBinary(arena, b0, .shr_u, .i64, dh, sh_v) orelse return .out_of_memory);
                        break :blk_tbx out_func.emitBinary(arena, b0, .bit_and, .i64, ds, m8) orelse return .out_of_memory;
                    } else zero;

                    for (0..@as(usize, d.n_regs) * 2) |hi_i| {
                        const src_h = if ((hi_i & 1) == 0) tbl_lo[hi_i >> 1] else tbl_hi[hi_i >> 1];
                        const cand = out_func.emitBinary(arena, b0, .bit_and, .i64, out_func.emitBinary(arena, b0, .shr_u, .i64, src_h, bit_in_half) orelse return .out_of_memory, m8) orelse return .out_of_memory;
                        const hi_c = out_func.emitConstI64(arena, b0, @intCast(hi_i)) orelse return .out_of_memory;
                        const eq = out_func.emitBinary(arena, b0, .icmp_eq, .i32, half_idx, hi_c) orelse return .out_of_memory;
                        picked = out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = cand, .arg1 = picked, .aux = @intFromEnum(eq) }) orelse return .out_of_memory;
                    }
                    const placed = if (b_sh == 0) picked else (out_func.emitBinary(arena, b0, .shl, .i64, picked, sh_v) orelse return .out_of_memory);
                    if (bi >= 8) {
                        r_hi = if (bi == 8) placed else (out_func.emitBinary(arena, b0, .bit_or, .i64, r_hi, placed) orelse return .out_of_memory);
                    } else {
                        r_lo = if (bi == 0) placed else (out_func.emitBinary(arena, b0, .bit_or, .i64, r_lo, placed) orelse return .out_of_memory);
                    }
                }
                if (!emitWriteV(arena, out_func, b0, d.rd, r_lo, if (d.is_128) r_hi else null)) return .out_of_memory;
            },
            .mul_wide => |d| {
                const rn = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                const rm = emitReadReg(arena, out_func, b0, d.rm, false) orelse return .out_of_memory;
                const ra = emitReadReg(arena, out_func, b0, d.ra, false) orelse return .out_of_memory;
                switch (d.kind) {
                    .smaddl, .smsubl => {
                        const a = out_func.appendInst(arena, b0, .{ .op = .extend32_s, .ty = .i64, .flags = Opcode.extend32_s.defaultFlags(), .arg0 = rn }) orelse return .out_of_memory;
                        const b = out_func.appendInst(arena, b0, .{ .op = .extend32_s, .ty = .i64, .flags = Opcode.extend32_s.defaultFlags(), .arg0 = rm }) orelse return .out_of_memory;
                        const prod = out_func.emitBinary(arena, b0, .mul, .i64, a, b) orelse return .out_of_memory;
                        const res = out_func.emitBinary(arena, b0, if (d.kind == .smsubl) .sub else .add, .i64, ra, prod) orelse return .out_of_memory;
                        if (!emitWriteReg(arena, out_func, b0, d.rd, res, 1, false)) return .out_of_memory;
                    },
                    .umaddl, .umsubl => {
                        const m32 = out_func.emitConstI64(arena, b0, 0xFFFF_FFFF) orelse return .out_of_memory;
                        const a = out_func.emitBinary(arena, b0, .bit_and, .i64, rn, m32) orelse return .out_of_memory;
                        const b = out_func.emitBinary(arena, b0, .bit_and, .i64, rm, m32) orelse return .out_of_memory;
                        const prod = out_func.emitBinary(arena, b0, .mul, .i64, a, b) orelse return .out_of_memory;
                        const res = out_func.emitBinary(arena, b0, if (d.kind == .umsubl) .sub else .add, .i64, ra, prod) orelse return .out_of_memory;
                        if (!emitWriteReg(arena, out_func, b0, d.rd, res, 1, false)) return .out_of_memory;
                    },
                    .umulh, .smulh => {
                        // 64x64 -> high 64 via 32-bit partial products:
                        //   a = a_hi*2^32 + a_lo, b = b_hi*2^32 + b_lo
                        //   hi = a_hi*b_hi + (mid1 >> 32) + (mid2 >> 32)
                        const m32 = out_func.emitConstI64(arena, b0, 0xFFFF_FFFF) orelse return .out_of_memory;
                        const c32 = out_func.emitConstI64(arena, b0, 32) orelse return .out_of_memory;
                        const a_lo = out_func.emitBinary(arena, b0, .bit_and, .i64, rn, m32) orelse return .out_of_memory;
                        const a_hi = out_func.emitBinary(arena, b0, .shr_u, .i64, rn, c32) orelse return .out_of_memory;
                        const b_lo = out_func.emitBinary(arena, b0, .bit_and, .i64, rm, m32) orelse return .out_of_memory;
                        const b_hi = out_func.emitBinary(arena, b0, .shr_u, .i64, rm, c32) orelse return .out_of_memory;
                        const p0 = out_func.emitBinary(arena, b0, .mul, .i64, a_lo, b_lo) orelse return .out_of_memory;
                        const p1 = out_func.emitBinary(arena, b0, .mul, .i64, a_hi, b_lo) orelse return .out_of_memory;
                        const p2 = out_func.emitBinary(arena, b0, .mul, .i64, a_lo, b_hi) orelse return .out_of_memory;
                        const p3 = out_func.emitBinary(arena, b0, .mul, .i64, a_hi, b_hi) orelse return .out_of_memory;
                        const p0_hi = out_func.emitBinary(arena, b0, .shr_u, .i64, p0, c32) orelse return .out_of_memory;
                        const p1_lo = out_func.emitBinary(arena, b0, .bit_and, .i64, p1, m32) orelse return .out_of_memory;
                        const p1_hi = out_func.emitBinary(arena, b0, .shr_u, .i64, p1, c32) orelse return .out_of_memory;
                        const p2_lo = out_func.emitBinary(arena, b0, .bit_and, .i64, p2, m32) orelse return .out_of_memory;
                        const p2_hi = out_func.emitBinary(arena, b0, .shr_u, .i64, p2, c32) orelse return .out_of_memory;
                        const mid_s1 = out_func.emitBinary(arena, b0, .add, .i64, p0_hi, p1_lo) orelse return .out_of_memory;
                        const mid_s2 = out_func.emitBinary(arena, b0, .add, .i64, mid_s1, p2_lo) orelse return .out_of_memory;
                        const carry = out_func.emitBinary(arena, b0, .shr_u, .i64, mid_s2, c32) orelse return .out_of_memory;
                        const hi1 = out_func.emitBinary(arena, b0, .add, .i64, p3, p1_hi) orelse return .out_of_memory;
                        const hi2 = out_func.emitBinary(arena, b0, .add, .i64, hi1, p2_hi) orelse return .out_of_memory;
                        var hi = out_func.emitBinary(arena, b0, .add, .i64, hi2, carry) orelse return .out_of_memory;
                        if (d.kind == .smulh) {
                            // Signed adjustment: subtract rm if rn < 0, subtract rn if rm < 0.
                            const c63 = out_func.emitConstI64(arena, b0, 63) orelse return .out_of_memory;
                            const a_neg = out_func.emitBinary(arena, b0, .shr_s, .i64, rn, c63) orelse return .out_of_memory;
                            const b_neg = out_func.emitBinary(arena, b0, .shr_s, .i64, rm, c63) orelse return .out_of_memory;
                            const adj1 = out_func.emitBinary(arena, b0, .bit_and, .i64, a_neg, rm) orelse return .out_of_memory;
                            const adj2 = out_func.emitBinary(arena, b0, .bit_and, .i64, b_neg, rn) orelse return .out_of_memory;
                            const h_s1 = out_func.emitBinary(arena, b0, .sub, .i64, hi, adj1) orelse return .out_of_memory;
                            hi = out_func.emitBinary(arena, b0, .sub, .i64, h_s1, adj2) orelse return .out_of_memory;
                        }
                        if (!emitWriteReg(arena, out_func, b0, d.rd, hi, 1, false)) return .out_of_memory;
                    },
                }
            },
            .adc_sbc => |d| {
                const rn = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                const rm = emitReadReg(arena, out_func, b0, d.rm, false) orelse return .out_of_memory;
                const cf = emitGetSlot(arena, out_func, b0, CpuSlots.CF) orelse return .out_of_memory;
                const res = if (d.is_sub) blk_s: {
                    const one = out_func.emitConstI64(arena, b0, 1) orelse return .out_of_memory;
                    const borrow = out_func.emitBinary(arena, b0, .sub, .i64, one, cf) orelse return .out_of_memory;
                    const t = out_func.emitBinary(arena, b0, .sub, .i64, rn, rm) orelse return .out_of_memory;
                    break :blk_s out_func.emitBinary(arena, b0, .sub, .i64, t, borrow) orelse return .out_of_memory;
                } else blk_a: {
                    const t = out_func.emitBinary(arena, b0, .add, .i64, rn, rm) orelse return .out_of_memory;
                    break :blk_a out_func.emitBinary(arena, b0, .add, .i64, t, cf) orelse return .out_of_memory;
                };
                if (d.set_flags) {
                    if (!emitUpdateFlagsAddSub(arena, out_func, b0, d.sf, d.is_sub, rn, rm, res)) return .out_of_memory;
                }
                if (!emitWriteReg(arena, out_func, b0, d.rd, res, d.sf, false)) return .out_of_memory;
            },
            .ccmp => |d| {
                const c = emitEvalCond(arena, out_func, b0, d.cond) orelse return .out_of_memory;
                const rn = emitReadReg(arena, out_func, b0, d.rn, false) orelse return .out_of_memory;
                const rhs = if (d.is_imm)
                    (out_func.emitConstI64(arena, b0, d.rm_or_imm) orelse return .out_of_memory)
                else
                    (emitReadReg(arena, out_func, b0, d.rm_or_imm, false) orelse return .out_of_memory);
                const res = out_func.emitBinary(arena, b0, if (d.is_cmn) .add else .sub, .i64, rn, rhs) orelse return .out_of_memory;
                // Compute real flags from rn +/- rhs, then select against immediate nzcv if !cond.
                if (!emitUpdateFlagsAddSub(arena, out_func, b0, d.sf, !d.is_cmn, rn, rhs, res)) return .out_of_memory;
                const real_n = emitGetSlot(arena, out_func, b0, CpuSlots.NF) orelse return .out_of_memory;
                const real_z = emitGetSlot(arena, out_func, b0, CpuSlots.ZF) orelse return .out_of_memory;
                const real_c = emitGetSlot(arena, out_func, b0, CpuSlots.CF) orelse return .out_of_memory;
                const real_v = emitGetSlot(arena, out_func, b0, CpuSlots.VF) orelse return .out_of_memory;
                const imm_n = out_func.emitConstI64(arena, b0, (d.nzcv >> 3) & 1) orelse return .out_of_memory;
                const imm_z = out_func.emitConstI64(arena, b0, (d.nzcv >> 2) & 1) orelse return .out_of_memory;
                const imm_c = out_func.emitConstI64(arena, b0, (d.nzcv >> 1) & 1) orelse return .out_of_memory;
                const imm_v = out_func.emitConstI64(arena, b0, d.nzcv & 1) orelse return .out_of_memory;
                const sel_n = out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = real_n, .arg1 = imm_n, .aux = @intFromEnum(c) }) orelse return .out_of_memory;
                const sel_z = out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = real_z, .arg1 = imm_z, .aux = @intFromEnum(c) }) orelse return .out_of_memory;
                const sel_c = out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = real_c, .arg1 = imm_c, .aux = @intFromEnum(c) }) orelse return .out_of_memory;
                const sel_v = out_func.appendInst(arena, b0, .{ .op = .select, .ty = .i64, .flags = Opcode.select.defaultFlags(), .arg0 = real_v, .arg1 = imm_v, .aux = @intFromEnum(c) }) orelse return .out_of_memory;
                if (!emitSetSlot(arena, out_func, b0, CpuSlots.NF, sel_n) or
                    !emitSetSlot(arena, out_func, b0, CpuSlots.ZF, sel_z) or
                    !emitSetSlot(arena, out_func, b0, CpuSlots.CF, sel_c) or
                    !emitSetSlot(arena, out_func, b0, CpuSlots.VF, sel_v)) return .out_of_memory;
            },
            .unknown => |bad_w| {
                if (diag) |dg| {
                    dg.bad_pc = cur_pc;
                    dg.bad_word = bad_w;
                }
                return .unimplemented;
            },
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
    const despatch = @import("../../interp/despatch.zig");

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
        fn onSvc(ctx: ?*anyopaque, _: u16, _: []const u64, _: *u64) despatch.HostCallOutcome {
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

    var env: despatch.InterpEnv = .{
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
        var blk_fn: func_mod.SrkFunc = .{};
        defer blk_fn.deinit(&arena);
        try std.testing.expectEqual(errors.VmError.none, liftBasicBlock(&arena, &mmu, &phys, &tlb, pc, &blk_fn));

        var fiber: frame_mod.Fiber = .{};
        defer fiber.deinit(&arena);
        try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, &blk_fn, &.{}, 0, false));
        try std.testing.expectEqual(frame_mod.FiberState.completed, despatch.runFiber(&env, &fiber));
        pc = fiber.return_value;
    }

    try std.testing.expect(sctx.exited);
    try std.testing.expectEqual(@as(u64, 55), sctx.exit_code);

    // Verify guest stack `[sp]` holds 55 via Sv48Mmu.
    var st_buf: [8]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, mmu.copyOut(&phys, &tlb, stack_va + 256, &st_buf));
    try std.testing.expectEqual(@as(u64, 55), std.mem.readInt(u64, &st_buf, .little));
}

test "ARM64 Frontend lifts and executes scalar FP (f64) and NEON v128 ops over Sv48Mmu" {
    const frame_mod = @import("../../interp/frame.zig");
    const despatch = @import("../../interp/despatch.zig");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var phys = sv48.PhysAlloc.init(arena_mod.TestBacking.vtable(), 2 * 1024 * 1024).?;
    defer phys.deinit();
    var tlb_buf: [64]soft_tlb.SoftTlbEntry = undefined;
    var tlb = soft_tlb.SoftTlb.init(&tlb_buf).?;
    var mmu = sv48.AddressSpace.init(&phys).?;
    defer mmu.deinit(&arena, &phys, &tlb);

    const code_va: u64 = 0x0040_0000;
    const data_va: u64 = 0x0080_0000;
    try std.testing.expect(mmu.mapAnonRange(&phys, &tlb, code_va, sv48.PAGE, sv48.PTE_R | sv48.PTE_W | sv48.PTE_X));
    try std.testing.expect(mmu.mapAnonRange(&phys, &tlb, data_va, sv48.PAGE, sv48.PTE_R | sv48.PTE_W));

    // Seed 16 bytes at data_va with one NUL byte at index 5: [7, 7, 7, 7, 7, 0, 7, ...]
    var mem_init: [16]u8 = @splat(7);
    mem_init[5] = 0;
    try std.testing.expectEqual(errors.VmError.none, mmu.copyIn(&phys, &tlb, data_va, &mem_init));

    // A64 program:
    //   scvtf  d0, x0            (0x9E620000) ; d0 = 6.0
    //   scvtf  d1, x1            (0x9E620021) ; d1 = 7.0
    //   fmul   d2, d0, d1        (0x1E610802) ; d2 = 42.0
    //   fcvtzs x2, d2            (0x9E780042) ; x2 = 42
    //   ldr    q3, [x3, #0]      (0x3DC00063) ; q3 = [7,7,7,7,7,0,7,...]
    //   cmeq   v4.16b, v3.16b,#0 (0x4E209864) ; v4[5] = 0xFF, others 0
    //   umaxv  b5, v4.16b        (0x6E30A885) ; v5.b[0] = 0xFF
    //   umov   w4, v5.b[0]       (0x0E013CA4) ; x4 = 0xFF
    //   movi   v6.16b, #0x11     (0x4F00E626) ; v6 = 0x11 * 16
    //   str    q6, [x3, #16]     (0x3D800466) ; store 16 bytes at data_va + 16
    const insns = [_]u32{
        0x9E62_0000, // scvtf d0, x0
        0x9E62_0021, // scvtf d1, x1
        0x1E61_0802, // fmul d2, d0, d1
        0x9E78_0042, // fcvtzs x2, d2
        0x3DC0_0063, // ldr q3, [x3, #0]
        0x4E20_9864, // cmeq v4.16b, v3.16b, #0
        0x6E30_A885, // umaxv b5, v4.16b
        0x0E01_3CA4, // umov w4, v5.b[0]
        0x4F00_E626, // movi v6.16b, #0x11
        0x3D80_0466, // str q6, [x3, #16]
        0xD65F_03C0, // ret
    };
    var code_bytes: [insns.len * 4]u8 = undefined;
    for (insns, 0..) |w, i| std.mem.writeInt(u32, code_bytes[i * 4 ..][0..4], w, .little);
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

    var cpu_globals: [CpuSlots.TOTAL_SLOTS]u64 = @splat(0);
    cpu_globals[0] = 6;
    cpu_globals[1] = 7;
    cpu_globals[3] = data_va;
    cpu_globals[CpuSlots.PC] = code_va;

    var env: despatch.InterpEnv = .{
        .arena = &arena,
        .globals = &cpu_globals,
        .soft_tlb = &tlb,
        .tlb_fill_ctx = &fctx,
        .tlb_fill_fn = FaultCtx.fill,
    };

    var blk_fn: func_mod.SrkFunc = .{};
    defer blk_fn.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, liftBasicBlock(&arena, &mmu, &phys, &tlb, code_va, &blk_fn));

    var fiber: frame_mod.Fiber = .{};
    defer fiber.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, &blk_fn, &.{}, 0, false));
    try std.testing.expectEqual(frame_mod.FiberState.completed, despatch.runFiber(&env, &fiber));

    try std.testing.expectEqual(@as(u64, 42), cpu_globals[2]);
    try std.testing.expectEqual(@as(u64, 0xFF), cpu_globals[4]);

    var stored: [16]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, mmu.copyOut(&phys, &tlb, data_va + 16, &stored));
    const expected: [16]u8 = @splat(0x11);
    try std.testing.expectEqualSlices(u8, &expected, &stored);
}
