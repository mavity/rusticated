//! Range and guard proof elimination pass (`prove.zig`), inspired by
//! Go SSA's `prove.go`. Eliminates provably-satisfied `guard_true`,
//! `guard_nonnull`, and `guard_bounds` instructions.

const std = @import("std");
const func_mod = @import("../ir/func.zig");
const op_mod = @import("../ir/opcode.zig");

const ValueId = op_mod.ValueId;

fn constU32(f: *const func_mod.IrFunc, v: ValueId) ?u32 {
    if (v.isNone()) return null;
    const inst = f.getInst(v);
    if (inst.op != .const_i32) return null;
    return inst.aux;
}

/// Eliminates provably-redundant guards within each basic block.
/// Returns the number of eliminated guard instructions.
pub fn runProve(f: *func_mod.IrFunc) u32 {
    var eliminated: u32 = 0;

    for (f.blocks.items) |blk| {
        var proven_nonnull: [64]ValueId = @splat(.none);
        var proven_nonnull_count: usize = 0;

        const end = blk.first_inst + blk.inst_count;
        var i: u32 = blk.first_inst;
        while (i < end) : (i += 1) {
            const inst = &f.insts.items[i];
            switch (inst.op) {
                .guard_true => {
                    if (constU32(f, inst.arg0)) |c| {
                        if (c != 0) {
                            inst.op = .nop;
                            inst.arg0 = .none;
                            inst.flags = op_mod.Opcode.nop.defaultFlags();
                            eliminated += 1;
                        }
                    }
                },
                .guard_bounds => {
                    if (constU32(f, inst.arg0)) |idx_v| {
                        if (constU32(f, inst.arg1)) |lim_v| {
                            if (idx_v < lim_v) {
                                inst.op = .nop;
                                inst.arg0 = .none;
                                inst.arg1 = .none;
                                inst.flags = op_mod.Opcode.nop.defaultFlags();
                                eliminated += 1;
                            }
                        }
                    }
                },
                .guard_nonnull => {
                    var already = false;
                    if (constU32(f, inst.arg0)) |c| {
                        if (c != 0) already = true;
                    }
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
                else => {},
            }
        }
    }
    return eliminated;
}

test "runProve eliminates constant bounds checks and redundant nonnull guards" {
    const arena_mod = @import("../core/arena.zig");
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.IrFunc = .{ .id = 1, .param_count = 1, .result_type = .void };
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
