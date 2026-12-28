//! Fixed-base Linear Memory Substrate (`LinearSlab`) completely invisible to GC.
//! Reserves contiguous virtual address space upfront via `MEM_RESERVE_ONLY` and
//! commits pages in place on `grow()` so `base_ptr` never relocates across async
//! PAL `Overlapped` I/O waits.

const std = @import("std");
const errors = @import("../core/errors.zig");

pub const WASM_PAGE_SIZE: usize = 65536;

pub const SlabBacking = struct {
    ctx: ?*anyopaque = null,
    reserve_fn: *const fn (?*anyopaque, usize) ?[*]u8,
    commit_fn: *const fn (?*anyopaque, [*]u8, usize) bool,
    release_fn: *const fn (?*anyopaque, [*]u8, usize) void,
};

pub const LinearSlab = struct {
    backing: SlabBacking,
    base_ptr: ?[*]u8 = null,
    reserved_bytes: usize = 0,
    committed_bytes: usize = 0,
    max_pages: u32 = 0,

    pub fn init(backing: SlabBacking, initial_pages: u32, max_pages: u32) ?LinearSlab {
        const effective_max: u32 = @max(max_pages, initial_pages);
        const reserve_bytes = std.math.mul(usize, @as(usize, effective_max), WASM_PAGE_SIZE) catch return null;
        const init_bytes = std.math.mul(usize, @as(usize, initial_pages), WASM_PAGE_SIZE) catch return null;

        var slab: LinearSlab = .{
            .backing = backing,
            .reserved_bytes = reserve_bytes,
            .max_pages = effective_max,
        };

        if (reserve_bytes > 0) {
            const base = backing.reserve_fn(backing.ctx, reserve_bytes) orelse return null;
            if (init_bytes > 0) {
                if (!backing.commit_fn(backing.ctx, base, init_bytes)) {
                    backing.release_fn(backing.ctx, base, reserve_bytes);
                    return null;
                }
                @memset(base[0..init_bytes], 0);
            }
            slab.base_ptr = base;
            slab.committed_bytes = init_bytes;
        }
        return slab;
    }

    pub fn deinit(self: *LinearSlab) void {
        if (self.base_ptr) |base| {
            self.backing.release_fn(self.backing.ctx, base, self.reserved_bytes);
        }
        self.base_ptr = null;
        self.reserved_bytes = 0;
        self.committed_bytes = 0;
    }

    pub inline fn pageCount(self: *const LinearSlab) u32 {
        return @intCast(self.committed_bytes / WASM_PAGE_SIZE);
    }

    /// Commits `delta_pages` in place without ever relocating `base_ptr`.
    /// Returns the previous page count, or `null` on OOM / cap exceeded.
    pub fn grow(self: *LinearSlab, delta_pages: u32) ?u32 {
        const old_pages = self.pageCount();
        const new_pages = std.math.add(u32, old_pages, delta_pages) catch return null;
        if (new_pages > self.max_pages) return null;
        if (delta_pages == 0) return old_pages;

        const base = self.base_ptr orelse return null;
        const delta_bytes = std.math.mul(usize, @as(usize, delta_pages), WASM_PAGE_SIZE) catch return null;
        const commit_ptr = base + self.committed_bytes;
        if (!self.backing.commit_fn(self.backing.ctx, commit_ptr, delta_bytes)) return null;
        @memset(commit_ptr[0..delta_bytes], 0);
        self.committed_bytes += delta_bytes;
        return old_pages;
    }

    pub inline fn slice(self: *const LinearSlab, offset: u64, len: u64) ?[]u8 {
        const base = self.base_ptr orelse {
            return if (offset == 0 and len == 0) @as([*]u8, undefined)[0..0] else null;
        };
        const end = std.math.add(u64, offset, len) catch return null;
        if (end > self.committed_bytes) return null;
        const off_u: usize = @intCast(offset);
        const len_u: usize = @intCast(len);
        return base[off_u .. off_u + len_u];
    }

    pub fn loadInt(self: *const LinearSlab, comptime T: type, addr: u64) errors.Result(T) {
        const bytes = self.slice(addr, @sizeOf(T)) orelse return .{ .err = .bounds_out_of_range };
        return .{ .ok = std.mem.readInt(T, bytes[0..@sizeOf(T)], .little) };
    }

    pub fn storeInt(self: *LinearSlab, comptime T: type, addr: u64, val: T) errors.VmError {
        const bytes = self.slice(addr, @sizeOf(T)) orelse return .bounds_out_of_range;
        std.mem.writeInt(T, bytes[0..@sizeOf(T)], val, .little);
        return .none;
    }

    pub fn copyWithin(self: *LinearSlab, dst: u64, src: u64, len: u64) errors.VmError {
        const dst_slice = self.slice(dst, len) orelse return .bounds_out_of_range;
        const src_slice = self.slice(src, len) orelse return .bounds_out_of_range;
        if (len == 0) return .none;
        if (@intFromPtr(dst_slice.ptr) < @intFromPtr(src_slice.ptr)) {
            for (0..dst_slice.len) |i| dst_slice[i] = src_slice[i];
        } else {
            var i = dst_slice.len;
            while (i > 0) {
                i -= 1;
                dst_slice[i] = src_slice[i];
            }
        }
        return .none;
    }

    pub fn fill(self: *LinearSlab, dst: u64, byte_val: u8, len: u64) errors.VmError {
        const dst_slice = self.slice(dst, len) orelse return .bounds_out_of_range;
        @memset(dst_slice, byte_val);
        return .none;
    }
};

