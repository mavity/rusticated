//! O(N) SSA local promotion (mem2reg / store-to-load forwarding) and
//! reverse-order Dead Code Elimination (DCE) over the flat SSA Runtime Kernel.
//! Promotes immutable parameters, entry-initialized locals, and intra-block
//! `local_set` -> `local_get` chains directly into pure SSA `ValueId` edges so
//! Go-SSA rewrite rules, CSE, and register allocation operate across them.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const func_mod = @import("../srk/func.zig");
const op_mod = @import("../srk/opcode.zig");

const ValueId = op_mod.ValueId;

pub const PromoteStats = struct {
    gets_promoted: u32 = 0,
    stores_eliminated: u32 = 0,
    dce_eliminated: u32 = 0,
};

fn isPureForDce(inst: op_mod.SrkInst) bool {
    if (inst.flags.has_side_effect or inst.flags.is_safepoint or inst.flags.can_fault) return false;
    return switch (inst.op) {
        .nop, .block_param, .br, .br_if, .br_table, .ret, .trap => false,
        else => true,
    };
}

/// Promotes `local_get`/`local_set` to pure SSA values within blocks and across
/// dominated blocks (for unmodified params and entry-only-written locals),
/// then eliminates dead `local_set` stores. Runs in strict O(N) time.
pub fn promoteLocals(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc) PromoteStats {
    var stats: PromoteStats = .{};
    const n = f.insts.items.len;
    const n_locals: usize = @max(f.local_count, f.param_count);
    if (n == 0 or n_locals == 0 or f.blocks.items.len == 0) return stats;

    const remap = arena.allocSlice(ValueId, n) orelse return stats;
    defer arena.freeSlice(remap);
    for (0..n) |i| remap[i] = ValueId.fromIndex(@intCast(i));

    const write_count = arena.allocSlice(u32, n_locals) orelse return stats;
    defer arena.freeSlice(write_count);
    @memset(write_count, 0);

    const written_after_entry = arena.allocSlice(bool, n_locals) orelse return stats;
    defer arena.freeSlice(written_after_entry);
    @memset(written_after_entry, false);

    // Check whether block 0 is a loop header (any block branches back to 0).
    var entry_has_pred = false;
    for (f.blocks.items) |blk| {
        if (!blk.succ0.isNone() and blk.succ0.index() == 0) entry_has_pred = true;
        if (!blk.succ1.isNone() and blk.succ1.index() == 0) entry_has_pred = true;
        if (blk.inst_count > 0) {
            const term = f.insts.items[blk.first_inst + blk.inst_count - 1];
            if (term.op == .br_table and term.aux < f.br_tables.items.len) {
                const tbl = f.br_tables.items[term.aux];
                if (tbl.default_target == 0) entry_has_pred = true;
                for (0..tbl.count) |ti| {
                    if (f.br_targets.items[tbl.start + ti] == 0) entry_has_pred = true;
                }
            }
        }
    }

    for (f.blocks.items, 0..) |blk, b_idx| {
        const end = blk.first_inst + blk.inst_count;
        var i: u32 = blk.first_inst;
        while (i < end) : (i += 1) {
            const inst = f.insts.items[i];
            if (inst.op == .local_set and inst.aux < n_locals) {
                write_count[inst.aux] += 1;
                if (b_idx != 0) written_after_entry[inst.aux] = true;
            }
        }
    }

    const global_val = arena.allocSlice(ValueId, n_locals) orelse return stats;
    defer arena.freeSlice(global_val);
    @memset(global_val, .none);

    const b0 = f.blocks.items[0];
    const p_cnt = @min(f.param_count, b0.param_count);
    for (0..p_cnt) |p| {
        if (write_count[p] == 0) {
            global_val[p] = ValueId.fromIndex(b0.param_start + @as(u32, @intCast(p)));
        }
    }

    const cur_val = arena.allocSlice(ValueId, n_locals) orelse return stats;
    defer arena.freeSlice(cur_val);
    const last_set = arena.allocSlice(u32, n_locals) orelse return stats;
    defer arena.freeSlice(last_set);
    const last_set_read = arena.allocSlice(bool, n_locals) orelse return stats;
    defer arena.freeSlice(last_set_read);

    const NO_SET: u32 = std.math.maxInt(u32);

    for (f.blocks.items, 0..) |blk, b_idx| {
        @memcpy(cur_val, global_val);
        if (b_idx == 0) {
            // At entry block start, all params hold their entry `block_param`.
            for (0..p_cnt) |p| {
                cur_val[p] = ValueId.fromIndex(b0.param_start + @as(u32, @intCast(p)));
            }
        }
        @memset(last_set, NO_SET);
        @memset(last_set_read, false);

        const end = blk.first_inst + blk.inst_count;
        var i: u32 = blk.first_inst;
        while (i < end) : (i += 1) {
            const inst = &f.insts.items[i];
            if (stats.gets_promoted > 0) {
                if (!inst.arg0.isNone()) inst.arg0 = remap[inst.arg0.index()];
                if (!inst.arg1.isNone()) inst.arg1 = remap[inst.arg1.index()];
                if ((inst.op == .select or inst.op == .lin_memory_copy or inst.op == .lin_memory_fill) and inst.aux != 0) {
                    const cv: ValueId = @enumFromInt(inst.aux);
                    inst.aux = @intFromEnum(remap[cv.index()]);
                }
            }

            if (inst.op == .local_get and inst.aux < n_locals) {
                const k = inst.aux;
                if (!cur_val[k].isNone()) {
                    remap[i] = cur_val[k];
                    inst.op = .nop;
                    inst.arg0 = .none;
                    inst.arg1 = .none;
                    inst.flags = op_mod.Opcode.nop.defaultFlags();
                    stats.gets_promoted += 1;
                } else {
                    // First read in this block: now we know the local's current value is this `local_get`!
                    cur_val[k] = ValueId.fromIndex(i);
                    last_set_read[k] = true;
                }
            } else if (inst.op == .local_set and inst.aux < n_locals) {
                const k = inst.aux;
                if (last_set[k] != NO_SET and !last_set_read[k]) {
                    // Previous `local_set` in this same block was overwritten before any read.
                    const prev = &f.insts.items[last_set[k]];
                    prev.op = .nop;
                    prev.arg0 = .none;
                    prev.arg1 = .none;
                    prev.flags = op_mod.Opcode.nop.defaultFlags();
                    stats.stores_eliminated += 1;
                }
                cur_val[k] = inst.arg0;
                last_set[k] = i;
                last_set_read[k] = false;
            }
        }

        // If block 0 is not a loop header, any local written ONLY in block 0 keeps its
        // final entry-block SSA value across every dominated block in the function!
        if (b_idx == 0 and !entry_has_pred) {
            for (0..n_locals) |k| {
                if (!written_after_entry[k] and !cur_val[k].isNone()) {
                    global_val[k] = cur_val[k];
                }
            }
        }
    }

    if (stats.gets_promoted > 0) {
        for (f.insts.items) |*inst| {
            if (!inst.arg0.isNone()) inst.arg0 = remap[inst.arg0.index()];
            if (!inst.arg1.isNone()) inst.arg1 = remap[inst.arg1.index()];
            if ((inst.op == .select or inst.op == .lin_memory_copy or inst.op == .lin_memory_fill or inst.op == .lin_atomic_cmpxchg) and inst.aux != 0) {
                const cv: ValueId = @enumFromInt(inst.aux);
                inst.aux = @intFromEnum(remap[cv.index()]);
            }
        }
        for (f.arg_pool.items) |*arg| {
            if (!arg.isNone()) arg.* = remap[arg.index()];
        }
    }

    // Eliminate any `local_set(k, ...)` whose local `k` now has zero remaining `local_get(k)` reads.
    const read_count = arena.allocSlice(u32, n_locals) orelse return stats;
    defer arena.freeSlice(read_count);
    @memset(read_count, 0);
    for (f.insts.items) |inst| {
        if (inst.op == .local_get and inst.aux < n_locals) {
            read_count[inst.aux] += 1;
        }
    }
    for (f.insts.items) |*inst| {
        if (inst.op == .local_set and inst.aux < n_locals and read_count[inst.aux] == 0) {
            inst.op = .nop;
            inst.arg0 = .none;
            inst.arg1 = .none;
            inst.flags = op_mod.Opcode.nop.defaultFlags();
            stats.stores_eliminated += 1;
        }
    }

    return stats;
}

