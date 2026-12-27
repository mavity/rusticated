//! Cold Interpreter execution loop over flat Waist IR.
//! Uses a dense PC-relative switch (zero relocations), heap-allocated frames,
//! budget-enforced cooperative safepoint polling, and stackless async host
//! suspension.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const value_mod = @import("../core/value.zig");
const func_mod = @import("../ir/func.zig");
const op_mod = @import("../ir/opcode.zig");
const frame_mod = @import("frame.zig");
const linear_slab = @import("../mem/linear_slab.zig");

pub const HostCallOutcome = enum(u8) {
    completed = 0,
    suspend_fiber = 1,
    trap = 2,
};

pub const HostBridge = struct {
    ctx: ?*anyopaque = null,
    call_fn: ?*const fn (?*anyopaque, u16, []const u64, *u64) HostCallOutcome = null,
};

pub const InterpEnv = struct {
    arena: *arena_mod.PalArena,
    funcs: []const *const func_mod.IrFunc = &.{},
    linear_mem: ?*linear_slab.LinearSlab = null,
    host: HostBridge = .{},
};

inline fn asI32(v: u64) i32 {
    return @bitCast(@as(u32, @truncate(v)));
}

inline fn asU32(v: u64) u32 {
    return @truncate(v);
}

inline fn fromI32(v: i32) u64 {
    return @as(u64, @as(u32, @bitCast(v)));
}

inline fn asF32(v: u64) f32 {
    return @bitCast(@as(u32, @truncate(v)));
}

inline fn fromF32(v: f32) u64 {
    return @as(u64, @as(u32, @bitCast(v)));
}

inline fn asF64(v: u64) f64 {
    return @bitCast(v);
}

inline fn fromF64(v: f64) u64 {
    return @bitCast(v);
}

fn trapFiber(fiber: *frame_mod.Fiber, err: errors.VmError) frame_mod.FiberState {
    fiber.state = .trapped;
    fiber.last_error = err;
    return .trapped;
}

