//! Range and guard proof elimination pass (`prove.zig`), inspired by
//! Go SSA's `prove.go`. Eliminates provably-satisfied `guard_true`,
//! `guard_nonnull`, and `guard_bounds` instructions.

const std = @import("std");
const func_mod = @import("../srk/func.zig");
const op_mod = @import("../srk/opcode.zig");

const ValueId = op_mod.ValueId;

fn constU32(f: *const func_mod.SrkFunc, v: ValueId) ?u32 {
    if (v.isNone()) return null;
    const inst = f.getInst(v);
    if (inst.op != .const_i32) return null;
    return inst.aux;
}

fn constI64(f: *const func_mod.SrkFunc, v: ValueId) ?i64 {
    if (v.isNone()) return null;
    const inst = f.getInst(v);
    if (inst.op == .const_i32) return @as(i32, @bitCast(inst.aux));
    if (inst.op == .const_i64 and inst.aux < f.const_u64.items.len) {
        return @bitCast(f.const_u64.items[inst.aux]);
    }
    return null;
}

fn effectiveRange(f: *const func_mod.SrkFunc, v: ValueId) ?struct { min: i64, max: i64 } {
    if (v.isNone()) return null;
    if (constI64(f, v)) |c| return .{ .min = c, .max = c };
    if (f.getFactRange(v)) |r| return .{ .min = r.min, .max = r.max };
    const ff = f.getFactFlags(v);
    if (ff.is_bool) return .{ .min = 0, .max = 1 };
    if (ff.non_negative) {
        const ty = f.getInst(v).ty;
        const max_v: i64 = if (ty == .i32) std.math.maxInt(i32) else std.math.maxInt(i64);
        return .{ .min = 0, .max = max_v };
    }
    return null;
}

fn isProvenNonZero(f: *const func_mod.SrkFunc, v: ValueId) bool {
    if (v.isNone()) return false;
    if (constU32(f, v)) |c| return c != 0;
    if (f.getFactFlags(v).non_null) return true;
    if (f.getFactRange(v)) |r| {
        if (r.min > 0 or r.max < 0) return true;
    }
    return false;
}

fn isProvenNonNegative(f: *const func_mod.SrkFunc, v: ValueId) bool {
    if (v.isNone()) return false;
    const ff = f.getFactFlags(v);
    if (ff.is_bool or ff.non_negative) return true;
    if (effectiveRange(f, v)) |r| return r.min >= 0;
    return false;
}

fn hasSingleUse(f: *const func_mod.SrkFunc, target: ValueId) bool {
    var uses: u32 = 0;
    for (f.insts.items) |ins| {
        if (ins.arg0 == target) uses += 1;
        if (ins.arg1 == target) uses += 1;
        if (uses > 1) return false;
        if ((ins.op == .select or ins.op == .lin_memory_copy or ins.op == .lin_memory_fill or ins.op == .lin_atomic_cmpxchg) and ins.aux == @intFromEnum(target)) {
            uses += 1;
            if (uses > 1) return false;
        }
        if (ins.op == .call or ins.op == .call_host or ins.op == .call_indirect) {
            if (ins.aux < f.call_spans.items.len) {
                const sp = f.call_spans.items[ins.aux];
                for (f.arg_pool.items[sp.start .. sp.start + sp.count]) |av| {
                    if (av == target) {
                        uses += 1;
                        if (uses > 1) return false;
                    }
                }
            }
        }
    }
    return uses == 1;
}

fn fitsType(ty: func_mod.SrkType, lo: i128, hi: i128) bool {
    return switch (ty) {
        .i32 => lo >= std.math.minInt(i32) and hi <= std.math.maxInt(i32),
        .i64 => lo >= std.math.minInt(i64) and hi <= std.math.maxInt(i64),
        else => false,
    };
}