/// Reverse-order O(N) Dead Code Elimination (DCE) over pure SSA instructions.
pub fn eliminateDeadCode(arena: *arena_mod.PalArena, f: *func_mod.SrkFunc) u32 {
    const n = f.insts.items.len;
    if (n == 0) return 0;

    const uses = arena.allocSlice(u32, n) orelse return 0;
    defer arena.freeSlice(uses);
    @memset(uses, 0);

    for (f.insts.items) |inst| {
        if (inst.op == .nop) continue;
        if (!inst.arg0.isNone() and inst.arg0.index() < n) uses[inst.arg0.index()] += 1;
        if (!inst.arg1.isNone() and inst.arg1.index() < n) uses[inst.arg1.index()] += 1;
        if ((inst.op == .select or inst.op == .lin_memory_copy or inst.op == .lin_memory_fill or inst.op == .lin_atomic_cmpxchg) and inst.aux != 0) {
            const cv: ValueId = @enumFromInt(inst.aux);
            if (cv.index() < n) uses[cv.index()] += 1;
        }
        if (inst.op == .call or inst.op == .call_indirect or inst.op == .call_host or inst.op == .host_syscall) {
            if (inst.aux < f.call_spans.items.len) {
                const span = f.call_spans.items[inst.aux];
                for (f.arg_pool.items[span.start .. span.start + span.count]) |av| {
                    if (!av.isNone() and av.index() < n) uses[av.index()] += 1;
                }
            }
        }
        if (inst.flags.has_edge_args and inst.aux < f.edge_spans.items.len) {
            const es = f.edge_spans.items[inst.aux];
            for (f.arg_pool.items[es.start .. es.start + es.count]) |av| {
                if (!av.isNone() and av.index() < n) uses[av.index()] += 1;
            }
        }
    }

    var removed: u32 = 0;
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        const inst = &f.insts.items[i];
        if (uses[i] == 0 and isPureForDce(inst.*)) {
            if (!inst.arg0.isNone() and inst.arg0.index() < n and uses[inst.arg0.index()] > 0) uses[inst.arg0.index()] -= 1;
            if (!inst.arg1.isNone() and inst.arg1.index() < n and uses[inst.arg1.index()] > 0) uses[inst.arg1.index()] -= 1;
            if (inst.op == .select and inst.aux != 0) {
                const cv: ValueId = @enumFromInt(inst.aux);
                if (cv.index() < n and uses[cv.index()] > 0) uses[cv.index()] -= 1;
            }
            inst.op = .nop;
            inst.arg0 = .none;
            inst.arg1 = .none;
            inst.flags = op_mod.Opcode.nop.defaultFlags();
            removed += 1;
        }
    }
    return removed;
}

