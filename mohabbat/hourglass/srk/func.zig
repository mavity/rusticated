//! Arena-backed flat SSA function (`IrFunc`), basic blocks with block
//! parameters, constant pool, and builder API.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const types = @import("types.zig");
const op_mod = @import("opcode.zig");
const safepoint = @import("safepoint.zig");

pub const ValueId = op_mod.ValueId;
pub const BlockId = op_mod.BlockId;
pub const Opcode = op_mod.Opcode;
pub const SrkInst = op_mod.SrkInst;
pub const SrkType = types.SrkType;

pub const SrkBlock = extern struct {
    first_inst: u32 = 0,
    inst_count: u32 = 0,
    param_start: u32 = 0,
    param_count: u16 = 0,
    succ_count: u16 = 0,
    succ0: BlockId = .none,
    succ1: BlockId = .none,
};

pub const CallArgsSpan = extern struct {
    start: u32,
    count: u16,
    target_id: u16,
};

pub const BrTableSpan = extern struct {
    start: u32,
    count: u32,
    default_target: u32,
};

pub const EdgeArgsSpan = extern struct {
    start: u32,
    count: u16,
    target_block: u16,
};

pub const JitState = enum(u8) {
    cold = 0,
    compiled = 1,
    rejected = 2,
};

pub const ValueFactFlags = packed struct(u8) {
    is_bool: bool = false,
    non_negative: bool = false,
    non_null: bool = false,
    not_gcref: bool = false,
    has_range: bool = false,
    _reserved: u3 = 0,
};

pub const ValueFact = extern struct {
    val_id: ValueId = .none,
    flags: ValueFactFlags = .{},
    _pad: [3]u8 = .{ 0, 0, 0 },
    min_i64: i64 = std.math.minInt(i64),
    max_i64: i64 = std.math.maxInt(i64),
};

