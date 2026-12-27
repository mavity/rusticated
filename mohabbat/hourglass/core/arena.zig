//! Concrete relocation-free allocators backed directly by PAL memory hooks.
//! Zero `std.mem.Allocator.VTable` static pointer structs are emitted.

const std = @import("std");

pub const BackingVtable = struct {
    ctx: ?*anyopaque = null,
    alloc_fn: *const fn (?*anyopaque, usize, usize) ?[*]u8,
    free_fn: *const fn (?*anyopaque, [*]u8, usize) void,
};

/// Fast contiguous bump-slab arena for IR construction, JIT passes, and
/// phase-scoped temporary buffers. Supports O(1) bulk reset and deinit.
pub const BumpArena = struct {
    backing: BackingVtable,
    head: ?*SlabHeader = null,
    slab_size: usize = 64 * 1024,
    total_allocated: usize = 0,

    const SlabHeader = struct {
        prev: ?*SlabHeader,
        capacity: usize,
        used: usize,
    };

    pub fn init(backing: BackingVtable, slab_size: usize) BumpArena {
        return .{
            .backing = backing,
            .slab_size = @max(slab_size, 4096),
        };
    }

    pub fn deinit(self: *BumpArena) void {
        var cur = self.head;
        while (cur) |slab| {
            const prev = slab.prev;
            const cap = slab.capacity;
            self.backing.free_fn(self.backing.ctx, @ptrCast(slab), cap);
            cur = prev;
        }
        self.head = null;
        self.total_allocated = 0;
    }

    /// Rewinds the most recent slab and releases any overflow slabs.
    pub fn reset(self: *BumpArena) void {
        const keep = self.head orelse return;
        var cur = keep.prev;
        while (cur) |slab| {
            const prev = slab.prev;
            const cap = slab.capacity;
            self.backing.free_fn(self.backing.ctx, @ptrCast(slab), cap);
            cur = prev;
        }
        keep.prev = null;
        keep.used = @sizeOf(SlabHeader);
        self.total_allocated = 0;
    }

    pub fn allocBytes(self: *BumpArena, len: usize, alignment: usize) ?[*]u8 {
        const effective_align = @max(alignment, 8);
        if (self.head) |slab| {
            const base = @intFromPtr(slab);
            const aligned = std.mem.alignForward(usize, base + slab.used, effective_align);
            const end = std.math.add(usize, aligned, len) catch return null;
            if (end <= base + slab.capacity) {
                slab.used = end - base;
                self.total_allocated += len;
                return @ptrFromInt(aligned);
            }
        }

        const header_size = std.mem.alignForward(usize, @sizeOf(SlabHeader), effective_align);
        const min_cap = std.math.add(usize, header_size, len) catch return null;
        const cap = std.mem.alignForward(usize, @max(self.slab_size, min_cap), 4096);
        const raw = self.backing.alloc_fn(self.backing.ctx, cap, @max(effective_align, 4096)) orelse return null;
        const slab: *SlabHeader = @ptrCast(@alignCast(raw));
        slab.* = .{
            .prev = self.head,
            .capacity = cap,
            .used = header_size + len,
        };
        self.head = slab;
        self.total_allocated += len;
        return raw + header_size;
    }

    pub fn create(self: *BumpArena, comptime T: type) ?*T {
        const ptr = self.allocBytes(@sizeOf(T), @alignOf(T)) orelse return null;
        return @ptrCast(@alignCast(ptr));
    }

    pub fn allocSlice(self: *BumpArena, comptime T: type, count: usize) ?[]T {
        if (count == 0) return &.{};
        const bytes = std.math.mul(usize, @sizeOf(T), count) catch return null;
        const ptr = self.allocBytes(bytes, @alignOf(T)) orelse return null;
        const typed: [*]T = @ptrCast(@alignCast(ptr));
        return typed[0..count];
    }

    pub fn dupe(self: *BumpArena, comptime T: type, src: []const T) ?[]T {
        const dst = self.allocSlice(T, src.len) orelse return null;
        @memcpy(dst, src);
        return dst;
    }
};