/// Eliminates provably-redundant guards, downgrades non-overflowing `*_ovf` ops,
/// and strength-reduces `non_negative` power-of-2 `sdiv`/`srem` within each basic block.
/// Returns the number of eliminated or simplified instructions.
pub fn runProve(f: *func_mod.SrkFunc) u32 {
    var eliminated: u32 = 0;

    const max_blocks: usize = 256;
    const max_nn: usize = 16;
    const num_blocks = f.blocks.items.len;
    const undef_dom: u32 = std.math.maxInt(u32);

    // Compute immediate dominators (`idom`) via Cooper-Harvey-Kennedy iterative
    // dataflow so `proven_nonnull` propagates across all dominated CFG blocks
    // (including diamonds and loops), not just single-predecessor chains.
    var idom: [max_blocks]u32 = @splat(undef_dom);
    var blk_nn: [max_blocks][max_nn]ValueId = @splat(@splat(.none));
    var blk_nn_len: [max_blocks]u8 = @splat(0);

    if (num_blocks > 0 and num_blocks <= max_blocks) {
        idom[0] = 0;
        var changed = true;
        var iters: usize = 0;
        while (changed and iters < 32) : (iters += 1) {
            changed = false;
            var bi: usize = 1;
            while (bi < num_blocks) : (bi += 1) {
                var new_idom: u32 = undef_dom;
                for (f.blocks.items, 0..) |pb, pi| {
                    const is_pred = (pb.succ_count >= 1 and !pb.succ0.isNone() and pb.succ0.index() == bi) or
                        (pb.succ_count >= 2 and !pb.succ1.isNone() and pb.succ1.index() == bi);
                    if (!is_pred) continue;
                    if (idom[pi] == undef_dom) continue;
                    if (new_idom == undef_dom) {
                        new_idom = @intCast(pi);
                    } else {
                        var a: u32 = new_idom;
                        var b: u32 = @intCast(pi);
                        var guard: usize = 0;
                        while (a != b and guard < max_blocks * 2) : (guard += 1) {
                            while (a > b) a = if (idom[a] != undef_dom) idom[a] else 0;
                            while (b > a) b = if (idom[b] != undef_dom) idom[b] else 0;
                        }
                        new_idom = a;
                    }
                }
                if (new_idom != undef_dom and new_idom != idom[bi]) {
                    idom[bi] = new_idom;
                    changed = true;
                }
            }
        }
    }

    for (f.blocks.items, 0..) |blk, bi| {
        var proven_nonnull: [64]ValueId = @splat(.none);
        var proven_nonnull_count: usize = 0;

        if (num_blocks <= max_blocks and bi > 0 and idom[bi] != undef_dom and idom[bi] < bi) {
            const p = idom[bi];
            const plen: usize = blk_nn_len[p];
            for (0..plen) |k| {
                if (proven_nonnull_count < proven_nonnull.len) {
                    proven_nonnull[proven_nonnull_count] = blk_nn[p][k];
                    proven_nonnull_count += 1;
                }
            }
        }

        const end = blk.first_inst + blk.inst_count;
        var i: u32 = blk.first_inst;
        while (i < end) : (i += 1) {
            const inst = &f.insts.items[i];
            switch (inst.op) {
                .guard_true => {
                    if (isProvenNonZero(f, inst.arg0)) {
                        inst.op = .nop;
                        inst.arg0 = .none;
                        inst.flags = op_mod.Opcode.nop.defaultFlags();
                        eliminated += 1;
                    }
                },
                .guard_bounds => {
                    var ok = false;
                    if (constU32(f, inst.arg0)) |idx_v| {
                        if (constU32(f, inst.arg1)) |lim_v| {
                            if (idx_v < lim_v) ok = true;
                        }
                    }
                    if (!ok) {
                        if (effectiveRange(f, inst.arg0)) |ir| {
                            if (effectiveRange(f, inst.arg1)) |lr| {
                                if (ir.min >= 0 and ir.max < lr.min) ok = true;
                            }
                        }
                    }
                    if (ok) {
                        inst.op = .nop;
                        inst.arg0 = .none;
                        inst.arg1 = .none;
                        inst.flags = op_mod.Opcode.nop.defaultFlags();
                        eliminated += 1;
                    }
                },
                .guard_nonnull => {
                    var already = isProvenNonZero(f, inst.arg0);
                    if (!already) {
                        for (proven_nonnull[0..proven_nonnull_count]) |pv| {
                            if (pv == inst.arg0) {
                                already = true;
                                break;
                            }
                        }
                    }
                    if (already) {
                        inst.op = .nop;
                        inst.arg0 = .none;
                        inst.flags = op_mod.Opcode.nop.defaultFlags();
                        eliminated += 1;
                    } else if (proven_nonnull_count < proven_nonnull.len) {
                        proven_nonnull[proven_nonnull_count] = inst.arg0;
                        proven_nonnull_count += 1;
                    }
                },
                .add_ovf, .sub_ovf, .mul_ovf => {
                    if (effectiveRange(f, inst.arg0)) |r0| {
                        if (effectiveRange(f, inst.arg1)) |r1| {
                            const a0: i128 = r0.min;
                            const a1: i128 = r0.max;
                            const b0: i128 = r1.min;
                            const b1: i128 = r1.max;
                            var lo: i128 = 0;
                            var hi: i128 = 0;
                            const plain_op: op_mod.Opcode = switch (inst.op) {
                                .add_ovf => blk_op: {
                                    lo = a0 + b0;
                                    hi = a1 + b1;
                                    break :blk_op .add;
                                },
                                .sub_ovf => blk_op: {
                                    lo = a0 - b1;
                                    hi = a1 - b0;
                                    break :blk_op .sub;
                                },
                                .mul_ovf => blk_op: {
                                    const p0 = a0 * b0;
                                    const p1 = a0 * b1;
                                    const p2 = a1 * b0;
                                    const p3 = a1 * b1;
                                    lo = @min(@min(p0, p1), @min(p2, p3));
                                    hi = @max(@max(p0, p1), @max(p2, p3));
                                    break :blk_op .mul;
                                },
                                else => unreachable,
                            };
                            if (fitsType(inst.ty, lo, hi)) {
                                inst.op = plain_op;
                                inst.flags = plain_op.defaultFlags();
                                eliminated += 1;
                            }
                        }
                    }
                },
                .sdiv, .srem => {
                    if (isProvenNonNegative(f, inst.arg0)) {
                        if (constI64(f, inst.arg1)) |div_v| {
                            if (div_v > 0 and (div_v & (div_v - 1)) == 0 and hasSingleUse(f, inst.arg1)) {
                                const d_inst = &f.insts.items[inst.arg1.index()];
                                if (inst.op == .sdiv and d_inst.op == .const_i32) {
                                    const shift: u32 = @intCast(@ctz(@as(u64, @intCast(div_v))));
                                    d_inst.aux = shift;
                                    inst.op = .shr_u;
                                    inst.flags = op_mod.Opcode.shr_u.defaultFlags();
                                    eliminated += 1;
                                } else if (inst.op == .srem and d_inst.op == .const_i32) {
                                    d_inst.aux = @intCast(div_v - 1);
                                    inst.op = .bit_and;
                                    inst.flags = op_mod.Opcode.bit_and.defaultFlags();
                                    eliminated += 1;
                                }
                            }
                        }
                    }
                },
                else => {},
            }
        }

        if (num_blocks <= max_blocks) {
            const copy_len = @min(proven_nonnull_count, max_nn);
            for (0..copy_len) |k| {
                blk_nn[bi][k] = proven_nonnull[k];
            }
            blk_nn_len[bi] = @intCast(copy_len);
        }
    }
    return eliminated;
}