/// Runs `fiber` until it completes, traps, suspends on an async `call_host`,
/// or exhausts its cooperative `safepoint_poll` budget.
pub fn runFiber(env: *InterpEnv, fiber: *frame_mod.Fiber) frame_mod.FiberState {
    if (fiber.state != .ready) return fiber.state;

    var arg_scratch: [32]u64 = undefined;

    while (fiber.top_frame) |frame| {
        const func = frame.func;
        if (frame.pc >= func.insts.items.len) {
            return trapFiber(fiber, .invalid_ir);
        }

        const idx = frame.pc;
        const inst = func.insts.items[idx];
        frame.pc = idx + 1;

        const a0: u64 = if (inst.arg0.isNone()) 0 else frame.slots[inst.arg0.index()];
        const a1: u64 = if (inst.arg1.isNone()) 0 else frame.slots[inst.arg1.index()];

        switch (inst.op) {
            .nop, .block_param => {},

            .const_i32, .const_f32 => {
                frame.slots[idx] = @as(u64, inst.aux);
            },
            .const_i64, .const_f64, .const_dyn => {
                frame.slots[idx] = func.const_u64.items[inst.aux];
            },
            .const_v128 => {
                frame.v128_slots[idx] = func.const_v128.items[inst.aux];
            },
            .const_gc_null => {
                frame.slots[idx] = 0;
            },

            // Integer arithmetic
            .add => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, asU32(a0) +% asU32(a1))
                else
                    a0 +% a1;
            },
            .sub => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, asU32(a0) -% asU32(a1))
                else
                    a0 -% a1;
            },
            .mul => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, asU32(a0) *% asU32(a1))
                else
                    a0 *% a1;
            },
            .sdiv => {
                if (inst.ty == .i32) {
                    const rhs = asI32(a1);
                    if (rhs == 0) return trapFiber(fiber, .division_by_zero);
                    const lhs = asI32(a0);
                    if (lhs == std.math.minInt(i32) and rhs == -1) return trapFiber(fiber, .integer_overflow);
                    frame.slots[idx] = fromI32(@divTrunc(lhs, rhs));
                } else {
                    const rhs: i64 = @bitCast(a1);
                    if (rhs == 0) return trapFiber(fiber, .division_by_zero);
                    const lhs: i64 = @bitCast(a0);
                    if (lhs == std.math.minInt(i64) and rhs == -1) return trapFiber(fiber, .integer_overflow);
                    frame.slots[idx] = @bitCast(@divTrunc(lhs, rhs));
                }
            },
            .udiv => {
                if (inst.ty == .i32) {
                    const rhs = asU32(a1);
                    if (rhs == 0) return trapFiber(fiber, .division_by_zero);
                    frame.slots[idx] = @as(u64, asU32(a0) / rhs);
                } else {
                    if (a1 == 0) return trapFiber(fiber, .division_by_zero);
                    frame.slots[idx] = a0 / a1;
                }
            },
            .srem => {
                if (inst.ty == .i32) {
                    const rhs = asI32(a1);
                    if (rhs == 0) return trapFiber(fiber, .division_by_zero);
                    const lhs = asI32(a0);
                    frame.slots[idx] = if (lhs == std.math.minInt(i32) and rhs == -1) 0 else fromI32(@rem(lhs, rhs));
                } else {
                    const rhs: i64 = @bitCast(a1);
                    if (rhs == 0) return trapFiber(fiber, .division_by_zero);
                    const lhs: i64 = @bitCast(a0);
                    frame.slots[idx] = if (lhs == std.math.minInt(i64) and rhs == -1) 0 else @bitCast(@rem(lhs, rhs));
                }
            },
            .urem => {
                if (inst.ty == .i32) {
                    const rhs = asU32(a1);
                    if (rhs == 0) return trapFiber(fiber, .division_by_zero);
                    frame.slots[idx] = @as(u64, asU32(a0) % rhs);
                } else {
                    if (a1 == 0) return trapFiber(fiber, .division_by_zero);
                    frame.slots[idx] = a0 % a1;
                }
            },
            .bit_and => {
                frame.slots[idx] = if (inst.ty == .i32) @as(u64, asU32(a0) & asU32(a1)) else a0 & a1;
            },
            .bit_or => {
                frame.slots[idx] = if (inst.ty == .i32) @as(u64, asU32(a0) | asU32(a1)) else a0 | a1;
            },
            .bit_xor => {
                frame.slots[idx] = if (inst.ty == .i32) @as(u64, asU32(a0) ^ asU32(a1)) else a0 ^ a1;
            },
            .shl => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, asU32(a0) << @as(u5, @truncate(a1)))
                else
                    a0 << @as(u6, @truncate(a1));
            },
            .shr_u => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, asU32(a0) >> @as(u5, @truncate(a1)))
                else
                    a0 >> @as(u6, @truncate(a1));
            },
            .shr_s => {
                frame.slots[idx] = if (inst.ty == .i32)
                    fromI32(asI32(a0) >> @as(u5, @truncate(a1)))
                else
                    @bitCast(@as(i64, @bitCast(a0)) >> @as(u6, @truncate(a1)));
            },
            .rotl => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, std.math.rotl(u32, asU32(a0), @as(u5, @truncate(a1))))
                else
                    std.math.rotl(u64, a0, @as(u6, @truncate(a1)));
            },
            .rotr => {
                frame.slots[idx] = if (inst.ty == .i32)
                    @as(u64, std.math.rotr(u32, asU32(a0), @as(u5, @truncate(a1))))
                else
                    std.math.rotr(u64, a0, @as(u6, @truncate(a1)));
            },
            .clz => {
                frame.slots[idx] = if (inst.ty == .i32) @clz(asU32(a0)) else @clz(a0);
            },
            .ctz => {
                frame.slots[idx] = if (inst.ty == .i32) @ctz(asU32(a0)) else @ctz(a0);
            },
            .popcnt => {
                frame.slots[idx] = if (inst.ty == .i32) @popCount(asU32(a0)) else @popCount(a0);
            },
            .bswap => {
                frame.slots[idx] = if (inst.ty == .i32) @as(u64, @byteSwap(asU32(a0))) else @byteSwap(a0);
            },

            // Floating point
            .fadd => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(asF32(a0) + asF32(a1)) else fromF64(asF64(a0) + asF64(a1));
            },
            .fsub => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(asF32(a0) - asF32(a1)) else fromF64(asF64(a0) - asF64(a1));
            },
            .fmul => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(asF32(a0) * asF32(a1)) else fromF64(asF64(a0) * asF64(a1));
            },
            .fdiv => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(asF32(a0) / asF32(a1)) else fromF64(asF64(a0) / asF64(a1));
            },
            .fsqrt => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(@sqrt(asF32(a0))) else fromF64(@sqrt(asF64(a0)));
            },
            .fneg => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(-asF32(a0)) else fromF64(-asF64(a0));
            },
            .fabs => {
                frame.slots[idx] = if (inst.ty == .f32) fromF32(@abs(asF32(a0))) else fromF64(@abs(asF64(a0)));
            },

            // Comparisons & conversions
            .icmp_eq => {
                const ty0 = func.getInst(inst.arg0).ty;
                const eq = if (ty0 == .i32) asU32(a0) == asU32(a1) else a0 == a1;
                frame.slots[idx] = @intFromBool(eq);
            },
            .icmp_ne => {
                const ty0 = func.getInst(inst.arg0).ty;
                const ne = if (ty0 == .i32) asU32(a0) != asU32(a1) else a0 != a1;
                frame.slots[idx] = @intFromBool(ne);
            },
            .icmp_slt => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asI32(a0) < asI32(a1) else @as(i64, @bitCast(a0)) < @as(i64, @bitCast(a1));
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_sle => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asI32(a0) <= asI32(a1) else @as(i64, @bitCast(a0)) <= @as(i64, @bitCast(a1));
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_sgt => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asI32(a0) > asI32(a1) else @as(i64, @bitCast(a0)) > @as(i64, @bitCast(a1));
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_sge => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asI32(a0) >= asI32(a1) else @as(i64, @bitCast(a0)) >= @as(i64, @bitCast(a1));
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_ult => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asU32(a0) < asU32(a1) else a0 < a1;
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_ule => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asU32(a0) <= asU32(a1) else a0 <= a1;
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_ugt => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asU32(a0) > asU32(a1) else a0 > a1;
                frame.slots[idx] = @intFromBool(res);
            },
            .icmp_uge => {
                const ty0 = func.getInst(inst.arg0).ty;
                const res = if (ty0 == .i32) asU32(a0) >= asU32(a1) else a0 >= a1;
                frame.slots[idx] = @intFromBool(res);
            },
            .sext => {
                const s: i64 = @as(i64, asI32(a0));
                frame.slots[idx] = @bitCast(s);
            },
            .zext => {
                frame.slots[idx] = @as(u64, asU32(a0));
            },
            .trunc => {
                frame.slots[idx] = @as(u64, asU32(a0));
            },
            .bitcast => {
                frame.slots[idx] = a0;
            },

            // Boxing & guards
            .box_i32 => {
                frame.slots[idx] = value_mod.DynVal.fromInt32(asI32(a0)).bits;
            },
            .box_f64 => {
                frame.slots[idx] = value_mod.DynVal.fromFloat(asF64(a0)).bits;
            },
            .box_gcref => {
                const ref: value_mod.GcRef = @bitCast(a0);
                frame.slots[idx] = value_mod.DynVal.fromGcRef(ref).bits;
            },
            .unbox_i32 => {
                const dv: value_mod.DynVal = .{ .bits = a0 };
                const v = dv.asInt32() orelse return trapFiber(fiber, .guard_failed);
                frame.slots[idx] = fromI32(v);
            },
            .unbox_f64 => {
                const dv: value_mod.DynVal = .{ .bits = a0 };
                const v = dv.asFloat() orelse return trapFiber(fiber, .guard_failed);
                frame.slots[idx] = fromF64(v);
            },
            .unbox_gcref => {
                const dv: value_mod.DynVal = .{ .bits = a0 };
                const v = dv.asGcRef() orelse return trapFiber(fiber, .guard_failed);
                frame.slots[idx] = @bitCast(v);
            },
            .guard_true => {
                if (a0 == 0) return trapFiber(fiber, .guard_failed);
            },
            .guard_nonnull => {
                if (a0 == 0) return trapFiber(fiber, .guard_failed);
            },
            .guard_bounds => {
                if (a0 >= a1) return trapFiber(fiber, .bounds_out_of_range);
            },

            // Linear memory substrate
            .lin_load => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const addr = a0 +% @as(u64, inst.aux);
                switch (inst.ty) {
                    .i32, .f32 => {
                        const r = slab.loadInt(u32, addr);
                        if (r == .err) return trapFiber(fiber, r.err);
                        frame.slots[idx] = @as(u64, r.ok);
                    },
                    .i64, .f64, .raw_ptr => {
                        const r = slab.loadInt(u64, addr);
                        if (r == .err) return trapFiber(fiber, r.err);
                        frame.slots[idx] = r.ok;
                    },
                    else => return trapFiber(fiber, .type_mismatch),
                }
            },
            .lin_store => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const addr = a0 +% @as(u64, inst.aux);
                const val_ty = func.getInst(inst.arg1).ty;
                const err = switch (val_ty) {
                    .i32, .f32 => slab.storeInt(u32, addr, asU32(a1)),
                    .i64, .f64, .raw_ptr => slab.storeInt(u64, addr, a1),
                    else => errors.VmError.type_mismatch,
                };
                if (err != .none) return trapFiber(fiber, err);
            },
            .lin_memory_size => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                frame.slots[idx] = @as(u64, slab.pageCount());
            },
            .lin_memory_grow => {
                const slab = env.linear_mem orelse return trapFiber(fiber, .bounds_out_of_range);
                const prev = slab.grow(asU32(a0));
                frame.slots[idx] = if (prev) |p| @as(u64, p) else fromI32(-1);
            },

            // Control flow & safepoints
            .br => {
                const target_idx = inst.aux;
                if (target_idx >= func.blocks.items.len) return trapFiber(fiber, .invalid_ir);
                frame.block_idx = target_idx;
                frame.pc = func.blocks.items[target_idx].first_inst;
            },
            .br_if => {
                const blk = func.blocks.items[frame.block_idx];
                const target = if (asU32(a0) != 0) blk.succ0 else blk.succ1;
                if (target.isNone() or target.index() >= func.blocks.items.len) {
                    return trapFiber(fiber, .invalid_ir);
                }
                frame.block_idx = target.index();
                frame.pc = func.blocks.items[target.index()].first_inst;
            },
            .call => {
                const span = func.call_spans.items[inst.aux];
                if (span.target_id >= env.funcs.len) return trapFiber(fiber, .invalid_function_id);
                if (span.count > arg_scratch.len) return trapFiber(fiber, .invalid_ir);
                for (0..span.count) |i| {
                    const arg_v = func.arg_pool.items[span.start + i];
                    arg_scratch[i] = frame.slots[arg_v.index()];
                }
                const err = fiber.pushFrame(
                    env.arena,
                    env.funcs[span.target_id],
                    arg_scratch[0..span.count],
                    idx,
                    !inst.ty.isVoid(),
                );
                if (err != .none) return trapFiber(fiber, err);
            },
            .call_host => {
                const span = func.call_spans.items[inst.aux];
                if (span.count > arg_scratch.len) return trapFiber(fiber, .invalid_ir);
                for (0..span.count) |i| {
                    const arg_v = func.arg_pool.items[span.start + i];
                    arg_scratch[i] = frame.slots[arg_v.index()];
                }
                const cb = env.host.call_fn orelse return trapFiber(fiber, .host_import_rejected);
                var host_out: u64 = 0;
                switch (cb(env.host.ctx, span.target_id, arg_scratch[0..span.count], &host_out)) {
                    .completed => {
                        if (!inst.ty.isVoid()) frame.slots[idx] = host_out;
                    },
                    .suspend_fiber => {
                        // Frame `pc` already points to `idx + 1`; unwind immediately!
                        fiber.state = .suspended;
                        fiber.last_error = .suspended;
                        fiber.suspend_reason = span.target_id;
                        return .suspended;
                    },
                    .trap => return trapFiber(fiber, .unreachable_trap),
                }
            },
            .safepoint_poll => {
                fiber.budget_remaining -= 1;
                if (fiber.budget_remaining <= 0) {
                    fiber.state = .suspended;
                    fiber.last_error = .suspended;
                    fiber.suspend_reason = 0xFFFF;
                    return .suspended;
                }
            },
            .ret => {
                const ret_val: u64 = if (inst.arg0.isNone()) 0 else a0;
                const prev = frame.prev;
                const ret_slot = frame.return_slot;
                const has_ret = frame.has_return_slot;
                frame.destroy(env.arena);
                fiber.top_frame = prev;
                fiber.call_depth -= 1;
                if (prev) |caller| {
                    if (has_ret) caller.slots[ret_slot] = ret_val;
                } else {
                    fiber.return_value = ret_val;
                    fiber.state = .completed;
                    fiber.last_error = .none;
                    return .completed;
                }
            },
            .trap => return trapFiber(fiber, .unreachable_trap),

            else => return trapFiber(fiber, .unimplemented),
        }
    }

    fiber.state = .completed;
    return .completed;
}

