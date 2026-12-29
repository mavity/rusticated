//! Heap-allocated activation frames (`InterpFrame`) and suspendable fibers
//! (`Fiber`) for the Cold Interpreter.
//! Frames live in `PalArena` rather than the native or WASM call stack, enabling
//! zero-cost safepoint suspension across arbitrary call depths.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const func_mod = @import("../srk/func.zig");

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
    func: *const func_mod.SrkFunc,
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
    /// Optional frontend-owned per-frame metadata (e.g. JS lexical scope record
    /// or Bash function/local scope), passed to `InterpEnv.on_frame_pop` on return/unwind.
    user_data: usize = 0,

    pub fn create(
        arena: *arena_mod.PalArena,
        func: *const func_mod.SrkFunc,
        prev: ?*InterpFrame,
        return_slot: u32,
        has_return_slot: bool,
    ) ?*InterpFrame {
        if (@constCast(func).ensureFrameMeta(arena) != .none) return null;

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

        var v128_slots: [][2]u64 = &.{};
        if (func.has_v128) {
            v128_slots = arena.allocSlice([2]u64, slot_count) orelse {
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
            .gc_root_bitmap = func.gc_root_bitmap.items,
            .pooled = false,
        };
        return frame;
    }

    pub fn destroy(self: *InterpFrame, arena: *arena_mod.PalArena) void {
        if (self.pooled) return;
        arena.freeSlice(self.v128_slots);
        arena.freeSlice(self.locals);
        arena.freeSlice(self.slots);
        arena.destroy(self);
    }

    pub inline fn isSlotGcRoot(self: *const InterpFrame, slot_idx: usize) bool {
        const byte_idx = slot_idx >> 3;
        if (byte_idx >= self.gc_root_bitmap.len) return false;
        return ((self.gc_root_bitmap[byte_idx] >> @as(u3, @truncate(slot_idx))) & 1) != 0;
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
        func: *const func_mod.SrkFunc,
        args: []const u64,
        return_slot: u32,
        has_return_slot: bool,
    ) errors.VmError {
        if (self.call_depth >= self.max_call_depth) return .call_stack_overflow;

        const meta_err = @constCast(func).ensureFrameMeta(arena);
        if (meta_err != .none) return meta_err;

        const saved_slab = self.active_slab;
        const saved_used = if (saved_slab) |s| s.used else 0;

        // Compute total contiguous frame footprint (8-byte aligned sections).
        const slot_count = func.insts.items.len;
        const local_count: usize = @max(func.local_count, func.param_count);
        const has_v128 = func.has_v128;

        const frame_bytes = std.mem.alignForward(usize, @sizeOf(InterpFrame), 8);
        const slots_bytes = slot_count * @sizeOf(u64);
        const locals_bytes = local_count * @sizeOf(u64);
        const v128_bytes: usize = if (has_v128) slot_count * @sizeOf([2]u64) else 0;
        const total = frame_bytes + slots_bytes + locals_bytes + v128_bytes;

        const raw = self.allocFromPool(arena, total, 8) orelse return .out_of_memory;
        const frame: *InterpFrame = @ptrCast(@alignCast(raw));
        var cursor = raw + frame_bytes;

        const slots: []u64 = if (slot_count > 0) blk: {
            const p: [*]u64 = @ptrCast(@alignCast(cursor));
            cursor += slots_bytes;
            break :blk p[0..slot_count];
        } else &.{};

        const locals: []u64 = if (local_count > 0) blk: {
            const p: [*]u64 = @ptrCast(@alignCast(cursor));
            cursor += locals_bytes;
            break :blk p[0..local_count];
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
            .gc_root_bitmap = func.gc_root_bitmap.items,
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
        if (local_copy < frame.locals.len) {
            @memset(frame.locals[local_copy..], 0);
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

/// Minimal zero-relocation little-endian binary writer for `freeze()` snapshots.
pub const SnapWriter = struct {
    arena: *arena_mod.PalArena,
    buf: *arena_mod.PalVec(u8),

    pub fn writeU8(self: *SnapWriter, v: u8) bool {
        return self.buf.append(self.arena, v);
    }
    pub fn writeU16(self: *SnapWriter, v: u16) bool {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .little);
        return self.buf.appendSlice(self.arena, &b);
    }
    pub fn writeU32(self: *SnapWriter, v: u32) bool {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        return self.buf.appendSlice(self.arena, &b);
    }
    pub fn writeI32(self: *SnapWriter, v: i32) bool {
        return self.writeU32(@bitCast(v));
    }
    pub fn writeU64(self: *SnapWriter, v: u64) bool {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .little);
        return self.buf.appendSlice(self.arena, &b);
    }
    pub fn writeI64(self: *SnapWriter, v: i64) bool {
        return self.writeU64(@bitCast(v));
    }
    pub fn writeBytes(self: *SnapWriter, data: []const u8) bool {
        if (!self.writeU32(@intCast(data.len))) return false;
        if (data.len == 0) return true;
        return self.buf.appendSlice(self.arena, data);
    }
};

/// Minimal zero-relocation little-endian binary reader for `thaw()` snapshots.
pub const SnapReader = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn readU8(self: *SnapReader) ?u8 {
        if (self.pos + 1 > self.data.len) return null;
        const v = self.data[self.pos];
        self.pos += 1;
        return v;
    }
    pub fn readU16(self: *SnapReader) ?u16 {
        if (self.pos + 2 > self.data.len) return null;
        const v = std.mem.readInt(u16, self.data[self.pos..][0..2], .little);
        self.pos += 2;
        return v;
    }
    pub fn readU32(self: *SnapReader) ?u32 {
        if (self.pos + 4 > self.data.len) return null;
        const v = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }
    pub fn readI32(self: *SnapReader) ?i32 {
        return @bitCast(self.readU32() orelse return null);
    }
    pub fn readU64(self: *SnapReader) ?u64 {
        if (self.pos + 8 > self.data.len) return null;
        const v = std.mem.readInt(u64, self.data[self.pos..][0..8], .little);
        self.pos += 8;
        return v;
    }
    pub fn readI64(self: *SnapReader) ?i64 {
        return @bitCast(self.readU64() orelse return null);
    }
    pub fn readBytes(self: *SnapReader) ?[]const u8 {
        const n = self.readU32() orelse return null;
        if (self.pos + n > self.data.len) return null;
        const s = self.data[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }
};

pub const EncodeUserDataFn = *const fn (?*anyopaque, usize, *SnapWriter) bool;
pub const DecodeUserDataFn = *const fn (?*anyopaque, *SnapReader) ?usize;

/// Serializes an SRK `Fiber` and its entire heap frame stack (bottom-to-top)
/// into a portable byte stream with zero raw host pointers.
pub fn freezeFiber(
    fiber: *const Fiber,
    w: *SnapWriter,
    ud_ctx: ?*anyopaque,
    encode_ud: ?EncodeUserDataFn,
) bool {
    if (!w.writeU8(@intFromEnum(fiber.state))) return false;
    if (!w.writeU32(@intFromEnum(fiber.last_error))) return false;
    if (!w.writeU64(fiber.return_value)) return false;
    if (!w.writeU32(fiber.suspend_reason)) return false;
    if (!w.writeI64(fiber.budget_remaining)) return false;
    if (!w.writeU32(fiber.call_depth)) return false;

    if (fiber.call_depth == 0) return true;
    const frames = w.arena.allocSlice(*const InterpFrame, fiber.call_depth) orelse return false;
    defer w.arena.freeSlice(frames);
    var cur = fiber.top_frame;
    var idx: usize = fiber.call_depth;
    while (cur) |fr| {
        if (idx == 0) return false;
        idx -= 1;
        frames[idx] = fr;
        cur = fr.prev;
    }
    if (idx != 0) return false;

    for (frames) |fr| {
        if (!w.writeU32(fr.func.id)) return false;
        if (!w.writeU32(fr.block_idx)) return false;
        if (!w.writeU32(fr.pc)) return false;
        if (!w.writeU32(fr.return_slot)) return false;
        if (!w.writeU8(if (fr.has_return_slot) 1 else 0)) return false;
        if (!w.writeU32(@intCast(fr.slots.len))) return false;
        for (fr.slots) |sv| if (!w.writeU64(sv)) return false;
        if (!w.writeU32(@intCast(fr.locals.len))) return false;
        for (fr.locals) |lv| if (!w.writeU64(lv)) return false;
        if (!w.writeU32(@intCast(fr.v128_slots.len))) return false;
        for (fr.v128_slots) |vv| {
            if (!w.writeU64(vv[0])) return false;
            if (!w.writeU64(vv[1])) return false;
        }
        if (encode_ud) |efn| {
            if (!w.writeU8(if (fr.user_data != 0) 1 else 0)) return false;
            if (fr.user_data != 0) {
                if (!efn(ud_ctx, fr.user_data, w)) return false;
            }
        } else {
            if (!w.writeU8(0)) return false;
        }
    }
    return true;
}

/// Restores a frozen SRK `Fiber` and its activation frames against `funcs`.
pub fn thawFiber(
    arena: *arena_mod.PalArena,
    r: *SnapReader,
    funcs: []const *const func_mod.SrkFunc,
    ud_ctx: ?*anyopaque,
    decode_ud: ?DecodeUserDataFn,
) ?Fiber {
    const st_raw = r.readU8() orelse return null;
    const err_raw = r.readU32() orelse return null;
    const ret_val = r.readU64() orelse return null;
    const susp_reason = r.readU32() orelse return null;
    const budget = r.readI64() orelse return null;
    const depth = r.readU32() orelse return null;

    var fiber: Fiber = .{};
    errdefer fiber.deinit(arena);

    for (0..depth) |_| {
        const fid = r.readU32() orelse return null;
        if (fid >= funcs.len) return null;
        const blk_idx = r.readU32() orelse return null;
        const pc = r.readU32() orelse return null;
        const ret_slot = r.readU32() orelse return null;
        const has_ret = (r.readU8() orelse return null) != 0;

        if (fiber.pushFrame(arena, funcs[fid], &.{}, ret_slot, has_ret) != .none) return null;
        const fr = fiber.top_frame.?;
        fr.block_idx = blk_idx;
        fr.pc = pc;

        const sl_n = r.readU32() orelse return null;
        if (sl_n != fr.slots.len) return null;
        for (0..sl_n) |i| fr.slots[i] = r.readU64() orelse return null;

        const loc_n = r.readU32() orelse return null;
        if (loc_n != fr.locals.len) return null;
        for (0..loc_n) |i| fr.locals[i] = r.readU64() orelse return null;

        const v128_n = r.readU32() orelse return null;
        if (v128_n != fr.v128_slots.len) return null;
        for (0..v128_n) |i| {
            fr.v128_slots[i][0] = r.readU64() orelse return null;
            fr.v128_slots[i][1] = r.readU64() orelse return null;
        }

        const has_ud = (r.readU8() orelse return null) != 0;
        if (has_ud) {
            const dfn = decode_ud orelse return null;
            fr.user_data = dfn(ud_ctx, r) orelse return null;
        }
    }

    fiber.state = @enumFromInt(st_raw);
    fiber.last_error = @enumFromInt(err_raw);
    fiber.return_value = ret_val;
    fiber.suspend_reason = susp_reason;
    fiber.budget_remaining = budget;
    return fiber;
}

test "InterpFrame tracks precise GC-root bitmaps and Fiber unwinds cleanly" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var f: func_mod.SrkFunc = .{ .id = 1, .param_count = 2, .result_type = .i32 };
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
