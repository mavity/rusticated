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

pub const FrameSlab = struct {
    prev: ?*FrameSlab,
    next: ?*FrameSlab = null,
    capacity: usize,
    used: usize,
};

pub const InterpFrame = struct {
    prev: ?*InterpFrame = null,
    func: *const func_mod.IrFunc,
    block_idx: u32 = 0,
    pc: u32 = 0,
    return_slot: u32 = 0,
    has_return_slot: bool = false,
    slots: []u64 = &.{},
    locals: []u64 = &.{},
    v128_slots: [][2]u64 = &.{},
    /// Bit `i` is 1 iff `slots[i]` holds a GC-traced `gc_ref` or `dyn_val`.
    gc_root_bitmap: []u8 = &.{},
    pooled: bool = false,
    saved_slab: ?*FrameSlab = null,
    saved_used: usize = 0,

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

        const local_count: usize = @max(func.local_count, func.param_count);
        const locals: []u64 = if (local_count > 0) blk: {
            const l = arena.allocSlice(u64, local_count) orelse {
                arena.freeSlice(slots);
                arena.destroy(frame);
                return null;
            };
            @memset(l, 0);
            break :blk l;
        } else &.{};

        const bitmap_bytes = (slot_count + 7) / 8;
        const gc_bitmap = arena.allocSlice(u8, bitmap_bytes) orelse {
            arena.freeSlice(locals);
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
                arena.freeSlice(locals);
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
            .locals = locals,
            .v128_slots = v128_slots,
            .gc_root_bitmap = gc_bitmap,
            .pooled = false,
        };
        return frame;
    }

    pub fn destroy(self: *InterpFrame, arena: *arena_mod.PalArena) void {
        if (self.pooled) return;
        arena.freeSlice(self.v128_slots);
        arena.freeSlice(self.gc_root_bitmap);
        arena.freeSlice(self.locals);
        arena.freeSlice(self.slots);
        arena.destroy(self);
    }

    pub inline fn isSlotGcRoot(self: *const InterpFrame, slot_idx: usize) bool {
        if (slot_idx >= self.slots.len) return false;
        return ((self.gc_root_bitmap[slot_idx >> 3] >> @as(u3, @truncate(slot_idx))) & 1) != 0;
    }
};

