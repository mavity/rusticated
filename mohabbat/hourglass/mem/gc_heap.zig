//! Freestanding Managed Heap Substrate (isolated from Linear/Virtual Memory).
//! - 8-byte `GcHeader` with tri-color mark state & layout kind.
//! - 40-bit 8-byte-aligned compressed `GcRef` addressing from `heap_base`.
//! - 2-bit-per-block Allocation Table Byte (`ATB`) inspired by MicroPython.
//! - Precise root scanning over `InterpFrame` bitmaps (zero conservative scans).

const std = @import("std");
const value_mod = @import("../core/value.zig");
const arena_mod = @import("../core/arena.zig");
const frame_mod = @import("../interp/frame.zig");

pub const BLOCK_SIZE: usize = 32; // 32-byte GC block granularity (4x 8-byte alignment)

pub const GcColor = enum(u2) {
    white = 0,
    gray = 1,
    black = 2,
    free = 3,
};

pub const LayoutKind = enum(u8) {
    blob = 0, // Pointer-free raw bytes (strings, numbers, buffers)
    dyn_array = 1, // Contiguous array of `DynVal`s after `GcHeader`
    ref_array = 2, // Contiguous array of `GcRef`s after `GcHeader`
    shape_obj = 3, // Hidden-class object (`shape_id` + inline `DynVal` slots)
};

pub const GcHeader = extern struct {
    shape_or_type: u32 = 0,
    color_flags: u8 = 0,
    layout: LayoutKind = .blob,
    slot_count: u16 = 0, // Number of `DynVal`/`GcRef` slots for array/obj layouts

    pub inline fn color(self: *const GcHeader) GcColor {
        return @enumFromInt(@as(u2, @truncate(self.color_flags)));
    }

    pub inline fn setColor(self: *GcHeader, c: GcColor) void {
        self.color_flags = (self.color_flags & 0xFC) | @intFromEnum(c);
    }
};

comptime {
    if (@sizeOf(GcHeader) != 8) @compileError("GcHeader must be 8 bytes");
}

const AT_FREE: u2 = 0;
const AT_HEAD: u2 = 1;
const AT_TAIL: u2 = 2;
const AT_MARK: u2 = 3;

