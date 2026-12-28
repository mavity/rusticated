//! Closed optional type lattice for the SSA Resume kernel (SRK).
//! Strictly separates GC-traced managed references from raw linear/scalar values.

const std = @import("std");
const relptr = @import("../core/relptr.zig");

pub const SrkType = enum(u8) {
    void = 0,
    i32 = 1,
    i64 = 2,
    f32 = 3,
    f64 = 4,
    v128 = 5,
    raw_ptr = 6,
    gc_ref = 7,
    dyn_val = 8,

    const Names = relptr.PackedStringTable(&.{
        "void",
        "i32",
        "i64",
        "f32",
        "f64",
        "v128",
        "raw_ptr",
        "gc_ref",
        "dyn_val",
    });

    pub inline fn isVoid(self: SrkType) bool {
        return self == .void;
    }

    pub inline fn isInteger(self: SrkType) bool {
        return self == .i32 or self == .i64;
    }

    pub inline fn isFloat(self: SrkType) bool {
        return self == .f32 or self == .f64;
    }

    pub inline fn isVector(self: SrkType) bool {
        return self == .v128;
    }

    /// True if the Managed Heap GC must inspect slots of this type at safepoints.
    /// `raw_ptr` (linear/virtual memory) is strictly invisible to the GC.
    pub inline fn isGcTraced(self: SrkType) bool {
        return self == .gc_ref or self == .dyn_val;
    }

    pub inline fn isUnboxedScalar(self: SrkType) bool {
        return switch (self) {
            .i32, .i64, .f32, .f64, .raw_ptr => true,
            else => false,
        };
    }

    pub inline fn byteWidth(self: SrkType) u8 {
        return switch (self) {
            .void => 0,
            .i32, .f32 => 4,
            .i64, .f64, .raw_ptr, .gc_ref, .dyn_val => 8,
            .v128 => 16,
        };
    }

    /// Pointer-free `.rodata` string name via `PackedStringTable` (zero relocations).
    pub fn name(self: SrkType) []const u8 {
        return Names.get(@intFromEnum(self));
    }
};

test "SrkType cleanly separates GC-traced types from raw_ptr and scalars" {
    try std.testing.expect(!SrkType.raw_ptr.isGcTraced());
    try std.testing.expect(!SrkType.i64.isGcTraced());
    try std.testing.expect(!SrkType.v128.isGcTraced());
    try std.testing.expect(SrkType.gc_ref.isGcTraced());
    try std.testing.expect(SrkType.dyn_val.isGcTraced());
    try std.testing.expectEqual(@as(u8, 16), SrkType.v128.byteWidth());
    try std.testing.expectEqualStrings("dyn_val", SrkType.dyn_val.name());
}