test "runProve eliminates constant bounds checks and redundant nonnull guards" {
    const arena_mod = @import("../core/arena.zig");
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.SrkFunc = .{ .id = 1, .param_count = 1, .result_type = .void };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const p = f.emitBlockParam(&arena, b0, .gc_ref).?;
    const c3 = f.emitConstI32(&arena, b0, 3).?;
    const c10 = f.emitConstI32(&arena, b0, 10).?;
    const gb = f.appendInst(&arena, b0, .{ .op = .guard_bounds, .ty = .void, .flags = op_mod.Opcode.guard_bounds.defaultFlags(), .arg0 = c3, .arg1 = c10 }).?;
    const g1 = f.appendInst(&arena, b0, .{ .op = .guard_nonnull, .ty = .void, .flags = op_mod.Opcode.guard_nonnull.defaultFlags(), .arg0 = p }).?;
    const g2 = f.appendInst(&arena, b0, .{ .op = .guard_nonnull, .ty = .void, .flags = op_mod.Opcode.guard_nonnull.defaultFlags(), .arg0 = p }).?;
    _ = f.emitRet(&arena, b0, .none).?;

    const elim = runProve(&f);
    try std.testing.expectEqual(@as(u32, 2), elim);
    try std.testing.expectEqual(op_mod.Opcode.nop, f.getInst(gb).op);
    try std.testing.expectEqual(op_mod.Opcode.guard_nonnull, f.getInst(g1).op);
    try std.testing.expectEqual(op_mod.Opcode.nop, f.getInst(g2).op);
}

