//! Core value representations for the optionally-typed SSA Runtime Kernel:
//! - `GcRef`: 40-bit 8-byte-aligned compressed offset from `gc_heap_base` (up to 8 TiB).
//! - `DynVal`: 64-bit quiet-NaN-boxed value compatible with x86_64 indefinite NaN (`0xFFF8...`),
//!   LA57, ARM64 TBI/PAC, and wasm32 hosts identically.

const std = @import("std");

/// Compressed Managed Heap object reference.
/// `0` denotes null; non-zero values encode `(host_ptr - gc_heap_base) >> 3`.
pub const GcRef = packed struct(u64) {
    unit_offset: u40 = 0,
    kind_hint: u8 = 0,
    _reserved: u16 = 0,

    pub const null_ref: GcRef = .{};
    pub const alignment: usize = 8;
    pub const max_unit_offset: u64 = (@as(u64, 1) << 40) - 1;

    pub inline fn isNull(self: GcRef) bool {
        return self.unit_offset == 0;
    }

    pub inline fn fromByteOffset(byte_offset: u64, kind_hint: u8) ?GcRef {
        if ((byte_offset & (alignment - 1)) != 0) return null;
        const units = byte_offset >> 3;
        if (units > max_unit_offset) return null;
        return .{
            .unit_offset = @intCast(units),
            .kind_hint = kind_hint,
        };
    }

    pub inline fn byteOffset(self: GcRef) u64 {
        return @as(u64, self.unit_offset) << 3;
    }

    pub inline fn resolvePtr(self: GcRef, gc_heap_base: [*]u8) ?[*]u8 {
        if (self.isNull()) return null;
        return gc_heap_base + @as(usize, @intCast(self.byteOffset()));
    }
};

/// Immediate singleton payloads carried under `DynVal.TAG_IMM`.
pub const ImmKind = enum(u32) {
    null_val = 0,
    undefined_val = 1,
    false_val = 2,
    true_val = 3,
    empty_sentinel = 4,
    stop_iteration = 5,
};

/// Uniform 64-bit NaN-boxed dynamic value.
///
/// Layout:
/// - `< 0xFFFA_0000_0000_0000`: Unboxed IEEE-754 `f64` (preserves finite doubles,
///   `±0.0`, `±Inf`, positive canonical qNaN `0x7FF8_...`, and x86_64 SSE hardware
///   indefinite qNaN `0xFFF8_...` without extra FP canonicalization).
/// - `bits >> 48 == 0xFFFA`: `ImmKind` singleton (`null`, `undefined`, `bool`, sentinels).
/// - `bits >> 48 == 0xFFFB`: Signed 32-bit small integer (`i32`) in low 32 bits.
/// - `bits >> 48 == 0xFFFC`: 32-bit interned symbol/atom/qstr ID in low 32 bits.
/// - `bits >> 48 == 0xFFFF`: Compressed 40-bit `GcRef` (bits `0..39` unit offset,
///   bits `40..47` 8-bit fast kind hint).
pub const DynVal = packed struct(u64) {
    bits: u64,

    pub const CANONICAL_QNAN: u64 = 0x7FF8_0000_0000_0000;
    pub const TAG_THRESHOLD: u64 = 0xFFFA_0000_0000_0000;

    pub const TAG_IMM: u16 = 0xFFFA;
    pub const TAG_INT32: u16 = 0xFFFB;
    pub const TAG_SYM: u16 = 0xFFFC;
    pub const TAG_GCREF: u16 = 0xFFFF;

    pub const PAYLOAD_40_MASK: u64 = 0x0000_00FF_FFFF_FFFF;
    pub const PAYLOAD_48_MASK: u64 = 0x0000_FFFF_FFFF_FFFF;

    pub const null_val: DynVal = fromImm(.null_val);
    pub const undefined_val: DynVal = fromImm(.undefined_val);
    pub const false_val: DynVal = fromImm(.false_val);
    pub const true_val: DynVal = fromImm(.true_val);
    pub const empty_sentinel: DynVal = fromImm(.empty_sentinel);
    pub const stop_iteration: DynVal = fromImm(.stop_iteration);

    pub inline fn tagPrefix(self: DynVal) u16 {
        return @intCast(self.bits >> 48);
    }

    pub inline fn fromFloat(v: f64) DynVal {
        const raw: u64 = @bitCast(v);
        if (raw >= TAG_THRESHOLD) {
            return .{ .bits = CANONICAL_QNAN };
        }
        return .{ .bits = raw };
    }

    pub inline fn isFloat(self: DynVal) bool {
        return self.bits < TAG_THRESHOLD;
    }

    pub inline fn asFloat(self: DynVal) ?f64 {
        if (!self.isFloat()) return null;
        return @bitCast(self.bits);
    }

    pub inline fn fromImm(kind: ImmKind) DynVal {
        return .{ .bits = (@as(u64, TAG_IMM) << 48) | @intFromEnum(kind) };
    }

    pub inline fn isImm(self: DynVal) bool {
        return self.tagPrefix() == TAG_IMM;
    }

    pub inline fn fromBool(b: bool) DynVal {
        return if (b) true_val else false_val;
    }

    pub inline fn asBool(self: DynVal) ?bool {
        if (self.bits == true_val.bits) return true;
        if (self.bits == false_val.bits) return false;
        return null;
    }

    pub inline fn fromInt32(v: i32) DynVal {
        const u: u32 = @bitCast(v);
        return .{ .bits = (@as(u64, TAG_INT32) << 48) | @as(u64, u) };
    }

    pub inline fn isInt32(self: DynVal) bool {
        return self.tagPrefix() == TAG_INT32;
    }

    pub inline fn asInt32(self: DynVal) ?i32 {
        if (!self.isInt32()) return null;
        return @bitCast(@as(u32, @truncate(self.bits)));
    }

    pub inline fn fromSymbol(sym_id: u32) DynVal {
        return .{ .bits = (@as(u64, TAG_SYM) << 48) | @as(u64, sym_id) };
    }

    pub inline fn isSymbol(self: DynVal) bool {
        return self.tagPrefix() == TAG_SYM;
    }

    pub inline fn asSymbol(self: DynVal) ?u32 {
        if (!self.isSymbol()) return null;
        return @truncate(self.bits);
    }

    pub inline fn fromGcRef(ref: GcRef) DynVal {
        const payload: u64 = @as(u64, ref.unit_offset) | (@as(u64, ref.kind_hint) << 40);
        return .{ .bits = (@as(u64, TAG_GCREF) << 48) | payload };
    }

    pub inline fn isGcRef(self: DynVal) bool {
        return self.tagPrefix() == TAG_GCREF;
    }

    pub inline fn asGcRef(self: DynVal) ?GcRef {
        if (!self.isGcRef()) return null;
        return .{
            .unit_offset = @truncate(self.bits & PAYLOAD_40_MASK),
            .kind_hint = @truncate((self.bits >> 40) & 0xFF),
        };
    }

    pub inline fn isNonNullGcRef(self: DynVal) bool {
        return self.isGcRef() and (self.bits & PAYLOAD_40_MASK) != 0;
    }
};