pub const TestSlabBacking = struct {
    pub fn vtable() SlabBacking {
        return .{
            .ctx = null,
            .reserve_fn = reserveFn,
            .commit_fn = commitFn,
            .release_fn = releaseFn,
        };
    }

    fn reserveFn(_: ?*anyopaque, size: usize) ?[*]u8 {
        const mem = std.testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), size) catch return null;
        return mem.ptr;
    }

    fn commitFn(_: ?*anyopaque, _: [*]u8, _: usize) bool {
        return true;
    }

    fn releaseFn(_: ?*anyopaque, ptr: [*]u8, size: usize) void {
        const aligned: [*]align(4096) u8 = @alignCast(ptr);
        std.testing.allocator.free(aligned[0..size]);
    }
};

test "LinearSlab preserves fixed base_ptr across grow and enforces bounds" {
    var slab = LinearSlab.init(TestSlabBacking.vtable(), 1, 4).?;
    defer slab.deinit();

    const initial_base = slab.base_ptr.?;
    try std.testing.expectEqual(@as(u32, 1), slab.pageCount());
    try std.testing.expectEqual(errors.VmError.none, slab.storeInt(u32, 65532, 0x1234_5678));
    try std.testing.expectEqual(errors.VmError.bounds_out_of_range, slab.storeInt(u32, 65533, 1));

    const prev = slab.grow(2).?;
    try std.testing.expectEqual(@as(u32, 1), prev);
    try std.testing.expectEqual(@as(u32, 3), slab.pageCount());
    // Base pointer must never move on grow!
    try std.testing.expectEqual(initial_base, slab.base_ptr.?);

    try std.testing.expectEqual(@as(u32, 0x1234_5678), slab.loadInt(u32, 65532).ok);
    try std.testing.expectEqual(errors.VmError.none, slab.storeInt(u64, 131072, 0xCAFE_BABE_DEAD_BEEF));
    try std.testing.expectEqual(@as(u64, 0xCAFE_BABE_DEAD_BEEF), slab.loadInt(u64, 131072).ok);

    // Growing past max_pages returns null without mutating committed_bytes.
    try std.testing.expect(slab.grow(2) == null);
    try std.testing.expectEqual(@as(u32, 3), slab.pageCount());
}