pub const SrkFunc = struct {
    id: u32 = 0,
    param_count: u16 = 0,
    local_count: u16 = 0,
    result_type: SrkType = .void,
    jit_state: JitState = .cold,
    has_v128: bool = false,
    has_gc_roots: bool = false,
    frame_meta_ready: bool = false,
    jit_hits: u32 = 0,
    jit_entry: usize = 0,
    insts: arena_mod.PalVec(SrkInst) = .{},
    blocks: arena_mod.PalVec(SrkBlock) = .{},
    const_u64: arena_mod.PalVec(u64) = .{},
    const_v128: arena_mod.PalVec([2]u64) = .{},
    arg_pool: arena_mod.PalVec(ValueId) = .{},
    call_spans: arena_mod.PalVec(CallArgsSpan) = .{},
    edge_spans: arena_mod.PalVec(EdgeArgsSpan) = .{},
    br_tables: arena_mod.PalVec(BrTableSpan) = .{},
    br_targets: arena_mod.PalVec(u32) = .{},
    safepoints: arena_mod.PalVec(safepoint.SafepointEntry) = .{},
    gc_root_bitmap: arena_mod.PalVec(u8) = .{},
    value_facts: arena_mod.PalVec(ValueFact) = .{},

    pub fn deinit(self: *SrkFunc, arena: *arena_mod.PalArena) void {
        self.insts.deinit(arena);
        self.blocks.deinit(arena);
        self.const_u64.deinit(arena);
        self.const_v128.deinit(arena);
        self.arg_pool.deinit(arena);
        self.call_spans.deinit(arena);
        self.edge_spans.deinit(arena);
        self.br_tables.deinit(arena);
        self.br_targets.deinit(arena);
        self.safepoints.deinit(arena);
        self.gc_root_bitmap.deinit(arena);
        self.value_facts.deinit(arena);
    }

    fn factLowerBound(self: *const SrkFunc, v: ValueId) usize {
        const key = @intFromEnum(v);
        var lo: usize = 0;
        var hi: usize = self.value_facts.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (@intFromEnum(self.value_facts.items[mid].val_id) < key) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    pub fn findFact(self: *const SrkFunc, v: ValueId) ?*const ValueFact {
        if (self.value_facts.items.len == 0 or v.isNone()) return null;
        const idx = self.factLowerBound(v);
        if (idx < self.value_facts.items.len and self.value_facts.items[idx].val_id == v) {
            return &self.value_facts.items[idx];
        }
        return null;
    }

    fn findFactMut(self: *SrkFunc, v: ValueId) ?*ValueFact {
        if (self.value_facts.items.len == 0 or v.isNone()) return null;
        const idx = self.factLowerBound(v);
        if (idx < self.value_facts.items.len and self.value_facts.items[idx].val_id == v) {
            return &self.value_facts.items[idx];
        }
        return null;
    }

    fn insertFactSorted(self: *SrkFunc, arena: *arena_mod.PalArena, fact: ValueFact) bool {
        const idx = self.factLowerBound(fact.val_id);
        if (!self.value_facts.append(arena, fact)) return false;
        const items = self.value_facts.items;
        var k = items.len - 1;
        while (k > idx) : (k -= 1) {
            items[k] = items[k - 1];
        }
        items[idx] = fact;
        return true;
    }

    pub fn sortFacts(self: *SrkFunc) void {
        const items = self.value_facts.items;
        if (items.len < 2) return;
        var i: usize = 1;
        while (i < items.len) : (i += 1) {
            const cur = items[i];
            const key = @intFromEnum(cur.val_id);
            var j = i;
            while (j > 0 and @intFromEnum(items[j - 1].val_id) > key) : (j -= 1) {
                items[j] = items[j - 1];
            }
            items[j] = cur;
        }
    }

    pub fn getFactFlags(self: *const SrkFunc, v: ValueId) ValueFactFlags {
        return if (self.findFact(v)) |fact| fact.flags else .{};
    }

    pub fn getFactRange(self: *const SrkFunc, v: ValueId) ?struct { min: i64, max: i64 } {
        const fact = self.findFact(v) orelse return null;
        if (!fact.flags.has_range) return null;
        return .{ .min = fact.min_i64, .max = fact.max_i64 };
    }

    pub fn setFactFlags(self: *SrkFunc, arena: *arena_mod.PalArena, v: ValueId, flags: ValueFactFlags) bool {
        if (v.isNone()) return false;
        if (self.findFactMut(v)) |fact| {
            const raw: u8 = @bitCast(fact.flags);
            const add: u8 = @bitCast(flags);
            fact.flags = @bitCast(raw | add);
            return true;
        }
        return self.insertFactSorted(arena, .{ .val_id = v, .flags = flags });
    }

    pub fn setFactRange(self: *SrkFunc, arena: *arena_mod.PalArena, v: ValueId, min_v: i64, max_v: i64) bool {
        if (v.isNone() or min_v > max_v) return false;
        if (self.findFactMut(v)) |fact| {
            if (fact.flags.has_range) {
                fact.min_i64 = @max(fact.min_i64, min_v);
                fact.max_i64 = @min(fact.max_i64, max_v);
            } else {
                fact.min_i64 = min_v;
                fact.max_i64 = max_v;
                fact.flags.has_range = true;
            }
            return true;
        }
        return self.insertFactSorted(arena, .{
            .val_id = v,
            .flags = .{ .has_range = true },
            .min_i64 = min_v,
            .max_i64 = max_v,
        });
    }

    /// Computes and caches immutable frame-allocation metadata (`has_v128`,
    /// `has_gc_roots`, and `gc_root_bitmap`) once per function so `pushFrame`
    /// never scans `insts` on every call.
    pub fn ensureFrameMeta(self: *SrkFunc, arena: *arena_mod.PalArena) errors.VmError {
        if (self.frame_meta_ready) return .none;
        var has_v128 = false;
        var has_gc = false;
        for (self.insts.items) |inst| {
            if (inst.ty.isVector()) has_v128 = true;
            if (inst.ty.isGcTraced()) has_gc = true;
            if (has_v128 and has_gc) break;
        }
        self.has_v128 = has_v128;
        self.has_gc_roots = has_gc;
        if (has_gc) {
            const bitmap_bytes = (self.insts.items.len + 7) / 8;
            if (!self.gc_root_bitmap.ensureUnusedCapacity(arena, bitmap_bytes)) return .out_of_memory;
            self.gc_root_bitmap.items.len = bitmap_bytes;
            @memset(self.gc_root_bitmap.items, 0);
            for (self.insts.items, 0..) |inst, idx| {
                if (inst.ty.isGcTraced()) {
                    self.gc_root_bitmap.items[idx >> 3] |= @as(u8, 1) << @as(u3, @truncate(idx));
                }
            }
        }
        self.frame_meta_ready = true;
        return .none;
    }

    pub inline fn getInst(self: *const SrkFunc, val: ValueId) *const SrkInst {
        return &self.insts.items[val.index()];
    }

    pub inline fn getBlock(self: *const SrkFunc, blk: BlockId) *const SrkBlock {
        return &self.blocks.items[blk.index()];
    }

    pub inline fn getBlockMut(self: *SrkFunc, blk: BlockId) *SrkBlock {
        return &self.blocks.items[blk.index()];
    }

    pub fn createBlock(self: *SrkFunc, arena: *arena_mod.PalArena) ?BlockId {
        const idx: u32 = @intCast(self.blocks.items.len);
        if (!self.blocks.append(arena, .{
            .first_inst = @intCast(self.insts.items.len),
        })) return null;
        return BlockId.fromIndex(idx);
    }

    pub fn beginBlock(self: *SrkFunc, blk: BlockId) void {
        const b = self.getBlockMut(blk);
        b.first_inst = @intCast(self.insts.items.len);
        b.inst_count = 0;
    }

    pub fn appendInst(
        self: *SrkFunc,
        arena: *arena_mod.PalArena,
        blk: BlockId,
        inst: SrkInst,
    ) ?ValueId {
        const idx: u32 = @intCast(self.insts.items.len);
        if (!self.insts.append(arena, inst)) return null;
        const b = self.getBlockMut(blk);
        if (b.inst_count == 0) {
            b.first_inst = idx;
        }
        b.inst_count += 1;
        return ValueId.fromIndex(idx);
    }

    pub fn emitConstI32(self: *SrkFunc, arena: *arena_mod.PalArena, blk: BlockId, val: i32) ?ValueId {
        return self.appendInst(arena, blk, .{
            .op = .const_i32,
            .ty = .i32,
            .flags = Opcode.const_i32.defaultFlags(),
            .aux = @bitCast(val),
        });
    }

    pub fn emitConstI64(self: *SrkFunc, arena: *arena_mod.PalArena, blk: BlockId, val: i64) ?ValueId {
        const cidx: u32 = @intCast(self.const_u64.items.len);
        if (!self.const_u64.append(arena, @bitCast(val))) return null;
        return self.appendInst(arena, blk, .{
            .op = .const_i64,
            .ty = .i64,
            .flags = Opcode.const_i64.defaultFlags(),
            .aux = cidx,
        });
    }

    pub fn emitConstF64(self: *SrkFunc, arena: *arena_mod.PalArena, blk: BlockId, val: f64) ?ValueId {
        const cidx: u32 = @intCast(self.const_u64.items.len);
        if (!self.const_u64.append(arena, @bitCast(val))) return null;
        return self.appendInst(arena, blk, .{
            .op = .const_f64,
            .ty = .f64,
            .flags = Opcode.const_f64.defaultFlags(),
            .aux = cidx,
        });
    }

    pub fn emitConstV128(self: *SrkFunc, arena: *arena_mod.PalArena, blk: BlockId, lo: u64, hi: u64) ?ValueId {
        const cidx: u32 = @intCast(self.const_v128.items.len);
        if (!self.const_v128.append(arena, .{ lo, hi })) return null;
        return self.appendInst(arena, blk, .{
            .op = .const_v128,
            .ty = .v128,
            .flags = Opcode.const_v128.defaultFlags(),
            .aux = cidx,
        });
    }

    pub fn emitBlockParam(self: *SrkFunc, arena: *arena_mod.PalArena, blk: BlockId, ty: SrkType) ?ValueId {
        const b = self.getBlockMut(blk);
        const param_idx = b.param_count;
        const v = self.appendInst(arena, blk, .{
            .op = .block_param,
            .ty = ty,
            .flags = Opcode.block_param.defaultFlags(),
            .aux = param_idx,
        }) orelse return null;
        if (param_idx == 0) b.param_start = v.index();
        b.param_count += 1;
        return v;
    }

    pub fn emitBinary(
        self: *SrkFunc,
        arena: *arena_mod.PalArena,
        blk: BlockId,
        op: Opcode,
        ty: SrkType,
        lhs: ValueId,
        rhs: ValueId,
    ) ?ValueId {
        return self.appendInst(arena, blk, .{
            .op = op,
            .ty = ty,
            .flags = op.defaultFlags(),
            .arg0 = lhs,
            .arg1 = rhs,
        });
    }

    pub fn emitRet(self: *SrkFunc, arena: *arena_mod.PalArena, blk: BlockId, val: ValueId) ?ValueId {
        return self.appendInst(arena, blk, .{
            .op = .ret,
            .ty = .void,
            .flags = Opcode.ret.defaultFlags(),
            .arg0 = val,
        });
    }

    pub fn emitBr(self: *SrkFunc, arena: *arena_mod.PalArena, blk: BlockId, target: BlockId) ?ValueId {
        const b = self.getBlockMut(blk);
        b.succ0 = target;
        b.succ_count = 1;
        return self.appendInst(arena, blk, .{
            .op = .br,
            .ty = .void,
            .flags = Opcode.br.defaultFlags(),
            .aux = target.index(),
        });
    }

    pub fn emitBrWithArgs(
        self: *SrkFunc,
        arena: *arena_mod.PalArena,
        blk: BlockId,
        target: BlockId,
        args: []const ValueId,
    ) ?ValueId {
        const b = self.getBlockMut(blk);
        b.succ0 = target;
        b.succ_count = 1;
        const span_idx: u32 = @intCast(self.edge_spans.items.len);
        const start: u32 = @intCast(self.arg_pool.items.len);
        if (!self.arg_pool.appendSlice(arena, args)) return null;
        if (!self.edge_spans.append(arena, .{
            .start = start,
            .count = @intCast(args.len),
            .target_block = @intCast(target.index()),
        })) return null;
        var flags = Opcode.br.defaultFlags();
        flags.has_edge_args = true;
        return self.appendInst(arena, blk, .{
            .op = .br,
            .ty = .void,
            .flags = flags,
            .aux = span_idx,
        });
    }

    pub fn emitBrIfWithArgs(
        self: *SrkFunc,
        arena: *arena_mod.PalArena,
        blk: BlockId,
        cond: ValueId,
        true_target: BlockId,
        false_target: BlockId,
        true_args: []const ValueId,
    ) ?ValueId {
        const b = self.getBlockMut(blk);
        b.succ0 = true_target;
        b.succ1 = false_target;
        b.succ_count = 2;
        const span_idx: u32 = @intCast(self.edge_spans.items.len);
        const start: u32 = @intCast(self.arg_pool.items.len);
        if (!self.arg_pool.appendSlice(arena, true_args)) return null;
        if (!self.edge_spans.append(arena, .{
            .start = start,
            .count = @intCast(true_args.len),
            .target_block = @intCast(true_target.index()),
        })) return null;
        var flags = Opcode.br_if.defaultFlags();
        flags.has_edge_args = true;
        return self.appendInst(arena, blk, .{
            .op = .br_if,
            .ty = .void,
            .flags = flags,
            .arg0 = cond,
            .aux = span_idx,
        });
    }

    pub fn emitBrIf(
        self: *SrkFunc,
        arena: *arena_mod.PalArena,
        blk: BlockId,
        cond: ValueId,
        true_target: BlockId,
        false_target: BlockId,
    ) ?ValueId {
        const b = self.getBlockMut(blk);
        b.succ0 = true_target;
        b.succ1 = false_target;
        b.succ_count = 2;
        return self.appendInst(arena, blk, .{
            .op = .br_if,
            .ty = .void,
            .flags = Opcode.br_if.defaultFlags(),
            .arg0 = cond,
            .aux = true_target.index(),
        });
    }

    pub fn emitSafepointPoll(self: *SrkFunc, arena: *arena_mod.PalArena, blk: BlockId) ?ValueId {
        const sp_idx: u32 = @intCast(self.safepoints.items.len);
        const inst_idx: u32 = @intCast(self.insts.items.len);
        if (!self.safepoints.append(arena, .{
            .native_pc_rel = 0,
            .srk_inst_idx = inst_idx,
            .deopt_map_off = 0,
            .gc_bitmap_off = 0,
            .live_slots = 0,
            .flags = @intFromEnum(safepoint.SafepointKind.poll),
        })) return null;
        return self.appendInst(arena, blk, .{
            .op = .safepoint_poll,
            .ty = .void,
            .flags = Opcode.safepoint_poll.defaultFlags(),
            .aux = sp_idx,
        });
    }

    pub fn emitCallHost(
        self: *SrkFunc,
        arena: *arena_mod.PalArena,
        blk: BlockId,
        host_id: u16,
        result_ty: SrkType,
        args: []const ValueId,
    ) ?ValueId {
        const span_idx: u32 = @intCast(self.call_spans.items.len);
        const arg_start: u32 = @intCast(self.arg_pool.items.len);
        if (!self.arg_pool.appendSlice(arena, args)) return null;
        if (!self.call_spans.append(arena, .{
            .start = arg_start,
            .count = @intCast(args.len),
            .target_id = host_id,
        })) return null;

        const inst_idx: u32 = @intCast(self.insts.items.len);
        if (!self.safepoints.append(arena, .{
            .native_pc_rel = 0,
            .srk_inst_idx = inst_idx,
            .deopt_map_off = 0,
            .gc_bitmap_off = 0,
            .live_slots = 0,
            .flags = @intFromEnum(safepoint.SafepointKind.host_call),
        })) return null;

        return self.appendInst(arena, blk, .{
            .op = .call_host,
            .ty = result_ty,
            .flags = Opcode.call_host.defaultFlags(),
            .aux = span_idx,
        });
    }
};

test "SrkFunc builds flat SSA blocks and instructions in PalArena" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var func: SrkFunc = .{ .id = 1, .param_count = 2, .result_type = .i32 };
    defer func.deinit(&arena);

    const entry = func.createBlock(&arena).?;
    const p0 = func.emitBlockParam(&arena, entry, .i32).?;
    const p1 = func.emitBlockParam(&arena, entry, .i32).?;
    const sum = func.emitBinary(&arena, entry, .add, .i32, p0, p1).?;
    _ = func.emitRet(&arena, entry, sum).?;

    try std.testing.expectEqual(@as(usize, 1), func.blocks.items.len);
    try std.testing.expectEqual(@as(usize, 4), func.insts.items.len);
    try std.testing.expectEqual(Opcode.add, func.getInst(sum).op);
}
