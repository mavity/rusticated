//! Backward liveness analysis for precise GC-root bitmaps and deopt snapshots
//! at every safepoint, inspired by Go's `cmd/compile/internal/liveness`.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const func_mod = @import("../srk/func.zig");
const op_mod = @import("../srk/opcode.zig");
const safepoint = @import("../srk/safepoint.zig");

pub const LivenessInfo = struct {
    /// For each SSA instruction index `i`, `last_use[i]` is the highest
    /// instruction index that consumes `ValueId.fromIndex(i)`.
    last_use: []u32 = &.{},
    entries: arena_mod.PalVec(safepoint.SafepointEntry) = .{},
    locs: arena_mod.PalVec(safepoint.PhysLoc) = .{},
    gc_bitmaps: arena_mod.PalVec(u8) = .{},

    pub fn deinit(self: *LivenessInfo, arena: *arena_mod.PalArena) void {
        arena.freeSlice(self.last_use);
        self.entries.deinit(arena);
        self.locs.deinit(arena);
        self.gc_bitmaps.deinit(arena);
    }

    pub fn table(self: *const LivenessInfo) safepoint.SafepointTable {
        return .{
            .entries = self.entries.items,
            .locs = self.locs.items,
            .gc_bitmaps = self.gc_bitmaps.items,
        };
    }

    /// Populates `PhysLoc[]` deopt/suspend maps for every recorded safepoint
    /// using the register allocator's physical location assignments.
    pub fn populatePhysLocs(
        self: *LivenessInfo,
        arena: *arena_mod.PalArena,
        f: *const func_mod.SrkFunc,
        ra_locs: anytype,
    ) bool {
        self.locs.items.len = 0;
        for (self.entries.items) |*entry| {
            const sp_idx = entry.srk_inst_idx;
            const start: u32 = @intCast(self.locs.items.len);
            var count: u16 = 0;
            const limit = @min(@as(usize, sp_idx), ra_locs.len);
            for (0..limit) |v| {
                if (self.last_use[v] <= sp_idx) continue;
                const inst = f.insts.items[v];
                if (inst.ty.isVoid() or inst.op == .nop) continue;
                const rl = ra_locs[v];
                const gc_tag: u8 = switch (inst.ty) {
                    .gc_ref => 1,
                    .dyn_val => 2,
                    else => 0,
                };
                switch (rl.kind) {
                    .reg => {
                        if (!self.locs.append(arena, .{
                            .slot_idx = @intCast(v),
                            .kind = .gpr,
                            .is_gc_traced = gc_tag,
                            .location = rl.reg,
                        })) return false;
                        count += 1;
                    },
                    .fp_reg => {
                        if (!self.locs.append(arena, .{
                            .slot_idx = @intCast(v),
                            .kind = .vec_reg,
                            .is_gc_traced = gc_tag,
                            .location = rl.reg,
                        })) return false;
                        count += 1;
                    },
                    .spill => {
                        if (!self.locs.append(arena, .{
                            .slot_idx = @intCast(v),
                            .kind = .stack_slot,
                            .is_gc_traced = gc_tag,
                            .location = rl.spill_slot,
                        })) return false;
                        count += 1;
                    },
                    .none => {},
                }
            }
            entry.deopt_map_off = start;
            entry.live_slots = count;
        }
        return true;
    }
};

