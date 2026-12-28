//! Value-numbering Common Subexpression Elimination (CSE) over the flat SSA Runtime Kernel.
//! Eliminates duplicate pure SSA expressions within basic blocks using a
//! compact arena-free open-addressed hash table.

const std = @import("std");
const func_mod = @import("../srk/func.zig");
const op_mod = @import("../srk/opcode.zig");

const ValueId = op_mod.ValueId;

fn isPureForCse(inst: op_mod.SrkInst) bool {
    if (inst.flags.has_side_effect or inst.flags.is_safepoint or inst.flags.can_fault) return false;
    return switch (inst.op) {
        .nop, .block_param, .local_get, .global_get, .lin_memory_size => false,
        else => true,
    };
}

fn replaceAllUses(f: *func_mod.SrkFunc, old_v: ValueId, new_v: ValueId) void {
    for (f.insts.items) |*inst| {
        if (inst.arg0 == old_v) inst.arg0 = new_v;
        if (inst.arg1 == old_v) inst.arg1 = new_v;
        if ((inst.op == .select or inst.op == .lin_memory_copy or inst.op == .lin_memory_fill) and inst.aux == @intFromEnum(old_v)) {
            inst.aux = @intFromEnum(new_v);
        }
    }
    for (f.arg_pool.items) |*arg| {
        if (arg.* == old_v) arg.* = new_v;
    }
}

fn hashInst(inst: op_mod.SrkInst) usize {
    var a0: u32 = @intFromEnum(inst.arg0);
    var a1: u32 = @intFromEnum(inst.arg1);
    if (inst.flags.commutative and a0 > a1) {
        const tmp = a0;
        a0 = a1;
        a1 = tmp;
    }
    var h: u64 = @intFromEnum(inst.op);
    h = h *% 0x9E37_79B9_7F4A_7C15 +% @intFromEnum(inst.ty);
    h = h *% 0x9E37_79B9_7F4A_7C15 +% a0;
    h = h *% 0x9E37_79B9_7F4A_7C15 +% a1;
    h = h *% 0x9E37_79B9_7F4A_7C15 +% inst.aux;
    return @truncate(h ^ (h >> 32));
}

fn sameExpr(a: op_mod.SrkInst, b: op_mod.SrkInst) bool {
    if (a.op != b.op or a.ty != b.ty or a.aux != b.aux) return false;
    if (a.arg0 == b.arg0 and a.arg1 == b.arg1) return true;
    if (a.flags.commutative and a.arg0 == b.arg1 and a.arg1 == b.arg0) return true;
    return false;
}

/// Runs block-local value-numbering CSE in O(N) time. Returns the count of eliminated ops.
pub fn runCse(f: *func_mod.SrkFunc) u32 {
    const TABLE_SIZE: usize = 256;
    const TABLE_MASK: usize = TABLE_SIZE - 1;
    var table: [TABLE_SIZE]ValueId = undefined;
    var eliminated: u32 = 0;

    const n = f.insts.items.len;
    const use_remap = n <= 4096;
    var remap_buf: [4096]ValueId = undefined;
    if (use_remap) {
        for (0..n) |k| remap_buf[k] = ValueId.fromIndex(@intCast(k));
    }

    for (f.blocks.items) |blk| {
        @memset(&table, .none);
        const end = blk.first_inst + blk.inst_count;
        var i: u32 = blk.first_inst;
        while (i < end) : (i += 1) {
            const inst = &f.insts.items[i];
            if (use_remap and eliminated > 0) {
                if (!inst.arg0.isNone()) inst.arg0 = remap_buf[inst.arg0.index()];
                if (!inst.arg1.isNone()) inst.arg1 = remap_buf[inst.arg1.index()];
                if ((inst.op == .select or inst.op == .lin_memory_copy or inst.op == .lin_memory_fill) and inst.aux != 0) {
                    const cv: ValueId = @enumFromInt(inst.aux);
                    inst.aux = @intFromEnum(remap_buf[cv.index()]);
                }
            }
            if (!isPureForCse(inst.*)) continue;

            const self_id = ValueId.fromIndex(i);
            const h = hashInst(inst.*) & TABLE_MASK;
            var probe: usize = 0;
            var found: ValueId = .none;
            while (probe < 16) : (probe += 1) {
                const slot = (h + probe) & TABLE_MASK;
                const cand = table[slot];
                if (cand.isNone()) {
                    table[slot] = self_id;
                    break;
                }
                if (sameExpr(f.getInst(cand).*, inst.*)) {
                    found = cand;
                    break;
                }
            }
            if (!found.isNone()) {
                inst.op = .nop;
                inst.arg0 = .none;
                inst.arg1 = .none;
                if (use_remap) {
                    remap_buf[i] = found;
                } else {
                    replaceAllUses(f, self_id, found);
                }
                eliminated += 1;
            }
        }
    }

    if (use_remap and eliminated > 0) {
        for (f.insts.items) |*inst| {
            if (!inst.arg0.isNone()) inst.arg0 = remap_buf[inst.arg0.index()];
            if (!inst.arg1.isNone()) inst.arg1 = remap_buf[inst.arg1.index()];
            if ((inst.op == .select or inst.op == .lin_memory_copy or inst.op == .lin_memory_fill) and inst.aux != 0) {
                const cv: ValueId = @enumFromInt(inst.aux);
                inst.aux = @intFromEnum(remap_buf[cv.index()]);
            }
        }
        for (f.arg_pool.items) |*arg| {
            if (!arg.isNone()) arg.* = remap_buf[arg.index()];
        }
    }
    return eliminated;
}

test "runCse eliminates duplicate pure and commutative expressions" {
    const arena_mod = @import("../core/arena.zig");
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.SrkFunc = .{ .id = 1, .param_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const x = f.emitBlockParam(&arena, b0, .i32).?;
    const y = f.emitBlockParam(&arena, b0, .i32).?;
    const s1 = f.emitBinary(&arena, b0, .add, .i32, x, y).?;
    const s2 = f.emitBinary(&arena, b0, .add, .i32, y, x).?; // commutative duplicate
    const prod = f.emitBinary(&arena, b0, .mul, .i32, s1, s2).?;
    _ = f.emitRet(&arena, b0, prod).?;

    const elim = runCse(&f);
    try std.testing.expectEqual(@as(u32, 1), elim);
    try std.testing.expectEqual(op_mod.Opcode.nop, f.getInst(s2).op);
    try std.testing.expectEqual(s1, f.getInst(prod).arg1);
}