test "Cold Interpreter executes linear memory ops, nested calls, and async host suspension" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var slab = linear_slab.LinearSlab.init(linear_slab.TestSlabBacking.vtable(), 1, 2).?;
    defer slab.deinit();

    // Callee (id 0): stores arg0 at linear[0], calls async host(7, arg0), adds linear[0] + host_result.
    var callee: func_mod.IrFunc = .{ .id = 0, .param_count = 1, .result_type = .i32 };
    defer callee.deinit(&arena);
    const cb0 = callee.createBlock(&arena).?;
    const cp0 = callee.emitBlockParam(&arena, cb0, .i32).?;
    const c_zero = callee.emitConstI32(&arena, cb0, 0).?;
    _ = callee.appendInst(&arena, cb0, .{
        .op = .lin_store,
        .ty = .void,
        .flags = op_mod.Opcode.lin_store.defaultFlags(),
        .arg0 = c_zero,
        .arg1 = cp0,
        .aux = 16,
    }).?;
    const host_val = callee.emitCallHost(&arena, cb0, 7, .i32, &.{cp0}).?;
    const loaded = callee.appendInst(&arena, cb0, .{
        .op = .lin_load,
        .ty = .i32,
        .flags = op_mod.Opcode.lin_load.defaultFlags(),
        .arg0 = c_zero,
        .aux = 16,
    }).?;
    const sum = callee.emitBinary(&arena, cb0, .add, .i32, host_val, loaded).?;
    _ = callee.emitRet(&arena, cb0, sum).?;

    // Caller (id 1): calls callee(30) and adds 12.
    var caller: func_mod.IrFunc = .{ .id = 1, .param_count = 0, .result_type = .i32 };
    defer caller.deinit(&arena);
    const mb0 = caller.createBlock(&arena).?;
    const c30 = caller.emitConstI32(&arena, mb0, 30).?;
    const span_idx: u32 = @intCast(caller.call_spans.items.len);
    const arg_start: u32 = @intCast(caller.arg_pool.items.len);
    try std.testing.expect(caller.arg_pool.append(&arena, c30));
    try std.testing.expect(caller.call_spans.append(&arena, .{ .start = arg_start, .count = 1, .target_id = 0 }));
    const call_res = caller.appendInst(&arena, mb0, .{
        .op = .call,
        .ty = .i32,
        .flags = op_mod.Opcode.call.defaultFlags(),
        .aux = span_idx,
    }).?;
    const c12 = caller.emitConstI32(&arena, mb0, 12).?;
    const final = caller.emitBinary(&arena, mb0, .add, .i32, call_res, c12).?;
    _ = caller.emitRet(&arena, mb0, final).?;

    const HostState = struct {
        seen_arg: u64 = 0,
        fn onHostCall(ctx: ?*anyopaque, host_id: u16, args: []const u64, _: *u64) HostCallOutcome {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            if (host_id == 7) {
                st.seen_arg = args[0];
                return .suspend_fiber;
            }
            return .trap;
        }
    };
    var host_state: HostState = .{};

    const funcs = [_]*const func_mod.IrFunc{ &callee, &caller };
    var env: InterpEnv = .{
        .arena = &arena,
        .funcs = &funcs,
        .linear_mem = &slab,
        .host = .{ .ctx = &host_state, .call_fn = HostState.onHostCall },
    };

    var fiber: frame_mod.Fiber = .{};
    defer fiber.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, &caller, &.{}, 0, false));

    // First run suspends deep inside callee on host_id == 7.
    try std.testing.expectEqual(frame_mod.FiberState.suspended, runFiber(&env, &fiber));
    try std.testing.expectEqual(@as(u64, 30), host_state.seen_arg);
    try std.testing.expectEqual(@as(u32, 2), fiber.call_depth);

    // Resume asynchronously with host result 100 -> 100 + 30 + 12 = 142.
    try std.testing.expectEqual(errors.VmError.none, fiber.resumeWithHostResult(100));
    try std.testing.expectEqual(frame_mod.FiberState.completed, runFiber(&env, &fiber));
    try std.testing.expectEqual(@as(u64, 142), fiber.return_value);
    try std.testing.expectEqual(@as(u32, 0), fiber.call_depth);
}