/// Computes SSA live ranges (`last_use`) and builds precise GC-root bitmaps
/// at every safepoint instruction in `f`.
pub fn analyzeLiveness(arena: *arena_mod.PalArena, f: *const func_mod.SrkFunc) ?LivenessInfo {
    const n = f.insts.items.len;
    const last_use = arena.allocSlice(u32, n) orelse return null;
    for (0..n) |i| last_use[i] = @intCast(i);

    // Record direct operand uses and call argument pool uses.
    for (f.insts.items, 0..) |inst, i| {
        const idx: u32 = @intCast(i);
        if (!inst.arg0.isNone()) {
            const u = inst.arg0.index();
            if (u < n and idx > last_use[u]) last_use[u] = idx;
        }
        if (!inst.arg1.isNone()) {
            const u = inst.arg1.index();
            if (u < n and idx > last_use[u]) last_use[u] = idx;
        }
        if ((inst.op == .select or inst.op == .lin_memory_copy or inst.op == .lin_memory_fill or inst.op == .lin_atomic_cmpxchg) and inst.aux != 0) {
            const cond_v: op_mod.ValueId = @enumFromInt(inst.aux);
            const u = cond_v.index();
            if (u < n and idx > last_use[u]) last_use[u] = idx;
        }
        if (inst.op == .call or inst.op == .call_host or inst.op == .call_indirect or inst.op == .host_syscall) {
            if (inst.aux < f.call_spans.items.len) {
                const span = f.call_spans.items[inst.aux];
                for (f.arg_pool.items[span.start .. span.start + span.count]) |av| {
                    if (!av.isNone() and av.index() < n and idx > last_use[av.index()]) {
                        last_use[av.index()] = idx;
                    }
                }
            }
        }
    }

    // Extend live ranges across loop back-edges (coalesced to one scan per block).
    for (f.blocks.items, 0..) |blk, b_idx| {
        const blk_end = blk.first_inst + blk.inst_count;
        var min_loop_start: u32 = std.math.maxInt(u32);
        const targets = [2]op_mod.BlockId{ blk.succ0, blk.succ1 };
        for (targets) |tgt| {
            if (!tgt.isNone() and tgt.index() <= b_idx) {
                const ls = f.blocks.items[tgt.index()].first_inst;
                if (ls < min_loop_start) min_loop_start = ls;
            }
        }
        if (blk.inst_count > 0) {
            const term = f.insts.items[blk_end - 1];
            if (term.op == .br_table and term.aux < f.br_tables.items.len) {
                const tbl = f.br_tables.items[term.aux];
                for (0..tbl.count + 1) |ti| {
                    const tgt_idx = if (ti < tbl.count) f.br_targets.items[tbl.start + ti] else tbl.default_target;
                    if (tgt_idx <= b_idx and tgt_idx < f.blocks.items.len) {
                        const ls = f.blocks.items[tgt_idx].first_inst;
                        if (ls < min_loop_start) min_loop_start = ls;
                    }
                }
            }
        }
        if (min_loop_start != std.math.maxInt(u32)) {
            for (0..min_loop_start) |v| {
                if (last_use[v] >= min_loop_start and last_use[v] < blk_end) {
                    last_use[v] = blk_end - 1;
                }
            }
        }
    }

    var info: LivenessInfo = .{ .last_use = last_use };
    var has_gc = false;
    for (f.insts.items) |inst| {
        if (inst.ty.isGcTraced()) {
            has_gc = true;
            break;
        }
    }

    const bitmap_bytes = if (has_gc) (n + 7) / 8 else 0;

    for (f.insts.items, 0..) |inst, i| {
        if (!inst.flags.is_safepoint) continue;
        const sp_idx: u32 = @intCast(i);
        var bm_off: u32 = 0;
        var live_count: u16 = 0;
        if (has_gc) {
            bm_off = @intCast(info.gc_bitmaps.items.len);
            if (!info.gc_bitmaps.ensureUnusedCapacity(arena, bitmap_bytes)) {
                info.deinit(arena);
                return null;
            }
            const start = info.gc_bitmaps.items.len;
            info.gc_bitmaps.items.len = start + bitmap_bytes;
            @memset(info.gc_bitmaps.items[start .. start + bitmap_bytes], 0);
            for (0..sp_idx) |v| {
                if (last_use[v] > sp_idx) {
                    live_count += 1;
                    if (f.insts.items[v].ty.isGcTraced()) {
                        const ff = f.getFactFlags(op_mod.ValueId.fromIndex(@intCast(v)));
                        if (!ff.not_gcref) {
                            info.gc_bitmaps.items[bm_off + (v >> 3)] |= @as(u8, 1) << @as(u3, @truncate(v));
                        }
                    }
                }
            }
        }

        if (!info.entries.append(arena, .{
            .native_pc_rel = 0,
            .srk_inst_idx = sp_idx,
            .deopt_map_off = 0,
            .gc_bitmap_off = bm_off,
            .live_slots = live_count,
            .flags = @intFromEnum(safepoint.SafepointKind.poll),
        })) {
            info.deinit(arena);
            return null;
        }
    }

    return info;
}

test "analyzeLiveness records precise GC-root bitmaps across safepoints" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.SrkFunc = .{ .id = 1, .param_count = 2, .result_type = .gc_ref };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const p_int = f.emitBlockParam(&arena, b0, .i32).?;
    const p_gc = f.emitBlockParam(&arena, b0, .gc_ref).?;
    _ = p_int;
    _ = f.emitSafepointPoll(&arena, b0).?;
    _ = f.emitRet(&arena, b0, p_gc).?;

    var live = analyzeLiveness(&arena, &f).?;
    defer live.deinit(&arena);
    try std.testing.expectEqual(@as(usize, 1), live.entries.items.len);
    const tbl = live.table();
    const sp = &tbl.entries[0];
    try std.testing.expect(!tbl.isSlotGcRoot(sp, 0)); // p_int is dead & not GC-traced
    try std.testing.expect(tbl.isSlotGcRoot(sp, 1)); // p_gc is live across safepoint_poll!
}

test "analyzeLiveness prunes dyn_val slots marked not_gcref from GC bitmap" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.SrkFunc = .{ .id = 2, .param_count = 2, .result_type = .dyn_val };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const p_num = f.emitBlockParam(&arena, b0, .dyn_val).?;
    const p_obj = f.emitBlockParam(&arena, b0, .dyn_val).?;
    try std.testing.expect(f.setFactFlags(&arena, p_num, .{ .not_gcref = true }));
    _ = f.emitSafepointPoll(&arena, b0).?;
    _ = f.emitRet(&arena, b0, p_obj).?;

    var live = analyzeLiveness(&arena, &f).?;
    defer live.deinit(&arena);
    const tbl = live.table();
    const sp = &tbl.entries[0];
    try std.testing.expect(!tbl.isSlotGcRoot(sp, 0)); // not_gcref pruned
    try std.testing.expect(tbl.isSlotGcRoot(sp, 1)); // unannotated dyn_val stays rooted
}