/// General-purpose relocation-free PAL arena supporting individual frees and
/// growable buffers (`PalVec`). Uses segregated power-of-two size classes for
/// small objects (< 16 KiB) and direct PAL slabs for larger allocations.
pub const PalArena = struct {
    backing: BackingVtable,
    free_lists: [NUM_CLASSES]?*FreeNode = @splat(null),
    slabs: ?*PoolSlab = null,
    live_bytes: usize = 0,

    const MIN_CLASS_SHIFT: u6 = 4; // 16 bytes
    const MAX_CLASS_SHIFT: u6 = 14; // 16384 bytes
    const NUM_CLASSES: usize = (MAX_CLASS_SHIFT - MIN_CLASS_SHIFT) + 1; // 11 classes
    const POOL_SLAB_SIZE: usize = 64 * 1024;

    const FreeNode = struct {
        next: ?*FreeNode,
    };

    const PoolSlab = struct {
        prev: ?*PoolSlab,
        capacity: usize,
        used: usize,
    };

    const AllocHeader = extern struct {
        tag: u32, // class index (< NUM_CLASSES) or DIRECT_TAG
        _pad: u32 = 0,
        alloc_size: usize,
    };

    const DIRECT_TAG: u32 = 0xFFFF_FFFF;

    pub fn init(backing: BackingVtable) PalArena {
        return .{ .backing = backing };
    }

    pub fn deinit(self: *PalArena) void {
        var cur = self.slabs;
        while (cur) |slab| {
            const prev = slab.prev;
            const cap = slab.capacity;
            self.backing.free_fn(self.backing.ctx, @ptrCast(slab), cap);
            cur = prev;
        }
        self.slabs = null;
        self.free_lists = @splat(null);
        self.live_bytes = 0;
    }

    fn classForSize(total_size: usize) ?usize {
        if (total_size <= (@as(usize, 1) << MIN_CLASS_SHIFT)) return 0;
        if (total_size > (@as(usize, 1) << MAX_CLASS_SHIFT)) return null;
        const ceil_log2: u6 = @intCast(@bitSizeOf(usize) - @clz(total_size - 1));
        return @as(usize, ceil_log2 - MIN_CLASS_SHIFT);
    }

    fn classBlockSize(class_idx: usize) usize {
        return @as(usize, 1) << @intCast(MIN_CLASS_SHIFT + class_idx);
    }

    fn bumpFromPool(self: *PalArena, size: usize) ?[*]u8 {
        if (self.slabs) |slab| {
            if (slab.used + size <= slab.capacity) {
                const ptr: [*]u8 = @as([*]u8, @ptrCast(slab)) + slab.used;
                slab.used += size;
                return ptr;
            }
        }
        const raw = self.backing.alloc_fn(self.backing.ctx, POOL_SLAB_SIZE, 4096) orelse return null;
        const slab: *PoolSlab = @ptrCast(@alignCast(raw));
        const header_end = std.mem.alignForward(usize, @sizeOf(PoolSlab), 16);
        slab.* = .{
            .prev = self.slabs,
            .capacity = POOL_SLAB_SIZE,
            .used = header_end + size,
        };
        self.slabs = slab;
        return raw + header_end;
    }

    pub fn allocRaw(self: *PalArena, len: usize) ?[*]u8 {
        const total = std.math.add(usize, @sizeOf(AllocHeader), @max(len, 1)) catch return null;
        if (classForSize(total)) |cls| {
            const block_size = classBlockSize(cls);
            const raw: [*]u8 = if (self.free_lists[cls]) |node| blk: {
                self.free_lists[cls] = node.next;
                break :blk @ptrCast(node);
            } else self.bumpFromPool(block_size) orelse return null;

            const hdr: *AllocHeader = @ptrCast(@alignCast(raw));
            hdr.* = .{ .tag = @intCast(cls), .alloc_size = block_size };
            self.live_bytes += block_size;
            return raw + @sizeOf(AllocHeader);
        }

        const cap = std.mem.alignForward(usize, total, 4096);
        const raw = self.backing.alloc_fn(self.backing.ctx, cap, 4096) orelse return null;
        const hdr: *AllocHeader = @ptrCast(@alignCast(raw));
        hdr.* = .{ .tag = DIRECT_TAG, .alloc_size = cap };
        self.live_bytes += cap;
        return raw + @sizeOf(AllocHeader);
    }

    pub fn freeRaw(self: *PalArena, ptr: [*]u8) void {
        const raw = ptr - @sizeOf(AllocHeader);
        const hdr: *AllocHeader = @ptrCast(@alignCast(raw));
        const sz = hdr.alloc_size;
        if (self.live_bytes >= sz) self.live_bytes -= sz else self.live_bytes = 0;

        if (hdr.tag == DIRECT_TAG) {
            self.backing.free_fn(self.backing.ctx, raw, sz);
            return;
        }
        const cls: usize = hdr.tag;
        const node: *FreeNode = @ptrCast(@alignCast(raw));
        node.next = self.free_lists[cls];
        self.free_lists[cls] = node;
    }

    pub fn create(self: *PalArena, comptime T: type) ?*T {
        const raw = self.allocRaw(@sizeOf(T)) orelse return null;
        return @ptrCast(@alignCast(raw));
    }

    pub fn destroy(self: *PalArena, ptr: anytype) void {
        self.freeRaw(@ptrCast(ptr));
    }

    pub fn allocSlice(self: *PalArena, comptime T: type, count: usize) ?[]T {
        if (count == 0) return &.{};
        const bytes = std.math.mul(usize, @sizeOf(T), count) catch return null;
        const raw = self.allocRaw(bytes) orelse return null;
        const typed: [*]T = @ptrCast(@alignCast(raw));
        return typed[0..count];
    }

    pub fn freeSlice(self: *PalArena, slice: anytype) void {
        if (slice.len == 0) return;
        self.freeRaw(@ptrCast(slice.ptr));
    }
};