pub const GcHeap = struct {
    backing: arena_mod.BackingVtable,
    pool_base: [*]u8,
    pool_bytes: usize,
    total_blocks: usize,
    atb: []u8, // 4 blocks per byte (2 bits/block)
    gray_stack: arena_mod.PalVec(value_mod.GcRef) = .{},
    live_blocks: usize = 0,
    collections: u32 = 0,

    pub fn init(backing: arena_mod.BackingVtable, pool_bytes: usize) ?GcHeap {
        const aligned_pool = std.mem.alignForward(usize, @max(pool_bytes, 4096), 4096);
        const total_blocks = aligned_pool / BLOCK_SIZE;
        const atb_bytes = std.mem.alignForward(usize, (total_blocks + 3) / 4, 4096);

        const pool = backing.alloc_fn(backing.ctx, aligned_pool, 4096) orelse return null;
        const atb_ptr = backing.alloc_fn(backing.ctx, atb_bytes, 4096) orelse {
            backing.free_fn(backing.ctx, pool, aligned_pool);
            return null;
        };
        @memset(pool[0..aligned_pool], 0);
        @memset(atb_ptr[0..atb_bytes], 0);

        // Block 0 is permanently reserved so `GcRef.unit_offset == 0` is unambiguously null!
        var heap: GcHeap = .{
            .backing = backing,
            .pool_base = pool,
            .pool_bytes = aligned_pool,
            .total_blocks = total_blocks,
            .atb = atb_ptr[0..atb_bytes],
        };
        heap.setAtb(0, AT_HEAD);
        heap.live_blocks = 1;
        return heap;
    }

    pub fn deinit(self: *GcHeap, arena: *arena_mod.PalArena) void {
        self.gray_stack.deinit(arena);
        self.backing.free_fn(self.backing.ctx, self.atb.ptr, self.atb.len);
        self.backing.free_fn(self.backing.ctx, self.pool_base, self.pool_bytes);
    }

    inline fn getAtb(self: *const GcHeap, block: usize) u2 {
        const shift: u3 = @intCast((block & 3) * 2);
        return @truncate((self.atb[block >> 2] >> shift) & 3);
    }

    inline fn setAtb(self: *GcHeap, block: usize, kind: u2) void {
        const shift: u3 = @intCast((block & 3) * 2);
        const mask: u8 = ~(@as(u8, 3) << shift);
        self.atb[block >> 2] = (self.atb[block >> 2] & mask) | (@as(u8, kind) << shift);
    }

    pub inline fn headerPtr(self: *const GcHeap, ref: value_mod.GcRef) ?*GcHeader {
        if (ref.isNull()) return null;
        const off = ref.byteOffset();
        if (off >= self.pool_bytes) return null;
        return @ptrCast(@alignCast(self.pool_base + @as(usize, @intCast(off))));
    }

    pub inline fn payloadBytes(self: *const GcHeap, ref: value_mod.GcRef) ?[*]u8 {
        const hdr = self.headerPtr(ref) orelse return null;
        return @as([*]u8, @ptrCast(hdr)) + @sizeOf(GcHeader);
    }

    /// Allocates an object of `payload_len` bytes plus its 8-byte `GcHeader`.
    pub fn allocObject(
        self: *GcHeap,
        payload_len: usize,
        layout: LayoutKind,
        shape_or_type: u32,
        slot_count: u16,
    ) ?value_mod.GcRef {
        const total = std.math.add(usize, @sizeOf(GcHeader), payload_len) catch return null;
        const needed_blocks = (total + BLOCK_SIZE - 1) / BLOCK_SIZE;
        if (needed_blocks == 0 or needed_blocks >= self.total_blocks) return null;

        // First-fit contiguous free block scan starting at block 1 (block 0 is null sentinel).
        var run_start: usize = 1;
        var run_len: usize = 0;
        var b: usize = 1;
        while (b < self.total_blocks) : (b += 1) {
            if (self.getAtb(b) == AT_FREE) {
                if (run_len == 0) run_start = b;
                run_len += 1;
                if (run_len == needed_blocks) break;
            } else {
                run_len = 0;
            }
        }
        if (run_len < needed_blocks) return null;

        self.setAtb(run_start, AT_HEAD);
        for (1..needed_blocks) |k| {
            self.setAtb(run_start + k, AT_TAIL);
        }
        self.live_blocks += needed_blocks;

        const byte_off: u64 = @as(u64, run_start) * BLOCK_SIZE;
        const ptr = self.pool_base + @as(usize, @intCast(byte_off));
        @memset(ptr[0 .. needed_blocks * BLOCK_SIZE], 0);
        const hdr: *GcHeader = @ptrCast(@alignCast(ptr));
        hdr.* = .{
            .shape_or_type = shape_or_type,
            .color_flags = @intFromEnum(GcColor.white),
            .layout = layout,
            .slot_count = slot_count,
        };
        return value_mod.GcRef.fromByteOffset(byte_off, @intFromEnum(layout));
    }

    pub fn markRef(self: *GcHeap, arena: *arena_mod.PalArena, ref: value_mod.GcRef) void {
        if (ref.isNull()) return;
        const off = ref.byteOffset();
        if (off >= self.pool_bytes) return;
        const block: usize = @intCast(off / BLOCK_SIZE);
        if (self.getAtb(block) != AT_HEAD) return;

        self.setAtb(block, AT_MARK);
        const hdr = self.headerPtr(ref) orelse return;
        hdr.setColor(.gray);
        _ = self.gray_stack.append(arena, ref);
    }

    pub fn markDynVal(self: *GcHeap, arena: *arena_mod.PalArena, dv: value_mod.DynVal) void {
        if (dv.asGcRef()) |ref| {
            self.markRef(arena, ref);
        }
    }

    /// Hybrid write barrier: if a black container stores a white child, shade the
    /// child gray so incremental marking never loses a reachable reference.
    pub fn writeBarrier(self: *GcHeap, arena: *arena_mod.PalArena, parent: value_mod.GcRef, child: value_mod.GcRef) void {
        const p_hdr = self.headerPtr(parent) orelse return;
        if (p_hdr.color() != .black) return;
        const c_hdr = self.headerPtr(child) orelse return;
        if (c_hdr.color() == .white) {
            self.markRef(arena, child);
        }
    }

    /// Precisely scans a chain of Cold Interpreter heap frames using their
    /// exact SSA-derived `gc_root_bitmap` (linear memory is never touched).
    pub fn markFiberRoots(self: *GcHeap, arena: *arena_mod.PalArena, fiber: *const frame_mod.Fiber) void {
        var cur = fiber.top_frame;
        while (cur) |f| {
            for (f.slots, 0..) |raw_slot, idx| {
                if (!f.isSlotGcRoot(idx)) continue;
                const ty = f.func.insts.items[idx].ty;
                switch (ty) {
                    .gc_ref => self.markRef(arena, @bitCast(raw_slot)),
                    .dyn_val => self.markDynVal(arena, .{ .bits = raw_slot }),
                    else => {},
                }
            }
            cur = f.prev;
        }
    }

    /// Drains the gray worklist and sweeps all unmarked white blocks back to `AT_FREE`.
    pub fn finishMarkAndSweep(self: *GcHeap, arena: *arena_mod.PalArena) usize {
        while (self.gray_stack.items.len > 0) {
            const ref = self.gray_stack.items[self.gray_stack.items.len - 1];
            self.gray_stack.items.len -= 1;
            const hdr = self.headerPtr(ref) orelse continue;
            hdr.setColor(.black);

            const payload = self.payloadBytes(ref) orelse continue;
            switch (hdr.layout) {
                .blob => {},
                .dyn_array, .shape_obj => {
                    const slots: [*]const value_mod.DynVal = @ptrCast(@alignCast(payload));
                    for (0..hdr.slot_count) |i| {
                        self.markDynVal(arena, slots[i]);
                    }
                },
                .ref_array => {
                    const refs: [*]const value_mod.GcRef = @ptrCast(@alignCast(payload));
                    for (0..hdr.slot_count) |i| {
                        self.markRef(arena, refs[i]);
                    }
                },
            }
        }

        // Sweep pass
        var freed_blocks: usize = 0;
        var b: usize = 1;
        while (b < self.total_blocks) {
            const kind = self.getAtb(b);
            if (kind == AT_MARK) {
                self.setAtb(b, AT_HEAD);
                const hdr: *GcHeader = @ptrCast(@alignCast(self.pool_base + b * BLOCK_SIZE));
                hdr.setColor(.white);
                b += 1;
                while (b < self.total_blocks and self.getAtb(b) == AT_TAIL) : (b += 1) {}
            } else if (kind == AT_HEAD) {
                self.setAtb(b, AT_FREE);
                freed_blocks += 1;
                b += 1;
                while (b < self.total_blocks and self.getAtb(b) == AT_TAIL) : (b += 1) {
                    self.setAtb(b, AT_FREE);
                    freed_blocks += 1;
                }
            } else {
                b += 1;
            }
        }
        if (self.live_blocks >= freed_blocks) self.live_blocks -= freed_blocks else self.live_blocks = 1;
        self.collections += 1;
        return freed_blocks;
    }
};

