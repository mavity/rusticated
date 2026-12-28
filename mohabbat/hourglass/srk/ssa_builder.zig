//! Braun et al. (2013) on-the-fly SSA construction for the SSA Runtime Kernel.
//! Converts mutable frontend variables (`var_id`) directly into single-assignment
//! `ValueId`s and `block_param` phis without a dominance-frontier pass.
//! Zero relocations; backed by concrete `*PalArena`.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const srk_types = @import("types.zig");
const op_mod = @import("opcode.zig");
const func_mod = @import("func.zig");

const ValueId = op_mod.ValueId;
const BlockId = op_mod.BlockId;
const SrkType = srk_types.SrkType;

const VarDefKey = extern struct {
    block_idx: u32,
    var_id: u32,
    val: ValueId,
    _pad: u32 = 0,
};

const IncompleteParam = extern struct {
    block_idx: u32,
    var_id: u32,
    param_val: ValueId,
    ty: SrkType,
    _pad: [3]u8 = @splat(0),
};

const PredEdge = extern struct {
    to_block: u32,
    from_block: u32,
};

pub const SsaBuilder = struct {
    arena: *arena_mod.PalArena,
    func: *func_mod.SrkFunc,
    defs: arena_mod.PalVec(VarDefKey) = .{},
    preds: arena_mod.PalVec(PredEdge) = .{},
    sealed: arena_mod.PalVec(bool) = .{},
    incomplete: arena_mod.PalVec(IncompleteParam) = .{},
    /// Resolved `(block_idx, param_idx)` predecessor args recorded by `sealBlock`.
    phi_args: arena_mod.PalVec(PhiArg) = .{},

    pub const PhiArg = extern struct {
        from_block: u32,
        to_block: u32,
        param_val: ValueId,
        arg_val: ValueId,
    };

    pub fn init(arena: *arena_mod.PalArena, func: *func_mod.SrkFunc) SsaBuilder {
        return .{ .arena = arena, .func = func };
    }

    pub fn deinit(self: *SsaBuilder) void {
        self.defs.deinit(self.arena);
        self.preds.deinit(self.arena);
        self.sealed.deinit(self.arena);
        self.incomplete.deinit(self.arena);
        self.phi_args.deinit(self.arena);
    }

    fn ensureBlockSlots(self: *SsaBuilder, blk: BlockId) bool {
        const idx = blk.index();
        while (self.sealed.items.len <= idx) {
            if (!self.sealed.append(self.arena, false)) return false;
        }
        return true;
    }

    pub fn addPred(self: *SsaBuilder, from: BlockId, to: BlockId) errors.VmError {
        if (!self.ensureBlockSlots(from) or !self.ensureBlockSlots(to)) return .out_of_memory;
        if (!self.preds.append(self.arena, .{ .from_block = from.index(), .to_block = to.index() })) {
            return .out_of_memory;
        }
        return .none;
    }

    pub fn writeVar(self: *SsaBuilder, var_id: u32, blk: BlockId, val: ValueId) errors.VmError {
        if (!self.ensureBlockSlots(blk)) return .out_of_memory;
        const b_idx = blk.index();
        var i = self.defs.items.len;
        while (i > 0) {
            i -= 1;
            const d = &self.defs.items[i];
            if (d.block_idx == b_idx and d.var_id == var_id) {
                d.val = val;
                return .none;
            }
        }
        if (!self.defs.append(self.arena, .{ .block_idx = b_idx, .var_id = var_id, .val = val })) {
            return .out_of_memory;
        }
        return .none;
    }

    fn lookupLocalDef(self: *const SsaBuilder, var_id: u32, blk: BlockId) ?ValueId {
        const b_idx = blk.index();
        var i = self.defs.items.len;
        while (i > 0) {
            i -= 1;
            const d = self.defs.items[i];
            if (d.block_idx == b_idx and d.var_id == var_id) return d.val;
        }
        return null;
    }

    pub fn readVar(self: *SsaBuilder, var_id: u32, ty: SrkType, blk: BlockId) errors.Result(ValueId) {
        if (self.lookupLocalDef(var_id, blk)) |v| return .{ .ok = v };
        return self.readVarRecursive(var_id, ty, blk);
    }

    fn readVarRecursive(self: *SsaBuilder, var_id: u32, ty: SrkType, blk: BlockId) errors.Result(ValueId) {
        if (!self.ensureBlockSlots(blk)) return .{ .err = .out_of_memory };
        const b_idx = blk.index();

        if (!self.sealed.items[b_idx]) {
            const p = self.func.emitBlockParam(self.arena, blk, ty) orelse return .{ .err = .out_of_memory };
            if (!self.incomplete.append(self.arena, .{
                .block_idx = b_idx,
                .var_id = var_id,
                .param_val = p,
                .ty = ty,
            })) return .{ .err = .out_of_memory };
            const w_err = self.writeVar(var_id, blk, p);
            if (w_err != .none) return .{ .err = w_err };
            return .{ .ok = p };
        }

        // Count predecessors of `blk`.
        var pred_count: usize = 0;
        var single_pred: u32 = 0;
        for (self.preds.items) |e| {
            if (e.to_block == b_idx) {
                single_pred = e.from_block;
                pred_count += 1;
            }
        }

        if (pred_count == 1) {
            const r = self.readVar(var_id, ty, BlockId.fromIndex(single_pred));
            if (r.isErr()) return r;
            const w_err = self.writeVar(var_id, blk, r.ok);
            if (w_err != .none) return .{ .err = w_err };
            return r;
        }

        // Multiple predecessors: break cycles by recording the new block_param before recursing.
        const p = self.func.emitBlockParam(self.arena, blk, ty) orelse return .{ .err = .out_of_memory };
        const w_err = self.writeVar(var_id, blk, p);
        if (w_err != .none) return .{ .err = w_err };
        const add_err = self.addPhiOperands(var_id, ty, blk, p);
        if (add_err != .none) return .{ .err = add_err };
        return .{ .ok = self.tryRemoveTrivialPhi(p) };
    }

    fn addPhiOperands(self: *SsaBuilder, var_id: u32, ty: SrkType, to_blk: BlockId, param_val: ValueId) errors.VmError {
        const to_idx = to_blk.index();
        // Snapshot predecessor list length because recursive `readVar` may append new edges.
        var pred_buf: [32]u32 = undefined;
        var count: usize = 0;
        for (self.preds.items) |e| {
            if (e.to_block == to_idx and count < pred_buf.len) {
                pred_buf[count] = e.from_block;
                count += 1;
            }
        }
        for (pred_buf[0..count]) |from_idx| {
            const r = self.readVar(var_id, ty, BlockId.fromIndex(from_idx));
            if (r.isErr()) return r.err;
            if (!self.phi_args.append(self.arena, .{
                .from_block = from_idx,
                .to_block = to_idx,
                .param_val = param_val,
                .arg_val = r.ok,
            })) return .out_of_memory;
        }
        return .none;
    }

    fn tryRemoveTrivialPhi(self: *SsaBuilder, param_val: ValueId) ValueId {
        var same: ValueId = .none;
        for (self.phi_args.items) |pa| {
            if (pa.param_val != param_val) continue;
            if (pa.arg_val == same or pa.arg_val == param_val) continue;
            if (!same.isNone()) return param_val; // Non-trivial: at least two distinct inputs.
            same = pa.arg_val;
        }
        if (same.isNone()) return param_val;

        // Replace uses of the trivial `block_param` across instructions & definitions.
        self.func.insts.items[param_val.index()].op = .nop;
        for (self.func.insts.items) |*inst| {
            if (inst.arg0 == param_val) inst.arg0 = same;
            if (inst.arg1 == param_val) inst.arg1 = same;
        }
        for (self.func.arg_pool.items) |*a| {
            if (a.* == param_val) a.* = same;
        }
        for (self.defs.items) |*d| {
            if (d.val == param_val) d.val = same;
        }
        for (self.phi_args.items) |*pa| {
            if (pa.arg_val == param_val) pa.arg_val = same;
        }
        return same;
    }

    /// Marks `blk` sealed once all predecessors are known, resolving incomplete
    /// `block_param` phis inserted before sealing.
    pub fn sealBlock(self: *SsaBuilder, blk: BlockId) errors.VmError {
        if (!self.ensureBlockSlots(blk)) return .out_of_memory;
        const b_idx = blk.index();
        self.sealed.items[b_idx] = true;

        var i: usize = 0;
        while (i < self.incomplete.items.len) {
            const inc = self.incomplete.items[i];
            if (inc.block_idx == b_idx) {
                const last = self.incomplete.items.len - 1;
                self.incomplete.items[i] = self.incomplete.items[last];
                self.incomplete.items.len = last;
                const err = self.addPhiOperands(inc.var_id, inc.ty, blk, inc.param_val);
                if (err != .none) return err;
                _ = self.tryRemoveTrivialPhi(inc.param_val);
            } else {
                i += 1;
            }
        }
        return .none;
    }
};

