//! Heap-allocated activation frames (`InterpFrame`) and suspendable fibers
//! (`Fiber`) for the Cold Interpreter.
//! Frames live in `PalArena` rather than the native or WASM call stack, enabling
//! zero-cost safepoint suspension across arbitrary call depths.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const func_mod = @import("../ir/func.zig");

pub const FiberState = enum(u8) {
    ready = 0,
    suspended = 1,
    completed = 2,
    trapped = 3,
};

pub const InterpFrame = struct {
    prev: ?*InterpFrame = null,
    func: *const func_mod.IrFunc,
    block_idx: u32 = 0,
    pc: u32 = 0,
    return_slot: u32 = 0,
    has_return_slot: bool = false,
    slots: []u64 = &.{},
    v128_slots: [][2]u64 = &.{},
    /// Bit `i` is 1 iff `slots[i]` holds a GC-traced `gc_ref` or `dyn_val`.
    gc_root_bitmap: []u8 = &.{},

    pub fn create(
        arena: *arena_mod.PalArena,
        func: *const func_mod.IrFunc,
        prev: ?*InterpFrame,
        return_slot: u32,
        has_return_slot: bool,
    ) ?*InterpFrame {
        const frame = arena.create(InterpFrame) orelse return null;
        const slot_count = func.insts.items.len;
        const slots = arena.allocSlice(u64, slot_count) orelse {
            arena.destroy(frame);
            return null;
        };
        @memset(slots, 0);

        const bitmap_bytes = (slot_count + 7) / 8;
        const gc_bitmap = arena.allocSlice(u8, bitmap_bytes) orelse {
            arena.freeSlice(slots);
            arena.destroy(frame);
            return null;
        };
        @memset(gc_bitmap, 0);

        // Pre-populate precise GC-root bitmap from SSA types and count v128 slots.
        var has_v128 = false;
        for (func.insts.items, 0..) |inst, idx| {
            if (inst.ty.isGcTraced()) {
                gc_bitmap[idx >> 3] |= @as(u8, 1) << @as(u3, @truncate(idx));
            }
            if (inst.ty.isVector()) {
                has_v128 = true;
            }
        }

        var v128_slots: [][2]u64 = &.{};
        if (has_v128) {
            v128_slots = arena.allocSlice([2]u64, slot_count) orelse {
                arena.freeSlice(gc_bitmap);
                arena.freeSlice(slots);
                arena.destroy(frame);
                return null;
            };
            @memset(v128_slots, .{ 0, 0 });
        }

        const start_pc = if (func.blocks.items.len > 0) func.blocks.items[0].first_inst else 0;
        frame.* = .{
            .prev = prev,
            .func = func,
            .block_idx = 0,
            .pc = start_pc,
            .return_slot = return_slot,
            .has_return_slot = has_return_slot,
            .slots = slots,
            .v128_slots = v128_slots,
            .gc_root_bitmap = gc_bitmap,
        };
        return frame;
    }

    pub fn destroy(self: *InterpFrame, arena: *arena_mod.PalArena) void {
        arena.freeSlice(self.v128_slots);
        arena.freeSlice(self.gc_root_bitmap);
        arena.freeSlice(self.slots);
        arena.destroy(self);
    }

    pub inline fn isSlotGcRoot(self: *const InterpFrame, slot_idx: usize) bool {
        if (slot_idx >= self.slots.len) return false;
        return ((self.gc_root_bitmap[slot_idx >> 3] >> @as(u3, @truncate(slot_idx))) & 1) != 0;
    }
};

pub const Fiber = struct {
    top_frame: ?*InterpFrame = null,
    state: FiberState = .ready,
    last_error: errors.VmError = .none,
    return_value: u64 = 0,
    suspend_reason: u32 = 0,
    budget_remaining: i64 = 10_000,
    call_depth: u32 = 0,
    max_call_depth: u32 = 1024,

    pub fn deinit(self: *Fiber, arena: *arena_mod.PalArena) void {
        var cur = self.top_frame;
        while (cur) |f| {
            const prev = f.prev;
            f.destroy(arena);
            cur = prev;
        }
        self.top_frame = null;
        self.call_depth = 0;
    }

    pub fn pushFrame(
        self: *Fiber,
        arena: *arena_mod.PalArena,
        func: *const func_mod.IrFunc,
        args: []const u64,
        return_slot: u32,
        has_return_slot: bool,
    ) errors.VmError {
        if (self.call_depth >= self.max_call_depth) return .call_stack_overflow;
        const frame = InterpFrame.create(arena, func, self.top_frame, return_slot, has_return_slot) orelse return .out_of_memory;

        // Bind entry block parameters from `args`.
        if (func.blocks.items.len > 0) {
            const b0 = func.blocks.items[0];
            const copy_count = @min(args.len, b0.param_count);
            for (0..copy_count) |i| {
                frame.slots[b0.param_start + i] = args[i];
            }
        }

        self.top_frame = frame;
        self.call_depth += 1;
        self.state = .ready;
        self.last_error = .none;
        return .none;
    }

    /// Resumes a fiber that was suspended on a `call_host` safepoint by writing
    /// the asynchronous completion result into the suspended instruction's slot.
    pub fn resumeWithHostResult(self: *Fiber, result_val: u64) errors.VmError {
        if (self.state != .suspended) return .invalid_safepoint;
        const frame = self.top_frame orelse return .invalid_safepoint;
        if (frame.pc > 0 and frame.pc - 1 < frame.slots.len) {
            frame.slots[frame.pc - 1] = result_val;
        }
        self.state = .ready;
        self.last_error = .none;
        return .none;
    }
};

test "InterpFrame tracks precise GC-root bitmaps and Fiber unwinds cleanly" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.IrFunc = .{ .id = 1, .param_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);
    const b0 = f.createBlock(&arena).?;
    const p_int = f.emitBlockParam(&arena, b0, .i32).?;
    const p_gc = f.emitBlockParam(&arena, b0, .gc_ref).?;
    _ = p_gc;
    _ = f.emitRet(&arena, b0, p_int).?;

    var fiber: Fiber = .{};
    defer fiber.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, &f, &.{ 7, 0x100 }, 0, false));
    const top = fiber.top_frame.?;
    try std.testing.expect(!top.isSlotGcRoot(0));
    try std.testing.expect(top.isSlotGcRoot(1));
    try std.testing.expectEqual(@as(u64, 7), top.slots[0]);
    try std.testing.expectEqual(@as(u64, 0x100), top.slots[1]);
}