comptime {
    if (@sizeOf(GcRef) != 8) @compileError("GcRef must be 8 bytes");
    if (@sizeOf(DynVal) != 8) @compileError("DynVal must be 8 bytes");
}

test "DynVal preserves floats including -0.0, +/-Inf, and x86_64 indefinite qNaN" {
    const pos_zero = DynVal.fromFloat(0.0);
    const neg_zero = DynVal.fromFloat(-0.0);
    try std.testing.expect(pos_zero.isFloat());
    try std.testing.expect(neg_zero.isFloat());
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), neg_zero.bits);

    const pos_inf = DynVal.fromFloat(std.math.inf(f64));
    const neg_inf = DynVal.fromFloat(-std.math.inf(f64));
    try std.testing.expect(pos_inf.isFloat());
    try std.testing.expect(neg_inf.isFloat());
    try std.testing.expect(std.math.isPositiveInf(pos_inf.asFloat().?));
    try std.testing.expect(std.math.isNegativeInf(neg_inf.asFloat().?));

    // x86_64 SSE hardware indefinite qNaN (0xFFF8_0000_0000_0000) stays an unboxed float.
    const x86_indef_nan: f64 = @bitCast(@as(u64, 0xFFF8_0000_0000_0000));
    const boxed_indef = DynVal.fromFloat(x86_indef_nan);
    try std.testing.expect(boxed_indef.isFloat());
    try std.testing.expect(std.math.isNan(boxed_indef.asFloat().?));
    try std.testing.expectEqual(@as(u64, 0xFFF8_0000_0000_0000), boxed_indef.bits);

    // Exotic negative payload NaN in tag range is canonicalized to positive qNaN.
    const exotic_nan: f64 = @bitCast(@as(u64, 0xFFFF_1234_5678_9ABC));
    const boxed_exotic = DynVal.fromFloat(exotic_nan);
    try std.testing.expect(boxed_exotic.isFloat());
    try std.testing.expectEqual(DynVal.CANONICAL_QNAN, boxed_exotic.bits);
}

test "DynVal tags int32, immediates, symbols, and 40-bit compressed GcRef" {
    const min_i = DynVal.fromInt32(std.math.minInt(i32));
    const max_i = DynVal.fromInt32(std.math.maxInt(i32));
    const neg_one = DynVal.fromInt32(-1);
    try std.testing.expect(!min_i.isFloat());
    try std.testing.expectEqual(std.math.minInt(i32), min_i.asInt32().?);
    try std.testing.expectEqual(std.math.maxInt(i32), max_i.asInt32().?);
    try std.testing.expectEqual(@as(i32, -1), neg_one.asInt32().?);

    try std.testing.expectEqual(true, DynVal.fromBool(true).asBool().?);
    try std.testing.expectEqual(false, DynVal.fromBool(false).asBool().?);
    try std.testing.expect(DynVal.null_val.isImm());
    try std.testing.expect(DynVal.undefined_val.isImm());

    const sym = DynVal.fromSymbol(0xDEADBEEF);
    try std.testing.expect(sym.isSymbol());
    try std.testing.expectEqual(@as(u32, 0xDEADBEEF), sym.asSymbol().?);

    // Unaligned byte offset must be rejected.
    try std.testing.expect(GcRef.fromByteOffset(5, 1) == null);

    // High 40-bit offset (> 32-bit, exercising 8 TiB range).
    const big_off: u64 = (1 << 36) + 64;
    const ref = GcRef.fromByteOffset(big_off, 0x2A).?;
    const boxed_ref = DynVal.fromGcRef(ref);
    try std.testing.expect(boxed_ref.isGcRef());
    try std.testing.expect(boxed_ref.isNonNullGcRef());
    try std.testing.expect(!boxed_ref.isFloat());
    const unboxed = boxed_ref.asGcRef().?;
    try std.testing.expectEqual(big_off, unboxed.byteOffset());
    try std.testing.expectEqual(@as(u8, 0x2A), unboxed.kind_hint);
}