test "SsaBuilder constructs pure SSA loop phis and collapses trivial phis" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.SrkFunc = .{ .id = 1, .param_count = 1, .result_type = .i32 };
    defer f.deinit(&arena);

    var ssa = SsaBuilder.init(&arena, &f);
    defer ssa.deinit();

    const entry = f.createBlock(&arena).?;
    const loop_hdr = f.createBlock(&arena).?;
    const exit_blk = f.createBlock(&arena).?;

    // Entry: x = param, const_val = 7
    const p_x = f.emitBlockParam(&arena, entry, .i32).?;
    const c_7 = f.emitConstI32(&arena, entry, 7).?;
    try std.testing.expectEqual(errors.VmError.none, ssa.sealBlock(entry));
    try std.testing.expectEqual(errors.VmError.none, ssa.writeVar(0, entry, p_x));
    try std.testing.expectEqual(errors.VmError.none, ssa.writeVar(1, entry, c_7));
    try std.testing.expectEqual(errors.VmError.none, ssa.addPred(entry, loop_hdr));
    _ = f.emitBr(&arena, entry, loop_hdr).?;

    // Unsealed loop header reads var 0 (modified in loop -> real phi) and var 1 (unmodified -> trivial phi).
    f.beginBlock(loop_hdr);
    const x_phi = ssa.readVar(0, .i32, loop_hdr).ok;
    const c_phi = ssa.readVar(1, .i32, loop_hdr).ok;
    const one = f.emitConstI32(&arena, loop_hdr, 1).?;
    const x_next = f.emitBinary(&arena, loop_hdr, .sub, .i32, x_phi, one).?;
    try std.testing.expectEqual(errors.VmError.none, ssa.writeVar(0, loop_hdr, x_next));
    try std.testing.expectEqual(errors.VmError.none, ssa.addPred(loop_hdr, loop_hdr));
    try std.testing.expectEqual(errors.VmError.none, ssa.addPred(loop_hdr, exit_blk));
    _ = f.emitBrIf(&arena, loop_hdr, x_next, loop_hdr, exit_blk).?;

    // Seal loop header: `c_phi` collapses to `c_7` (trivial!), `x_phi` stays a real `block_param`!
    try std.testing.expectEqual(errors.VmError.none, ssa.sealBlock(loop_hdr));
    try std.testing.expectEqual(op_mod.Opcode.block_param, f.getInst(x_phi).op);
    try std.testing.expectEqual(op_mod.Opcode.nop, f.getInst(c_phi).op);

    f.beginBlock(exit_blk);
    try std.testing.expectEqual(errors.VmError.none, ssa.sealBlock(exit_blk));
    const ret_x = ssa.readVar(0, .i32, exit_blk).ok;
    try std.testing.expectEqual(x_next, ret_x);
    _ = f.emitRet(&arena, exit_blk, ret_x).?;
}