/// Relocation-free growable array backed by concrete `*PalArena`.
pub fn PalVec(comptime T: type) type {
    return struct {
        const Self = @This();

        items: []T = &.{},
        capacity: usize = 0,

        pub fn deinit(self: *Self, arena: *PalArena) void {
            if (self.capacity > 0) {
                arena.freeRaw(@ptrCast(self.items.ptr));
            }
            self.items = &.{};
            self.capacity = 0;
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            self.items.len = 0;
        }

        pub fn ensureUnusedCapacity(self: *Self, arena: *PalArena, extra: usize) bool {
            const needed = std.math.add(usize, self.items.len, extra) catch return false;
            if (needed <= self.capacity) return true;
            var new_cap = if (self.capacity == 0) 8 else self.capacity;
            while (new_cap < needed) {
                new_cap = std.math.mul(usize, new_cap, 2) catch needed;
                if (new_cap >= needed) break;
            }
            const new_slice = arena.allocSlice(T, new_cap) orelse return false;
            if (self.items.len > 0) {
                @memcpy(new_slice[0..self.items.len], self.items);
            }
            if (self.capacity > 0) {
                arena.freeRaw(@ptrCast(self.items.ptr));
            }
            const old_len = self.items.len;
            self.items = new_slice[0..old_len];
            self.capacity = new_cap;
            return true;
        }

        pub fn append(self: *Self, arena: *PalArena, val: T) bool {
            if (!self.ensureUnusedCapacity(arena, 1)) return false;
            const idx = self.items.len;
            self.items.ptr[idx] = val;
            self.items.len = idx + 1;
            return true;
        }

        pub fn appendSlice(self: *Self, arena: *PalArena, src: []const T) bool {
            if (src.len == 0) return true;
            if (!self.ensureUnusedCapacity(arena, src.len)) return false;
            const idx = self.items.len;
            @memcpy(self.items.ptr[idx .. idx + src.len], src);
            self.items.len = idx + src.len;
            return true;
        }
    };
}

/// Test-only host backing using `std.testing.allocator` (never compiled into freestanding slices).
pub const TestBacking = struct {
    pub fn vtable() BackingVtable {
        return .{
            .ctx = null,
            .alloc_fn = testAlloc,
            .free_fn = testFree,
        };
    }

    fn testAlloc(_: ?*anyopaque, size: usize, _: usize) ?[*]u8 {
        const mem = std.testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), size) catch return null;
        return mem.ptr;
    }

    fn testFree(_: ?*anyopaque, ptr: [*]u8, size: usize) void {
        const aligned: [*]align(4096) u8 = @alignCast(ptr);
        std.testing.allocator.free(aligned[0..size]);
    }
};

test "BumpArena allocates, resets, and frees cleanly" {
    var bump = BumpArena.init(TestBacking.vtable(), 4096);
    defer bump.deinit();

    const a = bump.allocSlice(u32, 64).?;
    for (a, 0..) |*slot, i| slot.* = @intCast(i * 3);
    try std.testing.expectEqual(@as(u32, 189), a[63]);

    // Trigger overflow slab.
    const big = bump.allocSlice(u8, 8192).?;
    @memset(big, 0xAB);
    try std.testing.expectEqual(@as(u8, 0xAB), big[8191]);

    bump.reset();
    try std.testing.expectEqual(@as(usize, 0), bump.total_allocated);
    const b = bump.create(u64).?;
    b.* = 0xCAFE_BABE;
    try std.testing.expectEqual(@as(u64, 0xCAFE_BABE), b.*);
}

test "PalArena and PalVec reuse small classes and free large slabs" {
    var arena = PalArena.init(TestBacking.vtable());
    defer arena.deinit();

    var vec: PalVec(u32) = .{};
    defer vec.deinit(&arena);

    for (0..500) |i| {
        try std.testing.expect(vec.append(&arena, @intCast(i)));
    }
    try std.testing.expectEqual(@as(usize, 500), vec.items.len);
    try std.testing.expectEqual(@as(u32, 499), vec.items[499]);

    // Direct large allocation (> 16 KiB)
    const huge = arena.allocSlice(u8, 32 * 1024).?;
    huge[0] = 7;
    huge[huge.len - 1] = 9;
    arena.freeSlice(huge);
}