test "GcHeap allocates compressed GcRefs, traces reachable graphs, and sweeps garbage" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var heap = GcHeap.init(arena_mod.TestBacking.vtable(), 4096).?;
    defer heap.deinit(&arena);

    const root_arr = heap.allocObject(16, .dyn_array, 1, 2).?;
    const child_blob = heap.allocObject(20, .blob, 2, 0).?;
    const garbage_blob = heap.allocObject(48, .blob, 3, 0).?;
    _ = garbage_blob;

    // Store child_blob inside root_arr[0].
    const slots: [*]value_mod.DynVal = @ptrCast(@alignCast(heap.payloadBytes(root_arr).?));
    slots[0] = value_mod.DynVal.fromGcRef(child_blob);
    slots[1] = value_mod.DynVal.fromInt32(99);

    // Mark only root_arr -> child_blob must survive, garbage_blob (2 blocks) must be swept.
    heap.markRef(&arena, root_arr);
    const freed = heap.finishMarkAndSweep(&arena);
    try std.testing.expectEqual(@as(usize, 2), freed);
    try std.testing.expectEqual(@as(u32, 1), heap.collections);
    // Live blocks = sentinel(1) + root_arr(1) + child_blob(1) = 3.
    try std.testing.expectEqual(@as(usize, 3), heap.live_blocks);
}