test "runProve uses sparse ValueFacts for BCE, ovf downgrade, and single-use sdiv/srem" {
    const arena_mod = @import("../core/arena.zig");
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.SrkFunc = .{ .id = 2, .param_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const idx = f.emitBlockParam(&arena, b0, .i32).?;
    const lim = f.emitBlockParam(&arena, b0, .i32).?;
    try std.testing.expect(f.setFactRange(&arena, idx, 0, 9));
    try std.testing.expect(f.setFactRange(&arena, lim, 10, 100));
    try std.testing.expect(f.setFactFlags(&arena, lim, .{ .non_null = true }));

    const gb = f.appendInst(&arena, b0, .{ .op = .guard_bounds, .ty = .void, .flags = op_mod.Opcode.guard_bounds.defaultFlags(), .arg0 = idx, .arg1 = lim }).?;
    const gn = f.appendInst(&arena, b0, .{ .op = .guard_nonnull, .ty = .void, .flags = op_mod.Opcode.guard_nonnull.defaultFlags(), .arg0 = lim }).?;
    const ao = f.appendInst(&arena, b0, .{ .op = .add_ovf, .ty = .i32, .flags = op_mod.Opcode.add_ovf.defaultFlags(), .arg0 = idx, .arg1 = lim }).?;
    const c8 = f.emitConstI32(&arena, b0, 8).?;
    const sd = f.appendInst(&arena, b0, .{ .op = .sdiv, .ty = .i32, .flags = op_mod.Opcode.sdiv.defaultFlags(), .arg0 = idx, .arg1 = c8 }).?;
    // Shared constant must NOT be mutated by strength reduction.
    const c4_shared = f.emitConstI32(&arena, b0, 4).?;
    const sr_shared = f.appendInst(&arena, b0, .{ .op = .srem, .ty = .i32, .flags = op_mod.Opcode.srem.defaultFlags(), .arg0 = idx, .arg1 = c4_shared }).?;
    const sum = f.emitBinary(&arena, b0, .add, .i32, sr_shared, c4_shared).?;
    _ = f.emitRet(&arena, b0, sum).?;

    const elim = runProve(&f);
    try std.testing.expectEqual(@as(u32, 4), elim);
    try std.testing.expectEqual(op_mod.Opcode.nop, f.getInst(gb).op);
    try std.testing.expectEqual(op_mod.Opcode.nop, f.getInst(gn).op);
    try std.testing.expectEqual(op_mod.Opcode.add, f.getInst(ao).op);
    try std.testing.expectEqual(op_mod.Opcode.shr_u, f.getInst(sd).op);
    try std.testing.expectEqual(@as(u32, 3), f.getInst(c8).aux);
    try std.testing.expectEqual(op_mod.Opcode.srem, f.getInst(sr_shared).op);
    try std.testing.expectEqual(@as(u32, 4), f.getInst(c4_shared).aux);
}