test "promoteLocals forwards local_set -> local_get to pure SSA and eliminates dead stores" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // f(x) { local 1 = x + 10; local 1 = (local 1) + 5; return local 1; }
    var f: func_mod.SrkFunc = .{ .id = 1, .param_count = 1, .local_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const px = f.emitBlockParam(&arena, b0, .i32).?;
    const c10 = f.emitConstI32(&arena, b0, 10).?;
    const s1 = f.emitBinary(&arena, b0, .add, .i32, px, c10).?;
    _ = f.appendInst(&arena, b0, .{ .op = .local_set, .ty = .void, .flags = op_mod.Opcode.local_set.defaultFlags(), .arg0 = s1, .aux = 1 }).?;
    const g1 = f.appendInst(&arena, b0, .{ .op = .local_get, .ty = .i32, .flags = op_mod.Opcode.local_get.defaultFlags(), .aux = 1 }).?;
    const c5 = f.emitConstI32(&arena, b0, 5).?;
    const s2 = f.emitBinary(&arena, b0, .add, .i32, g1, c5).?;
    _ = f.appendInst(&arena, b0, .{ .op = .local_set, .ty = .void, .flags = op_mod.Opcode.local_set.defaultFlags(), .arg0 = s2, .aux = 1 }).?;
    const g2 = f.appendInst(&arena, b0, .{ .op = .local_get, .ty = .i32, .flags = op_mod.Opcode.local_get.defaultFlags(), .aux = 1 }).?;
    _ = f.emitRet(&arena, b0, g2).?;

    const st = promoteLocals(&arena, &f);
    try std.testing.expectEqual(@as(u32, 2), st.gets_promoted);
    try std.testing.expectEqual(@as(u32, 2), st.stores_eliminated);
    // `s2` should now directly consume `s1` (pure SSA!) and `ret` directly consumes `s2`.
    try std.testing.expectEqual(s1, f.getInst(s2).arg0);
}
