//! Position-independent relative offset primitives for RO/ROM-safe tables.
//! Allows static data tables and dispatch descriptors with zero ABS64 relocations.

const std = @import("std");

/// Signed 32-bit offset relative to the address of the `RelOffset` field itself
/// or to a caller-supplied table base. Zero load-time relocations.
pub const RelOffset = packed struct(i32) {
    delta: i32,

    pub const zero: RelOffset = .{ .delta = 0 };

    pub inline fn resolveFrom(self: RelOffset, base: [*]const u8) [*]const u8 {
        const addr: isize = @intCast(@intFromPtr(base));
        return @ptrFromInt(@as(usize, @intCast(addr + @as(isize, self.delta))));
    }

    pub inline fn fromPointers(base: [*]const u8, target: [*]const u8) RelOffset {
        const diff: isize = @as(isize, @intCast(@intFromPtr(target))) - @as(isize, @intCast(@intFromPtr(base)));
        return .{ .delta = @intCast(diff) };
    }
};

/// Compact descriptor for a sub-slice inside a flat `.rodata` blob without
/// storing absolute pointers (unlike `[]const []const u8`).
pub const PackedSpan = extern struct {
    offset: u32,
    len: u32,

    pub inline fn slice(self: PackedSpan, blob: []const u8) []const u8 {
        return blob[self.offset .. self.offset + self.len];
    }
};

/// Builds a relocation-free flat byte blob and `PackedSpan` index at comptime.
pub fn PackedStringTable(comptime entries: []const []const u8) type {
    comptime var total_bytes: usize = 0;
    inline for (entries) |s| {
        total_bytes += s.len;
    }

    return struct {
        pub const count: usize = entries.len;
        pub const blob: [total_bytes]u8 = blk: {
            var buf: [total_bytes]u8 = undefined;
            var pos: usize = 0;
            for (entries) |s| {
                @memcpy(buf[pos .. pos + s.len], s);
                pos += s.len;
            }
            break :blk buf;
        };
        pub const spans: [entries.len]PackedSpan = blk: {
            var out: [entries.len]PackedSpan = undefined;
            var pos: usize = 0;
            for (entries, 0..) |s, i| {
                out[i] = .{ .offset = @intCast(pos), .len = @intCast(s.len) };
                pos += s.len;
            }
            break :blk out;
        };

        pub inline fn get(index: usize) []const u8 {
            return spans[index].slice(&blob);
        }
    };
}

test "RelOffset resolves relative pointers accurately" {
    const buf = [_]u8{ 10, 20, 30, 40, 50, 60 };
    const base: [*]const u8 = @ptrCast(&buf[2]);
    const fwd = RelOffset.fromPointers(base, @ptrCast(&buf[5]));
    const bwd = RelOffset.fromPointers(base, @ptrCast(&buf[0]));
    try std.testing.expectEqual(@as(i32, 3), fwd.delta);
    try std.testing.expectEqual(@as(i32, -2), bwd.delta);
    try std.testing.expectEqual(@as(u8, 60), fwd.resolveFrom(base)[0]);
    try std.testing.expectEqual(@as(u8, 10), bwd.resolveFrom(base)[0]);
}

test "PackedStringTable stores strings without pointer tables" {
    const Names = PackedStringTable(&.{ "i32", "f64", "v128", "gc_ref", "dyn_val" });
    try std.testing.expectEqual(@as(usize, 5), Names.count);
    try std.testing.expectEqualStrings("i32", Names.get(0));
    try std.testing.expectEqualStrings("v128", Names.get(2));
    try std.testing.expectEqualStrings("dyn_val", Names.get(4));
}
