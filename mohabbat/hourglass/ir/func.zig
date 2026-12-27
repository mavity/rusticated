//! Arena-backed flat SSA function (`IrFunc`), basic blocks with block
//! parameters, constant pool, and builder API.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const types = @import("types.zig");
const op_mod = @import("opcode.zig");
const safepoint = @import("safepoint.zig");

pub const ValueId = op_mod.ValueId;
pub const BlockId = op_mod.BlockId;
pub const Opcode = op_mod.Opcode;
pub const IrInst = op_mod.IrInst;
pub const IrType = types.IrType;

pub const IrBlock = extern struct {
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

pub const JitState = enum(u8) {
    cold = 0,
    compiled = 1,
    rejected = 2,
};

pub const IrFunc = struct {
    id: u32 = 0,
    param_count: u16 = 0,
    local_count: u16 = 0,
    result_type: IrType = .void,
    jit_state: JitState = .cold,
    jit_hits: u32 = 0,
    jit_entry: usize = 0,
    insts: arena_mod.PalVec(IrInst) = .{},
    blocks: arena_mod.PalVec(IrBlock) = .{},
    const_u64: arena_mod.PalVec(u64) = .{},
    const_v128: arena_mod.PalVec([2]u64) = .{},
    arg_pool: arena_mod.PalVec(ValueId) = .{},
    call_spans: arena_mod.PalVec(CallArgsSpan) = .{},
    br_tables: arena_mod.PalVec(BrTableSpan) = .{},
    br_targets: arena_mod.PalVec(u32) = .{},
    safepoints: arena_mod.PalVec(safepoint.SafepointEntry) = .{},

    pub fn deinit(self: *IrFunc, arena: *arena_mod.PalArena) void {
        self.insts.deinit(arena);
        self.blocks.deinit(arena);
        self.const_u64.deinit(arena);
        self.const_v128.deinit(arena);
        self.arg_pool.deinit(arena);
        self.call_spans.deinit(arena);
        self.br_tables.deinit(arena);
        self.br_targets.deinit(arena);
        self.safepoints.deinit(arena);
    }

    pub inline fn getInst(self: *const IrFunc, val: ValueId) *const IrInst {
        return &self.insts.items[val.index()];
    }

    pub inline fn getBlock(self: *const IrFunc, blk: BlockId) *const IrBlock {
        return &self.blocks.items[blk.index()];
    }

    pub inline fn getBlockMut(self: *IrFunc, blk: BlockId) *IrBlock {
        return &self.blocks.items[blk.index()];
    }

    pub fn createBlock(self: *IrFunc, arena: *arena_mod.PalArena) ?BlockId {
        const idx: u32 = @intCast(self.blocks.items.len);
        if (!self.blocks.append(arena, .{
            .first_inst = @intCast(self.insts.items.len),
        })) return null;
        return BlockId.fromIndex(idx);
    }

    pub fn beginBlock(self: *IrFunc, blk: BlockId) void {
        const b = self.getBlockMut(blk);
        b.first_inst = @intCast(self.insts.items.len);
        b.inst_count = 0;
    }

    pub fn appendInst(
        self: *IrFunc,
        arena: *arena_mod.PalArena,
        blk: BlockId,
        inst: IrInst,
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

    pub fn emitConstI32(self: *IrFunc, arena: *arena_mod.PalArena, blk: BlockId, val: i32) ?ValueId {
        return self.appendInst(arena, blk, .{
            .op = .const_i32,
            .ty = .i32,
            .flags = Opcode.const_i32.defaultFlags(),
            .aux = @bitCast(val),
        });
    }

    pub fn emitConstI64(self: *IrFunc, arena: *arena_mod.PalArena, blk: BlockId, val: i64) ?ValueId {
        const cidx: u32 = @intCast(self.const_u64.items.len);
        if (!self.const_u64.append(arena, @bitCast(val))) return null;
        return self.appendInst(arena, blk, .{
            .op = .const_i64,
            .ty = .i64,
            .flags = Opcode.const_i64.defaultFlags(),
            .aux = cidx,
        });
    }

    pub fn emitConstF64(self: *IrFunc, arena: *arena_mod.PalArena, blk: BlockId, val: f64) ?ValueId {
        const cidx: u32 = @intCast(self.const_u64.items.len);
        if (!self.const_u64.append(arena, @bitCast(val))) return null;
        return self.appendInst(arena, blk, .{
            .op = .const_f64,
            .ty = .f64,
            .flags = Opcode.const_f64.defaultFlags(),
            .aux = cidx,
        });
    }

    pub fn emitConstV128(self: *IrFunc, arena: *arena_mod.PalArena, blk: BlockId, lo: u64, hi: u64) ?ValueId {
        const cidx: u32 = @intCast(self.const_v128.items.len);
        if (!self.const_v128.append(arena, .{ lo, hi })) return null;
        return self.appendInst(arena, blk, .{
            .op = .const_v128,
            .ty = .v128,
            .flags = Opcode.const_v128.defaultFlags(),
            .aux = cidx,
        });
    }

    pub fn emitBlockParam(self: *IrFunc, arena: *arena_mod.PalArena, blk: BlockId, ty: IrType) ?ValueId {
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
        self: *IrFunc,
        arena: *arena_mod.PalArena,
        blk: BlockId,
        op: Opcode,
        ty: IrType,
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

    pub fn emitRet(self: *IrFunc, arena: *arena_mod.PalArena, blk: BlockId, val: ValueId) ?ValueId {
        return self.appendInst(arena, blk, .{
            .op = .ret,
            .ty = .void,
            .flags = Opcode.ret.defaultFlags(),
            .arg0 = val,
        });
    }

    pub fn emitBr(self: *IrFunc, arena: *arena_mod.PalArena, blk: BlockId, target: BlockId) ?ValueId {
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

    pub fn emitBrIf(
        self: *IrFunc,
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

    pub fn emitSafepointPoll(self: *IrFunc, arena: *arena_mod.PalArena, blk: BlockId) ?ValueId {
        const sp_idx: u32 = @intCast(self.safepoints.items.len);
        const inst_idx: u32 = @intCast(self.insts.items.len);
        if (!self.safepoints.append(arena, .{
            .native_pc_rel = 0,
            .ir_inst_idx = inst_idx,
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
        self: *IrFunc,
        arena: *arena_mod.PalArena,
        blk: BlockId,
        host_id: u16,
        result_ty: IrType,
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
            .ir_inst_idx = inst_idx,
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

test "IrFunc builds flat SSA blocks and instructions in PalArena" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var func: IrFunc = .{ .id = 1, .param_count = 2, .result_type = .i32 };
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