pub const Fiber = struct {
    const DEFAULT_SLAB_SIZE: usize = 256 * 1024;
    const SLAB_HDR_SIZE: usize = std.mem.alignForward(usize, @sizeOf(FrameSlab), 16);

    top_frame: ?*InterpFrame = null,
    root_slab: ?*FrameSlab = null,
    active_slab: ?*FrameSlab = null,
    state: FiberState = .ready,
    last_error: errors.VmError = .none,
    return_value: u64 = 0,
    suspend_reason: u32 = 0,
    budget_remaining: i64 = 10_000,
    call_depth: u32 = 0,
    max_call_depth: u32 = 1024,

    pub fn deinit(self: *Fiber, arena: *arena_mod.PalArena) void {
        // Free any non-pooled frames (e.g. reconstructed by deopt_stub).
        var cur = self.top_frame;
        while (cur) |f| {
            const prev = f.prev;
            f.destroy(arena);
            cur = prev;
        }
        self.top_frame = null;
        self.call_depth = 0;

        // Release root slab and all cached overflow FrameSlabs to backing.
        var s: ?*FrameSlab = self.root_slab;
        while (s) |node| {
            const nxt = node.next;
            const cap = node.capacity;
            arena.backing.free_fn(arena.backing.ctx, @ptrCast(node), cap);
            s = nxt;
        }
        self.root_slab = null;
        self.active_slab = null;
    }

    fn allocFromPool(self: *Fiber, arena: *arena_mod.PalArena, bytes: usize, alignment: usize) ?[*]u8 {
        const eff_align = @max(alignment, 8);
        if (self.active_slab == null) {
            self.active_slab = self.root_slab;
        }
        if (self.active_slab) |slab| {
            const base = @intFromPtr(slab);
            const aligned = std.mem.alignForward(usize, base + slab.used, eff_align);
            const end = std.math.add(usize, aligned, bytes) catch return null;
            if (end <= base + slab.capacity) {
                slab.used = end - base;
                return @ptrFromInt(aligned);
            }
            // Reuse a cached overflow slab if one is already large enough.
            if (slab.next) |nxt| {
                const nbase = @intFromPtr(nxt);
                const naligned = std.mem.alignForward(usize, nbase + SLAB_HDR_SIZE, eff_align);
                const nend = std.math.add(usize, naligned, bytes) catch return null;
                if (nend <= nbase + nxt.capacity) {
                    nxt.used = nend - nbase;
                    self.active_slab = nxt;
                    return @ptrFromInt(naligned);
                }
            }
        }

        // Allocate a new slab and splice it after `active_slab` (preserving any larger cached tail).
        const need = std.math.add(usize, SLAB_HDR_SIZE, bytes) catch return null;
        const cap = std.mem.alignForward(usize, @max(DEFAULT_SLAB_SIZE, need), 4096);
        const raw = arena.backing.alloc_fn(arena.backing.ctx, cap, 4096) orelse return null;
        const new_slab: *FrameSlab = @ptrCast(@alignCast(raw));
        const old_next = if (self.active_slab) |s| s.next else null;
        new_slab.* = .{
            .prev = self.active_slab,
            .next = old_next,
            .capacity = cap,
            .used = SLAB_HDR_SIZE + bytes,
        };
        if (self.active_slab) |s| {
            s.next = new_slab;
        } else {
            self.root_slab = new_slab;
        }
        if (old_next) |n| n.prev = new_slab;
        self.active_slab = new_slab;
        return raw + SLAB_HDR_SIZE;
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

        const saved_slab = self.active_slab;
        const saved_used = if (saved_slab) |s| s.used else 0;

        // Compute total contiguous frame footprint (8-byte aligned sections).
        const slot_count = func.insts.items.len;
        const local_count: usize = @max(func.local_count, func.param_count);
        const bitmap_bytes = std.mem.alignForward(usize, (slot_count + 7) / 8, 8);
        var has_v128 = false;
        for (func.insts.items) |inst| {
            if (inst.ty.isVector()) {
                has_v128 = true;
                break;
            }
        }

        const frame_bytes = std.mem.alignForward(usize, @sizeOf(InterpFrame), 8);
        const slots_bytes = slot_count * @sizeOf(u64);
        const locals_bytes = local_count * @sizeOf(u64);
        const v128_bytes: usize = if (has_v128) slot_count * @sizeOf([2]u64) else 0;
        const total = frame_bytes + slots_bytes + locals_bytes + bitmap_bytes + v128_bytes;

        const raw = self.allocFromPool(arena, total, 8) orelse return .out_of_memory;
        const frame: *InterpFrame = @ptrCast(@alignCast(raw));
        var cursor = raw + frame_bytes;

        const slots: []u64 = if (slot_count > 0) blk: {
            const p: [*]u64 = @ptrCast(@alignCast(cursor));
            cursor += slots_bytes;
            const s = p[0..slot_count];
            break :blk s;
        } else &.{};

        const locals: []u64 = if (local_count > 0) blk: {
            const p: [*]u64 = @ptrCast(@alignCast(cursor));
            cursor += locals_bytes;
            const l = p[0..local_count];
            @memset(l, 0);
            break :blk l;
        } else &.{};

        const gc_bitmap: []u8 = if (bitmap_bytes > 0) blk: {
            const b = cursor[0..bitmap_bytes];
            cursor += bitmap_bytes;
            @memset(b, 0);
            for (func.insts.items, 0..) |inst, idx| {
                if (inst.ty.isGcTraced()) {
                    b[idx >> 3] |= @as(u8, 1) << @as(u3, @truncate(idx));
                }
            }
            break :blk b;
        } else &.{};

        const v128_slots: [][2]u64 = if (has_v128 and slot_count > 0) blk: {
            const p: [*][2]u64 = @ptrCast(@alignCast(cursor));
            const v = p[0..slot_count];
            @memset(v, .{ 0, 0 });
            break :blk v;
        } else &.{};

        const start_pc = if (func.blocks.items.len > 0) func.blocks.items[0].first_inst else 0;
        frame.* = .{
            .prev = self.top_frame,
            .func = func,
            .block_idx = 0,
            .pc = start_pc,
            .return_slot = return_slot,
            .has_return_slot = has_return_slot,
            .slots = slots,
            .locals = locals,
            .v128_slots = v128_slots,
            .gc_root_bitmap = gc_bitmap,
            .pooled = true,
            .saved_slab = saved_slab,
            .saved_used = saved_used,
        };

        // Bind entry block parameters and mutable local slots `0..param_count` from `args`.
        if (func.blocks.items.len > 0) {
            const b0 = func.blocks.items[0];
            const copy_count = @min(args.len, b0.param_count);
            for (0..copy_count) |i| {
                frame.slots[b0.param_start + i] = args[i];
            }
        }
        const local_copy = @min(args.len, frame.locals.len);
        for (0..local_copy) |i| {
            frame.locals[i] = args[i];
        }

        self.top_frame = frame;
        self.call_depth += 1;
        self.state = .ready;
        self.last_error = .none;
        return .none;
    }

    pub inline fn popFrame(self: *Fiber, arena: *arena_mod.PalArena) ?*InterpFrame {
        const frame = self.top_frame orelse return null;
        const prev = frame.prev;
        if (frame.pooled) {
            if (frame.saved_slab) |s| {
                self.active_slab = s;
                s.used = frame.saved_used;
            } else if (self.root_slab) |r| {
                self.active_slab = r;
                r.used = SLAB_HDR_SIZE;
            }
        } else {
            frame.destroy(arena);
        }
        self.top_frame = prev;
        self.call_depth -= 1;
        return prev;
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
