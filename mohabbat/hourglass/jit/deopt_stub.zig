//! Shared Hot-Optimizing-JIT -> Cold-Interpreter deoptimization and safepoint
//! suspension handoff (`deopt_stub.zig`).
//! Reconstructs an exact heap-allocated `InterpFrame` from `SafepointEntry`,
//! `ScratchRegs`, and the native JIT stack frame without host `.eh_frame`.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const context = @import("../core/context.zig");
const func_mod = @import("../srk/func.zig");
const safepoint = @import("../srk/safepoint.zig");
const frame_mod = @import("../interp/frame.zig");

pub const DeoptReason = enum(u32) {
    none = 0,
    guard_failed = 1,
    bounds_out_of_range = 2,
    safepoint_yield = 3,
    host_call_suspend = 4,
    tlb_miss = 5,
};

/// Reconstructs a Cold Interpreter `InterpFrame` from a JIT safepoint so
/// execution can resume seamlessly in the Cold Interpreter or park on a
/// `Fiber` across an asynchronous PAL `Overlapped` wait.
pub fn reconstructInterpFrame(
    arena: *arena_mod.PalArena,
    func: *const func_mod.SrkFunc,
    table: *const safepoint.SafepointTable,
    entry: *const safepoint.SafepointEntry,
    scratch: *const context.ScratchRegs,
    jit_stack_slots: []const u64,
    prev_frame: ?*frame_mod.InterpFrame,
) ?*frame_mod.InterpFrame {
    const frame = frame_mod.InterpFrame.create(arena, func, prev_frame, 0, false) orelse return null;

    // Locate the basic block containing `entry.srk_inst_idx`.
    for (func.blocks.items, 0..) |blk, b_idx| {
        if (entry.srk_inst_idx >= blk.first_inst and entry.srk_inst_idx < blk.first_inst + blk.inst_count) {
            frame.block_idx = @intCast(b_idx);
            break;
        }
    }
    frame.pc = entry.srk_inst_idx;

    // Restore mutable local slots `0..n_locals` and SSA slots from the JIT stack frame.
    const n_locals: usize = @max(func.local_count, func.param_count);
    const copy_locals = @min(n_locals, @min(frame.locals.len, jit_stack_slots.len));
    for (0..copy_locals) |i| {
        frame.locals[i] = jit_stack_slots[i];
    }
    if (jit_stack_slots.len > n_locals) {
        const avail_ssa = jit_stack_slots.len - n_locals;
        const copy_ssa = @min(avail_ssa, frame.slots.len);
        for (0..copy_ssa) |i| {
            frame.slots[i] = jit_stack_slots[n_locals + i];
        }
    }

    // Overlay any register-resident values specified by `PhysLoc` entries.
    if (table.locs.len > 0 and entry.deopt_map_off + entry.live_slots <= table.locs.len) {
        for (table.entryLocs(entry)) |loc| {
            if (loc.slot_idx >= frame.slots.len) continue;
            switch (loc.kind) {
                .gpr => {
                    const r: usize = @intCast(loc.location);
                    if (r < scratch.gpr.len) frame.slots[loc.slot_idx] = scratch.gpr[r];
                },
                .imm_zero => {
                    frame.slots[loc.slot_idx] = 0;
                },
                .const_pool => {
                    const ci: usize = @intCast(loc.location);
                    if (ci < func.const_u64.items.len) frame.slots[loc.slot_idx] = func.const_u64.items[ci];
                },
                .stack_slot, .vec_reg => {},
            }
        }
    }

    return frame;
}

/// Installs a reconstructed `InterpFrame` onto `fiber` for immediate
/// continuation in the Cold Interpreter (on guard deopt) or async parking.
pub fn handoffToFiber(
    arena: *arena_mod.PalArena,
    fiber: *frame_mod.Fiber,
    func: *const func_mod.SrkFunc,
    table: *const safepoint.SafepointTable,
    entry: *const safepoint.SafepointEntry,
    scratch: *const context.ScratchRegs,
    jit_stack_slots: []const u64,
    reason: DeoptReason,
) errors.VmError {
    const frame = reconstructInterpFrame(
        arena,
        func,
        table,
        entry,
        scratch,
        jit_stack_slots,
        fiber.top_frame,
    ) orelse return .out_of_memory;
    fiber.top_frame = frame;
    fiber.call_depth += 1;
    fiber.suspend_reason = @intFromEnum(reason);
    switch (reason) {
        .safepoint_yield, .host_call_suspend => {
            fiber.state = .suspended;
            fiber.last_error = .suspended;
        },
        .guard_failed, .none, .tlb_miss => {
            fiber.state = .ready;
            fiber.last_error = .none;
        },
        .bounds_out_of_range => {
            fiber.state = .trapped;
            fiber.last_error = .bounds_out_of_range;
        },
    }
    return .none;
}

test "deopt_stub reconstructs InterpFrame mid-function and completes in Cold Interpreter" {
    const despatch = @import("../interp/despatch.zig");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // Function: (a, b) -> (a + b) * 3, with safepoint_poll right before multiply.
    var f: func_mod.SrkFunc = .{ .id = 0, .param_count = 2, .local_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const a = f.emitBlockParam(&arena, b0, .i32).?;
    const b = f.emitBlockParam(&arena, b0, .i32).?;
    const sum = f.emitBinary(&arena, b0, .add, .i32, a, b).?;
    const poll = f.emitSafepointPoll(&arena, b0).?;
    const three = f.emitConstI32(&arena, b0, 3).?;
    const prod = f.emitBinary(&arena, b0, .mul, .i32, sum, three).?;
    _ = f.emitRet(&arena, b0, prod).?;

    // Simulate JIT deopting right after `poll` (srk_inst_idx = poll.index() + 1) with `sum` in GPR x9 = 14!
    const locs = [_]safepoint.PhysLoc{
        .{ .slot_idx = @intCast(sum.index()), .kind = .gpr, .is_gc_traced = 0, .location = 9 },
    };
    const entries = [_]safepoint.SafepointEntry{
        .{
            .native_pc_rel = 0x20,
            .srk_inst_idx = poll.index() + 1,
            .deopt_map_off = 0,
            .gc_bitmap_off = 0,
            .live_slots = 1,
            .flags = @intFromEnum(safepoint.SafepointKind.guard_exit),
        },
    };
    const table: safepoint.SafepointTable = .{ .entries = &entries, .locs = &locs };

    var scratch: context.ScratchRegs = .{};
    scratch.gpr[9] = 14; // a + b = 5 + 9 = 14
    const jit_stack = [_]u64{ 5, 9, 5, 9, 0, 0, 0, 0, 0 };

    var fiber: frame_mod.Fiber = .{};
    defer fiber.deinit(&arena);
    try std.testing.expectEqual(
        errors.VmError.none,
        handoffToFiber(&arena, &fiber, &f, &table, &entries[0], &scratch, &jit_stack, .guard_failed),
    );

    const funcs = [_]*const func_mod.SrkFunc{&f};
    var env: despatch.InterpEnv = .{ .arena = &arena, .funcs = &funcs };
    try std.testing.expectEqual(frame_mod.FiberState.completed, despatch.runFiber(&env, &fiber));
    try std.testing.expectEqual(@as(u64, 42), fiber.return_value); // 14 * 3 = 42!
}
