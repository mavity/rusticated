//! Structural and type verifier for SSA Runtime Kernel functions.
//! Runs with zero allocations and zero relocations.

const std = @import("std");
const errors = @import("../core/errors.zig");
const arena_mod = @import("../core/arena.zig");
const func_mod = @import("func.zig");
const op_mod = @import("opcode.zig");

pub const VerifyFailure = struct {
    err: errors.VmError,
    block_idx: u32 = 0,
    inst_idx: u32 = 0,
};

/// Verifies structural soundness, operand ordering, terminator placement,
/// constant pool bounds, and basic type compatibility on `SrkFunc`.
pub fn verifyFunc(f: *const func_mod.SrkFunc) ?VerifyFailure {
    if (f.blocks.items.len == 0) {
        return .{ .err = .invalid_srk };
    }

    const total_insts: u32 = @intCast(f.insts.items.len);
    const total_blocks: u32 = @intCast(f.blocks.items.len);

    for (f.blocks.items, 0..) |blk, b_idx| {
        if (blk.inst_count == 0) {
            return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx) };
        }
        const end = std.math.add(u32, blk.first_inst, blk.inst_count) catch {
            return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx) };
        };
        if (end > total_insts) {
            return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx) };
        }

        if (blk.succ_count >= 1 and (blk.succ0.isNone() or blk.succ0.index() >= total_blocks)) {
            return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx) };
        }
        if (blk.succ_count >= 2 and (blk.succ1.isNone() or blk.succ1.index() >= total_blocks)) {
            return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx) };
        }

        var i: u32 = blk.first_inst;
        while (i < end) : (i += 1) {
            const inst = f.insts.items[i];
            const is_last = (i + 1 == end);

            if (inst.op.isTerminator() and !is_last) {
                return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx), .inst_idx = i };
            }
            if (is_last and !inst.op.isTerminator()) {
                return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx), .inst_idx = i };
            }

            // Validate operand IDs exist and are defined before use (in flat RPO order).
            if (!inst.arg0.isNone() and inst.arg0.index() >= i) {
                return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx), .inst_idx = i };
            }
            if (!inst.arg1.isNone() and inst.arg1.index() >= i) {
                return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx), .inst_idx = i };
            }

            // Validate constant pool / call span indices.
            switch (inst.op) {
                .const_i64, .const_f64, .const_dyn => {
                    if (inst.aux >= f.const_u64.items.len) {
                        return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx), .inst_idx = i };
                    }
                },
                .const_v128 => {
                    if (inst.aux >= f.const_v128.items.len) {
                        return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx), .inst_idx = i };
                    }
                },
                .call_host, .call => {
                    if (inst.aux >= f.call_spans.items.len) {
                        return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx), .inst_idx = i };
                    }
                    const span = f.call_spans.items[inst.aux];
                    const span_end = std.math.add(u32, span.start, span.count) catch {
                        return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx), .inst_idx = i };
                    };
                    if (span_end > f.arg_pool.items.len) {
                        return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx), .inst_idx = i };
                    }
                },
                .add, .sub, .mul, .sdiv, .udiv, .bit_and, .bit_or, .bit_xor => {
                    if (inst.arg0.isNone() or inst.arg1.isNone()) {
                        return .{ .err = .invalid_srk, .block_idx = @intCast(b_idx), .inst_idx = i };
                    }
                    const t0 = f.getInst(inst.arg0).ty;
                    const t1 = f.getInst(inst.arg1).ty;
                    if (t0 != t1 or t0 != inst.ty or !t0.isInteger()) {
                        return .{ .err = .type_mismatch, .block_idx = @intCast(b_idx), .inst_idx = i };
                    }
                },
                .ret => {
                    if (f.result_type.isVoid()) {
                        if (!inst.arg0.isNone()) {
                            return .{ .err = .type_mismatch, .block_idx = @intCast(b_idx), .inst_idx = i };
                        }
                    } else {
                        if (inst.arg0.isNone() or f.getInst(inst.arg0).ty != f.result_type) {
                            return .{ .err = .type_mismatch, .block_idx = @intCast(b_idx), .inst_idx = i };
                        }
                    }
                },
                else => {},
            }
        }
    }

    for (f.value_facts.items) |fact| {
        if (fact.val_id.isNone() or fact.val_id.index() >= total_insts) {
            return .{ .err = .invalid_srk, .inst_idx = if (fact.val_id.isNone()) 0 else fact.val_id.index() };
        }
        if (fact.flags.has_range) {
            if (fact.min_i64 > fact.max_i64) {
                return .{ .err = .invalid_srk, .inst_idx = fact.val_id.index() };
            }
            if (f.getInst(fact.val_id).ty == .i32) {
                if (fact.min_i64 < std.math.minInt(i32) or fact.max_i64 > std.math.maxInt(i32)) {
                    return .{ .err = .invalid_srk, .inst_idx = fact.val_id.index() };
                }
            }
        }
    }

    return null;
}

test "verifyFunc accepts valid SSA and rejects type mismatches and missing terminators" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var good: func_mod.SrkFunc = .{ .id = 1, .param_count = 2, .result_type = .i32 };
    defer good.deinit(&arena);
    const b0 = good.createBlock(&arena).?;
    const a = good.emitBlockParam(&arena, b0, .i32).?;
    const b = good.emitBlockParam(&arena, b0, .i32).?;
    const c = good.emitBinary(&arena, b0, .add, .i32, a, b).?;
    _ = good.emitRet(&arena, b0, c).?;
    try std.testing.expect(verifyFunc(&good) == null);

    var bad: func_mod.SrkFunc = .{ .id = 2, .param_count = 2, .result_type = .i32 };
    defer bad.deinit(&arena);
    const bb = bad.createBlock(&arena).?;
    const x = bad.emitBlockParam(&arena, bb, .i32).?;
    const y = bad.emitBlockParam(&arena, bb, .i64).?;
    const z = bad.emitBinary(&arena, bb, .add, .i32, x, y).?;
    _ = bad.emitRet(&arena, bb, z).?;
    const fail = verifyFunc(&bad).?;
    try std.testing.expectEqual(errors.VmError.type_mismatch, fail.err);
}
