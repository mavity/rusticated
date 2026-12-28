//! Dense integer error codes formatted without `@errorName` slice tables.
//! Keeps `.rodata` strictly relocation-free on all targets.

const std = @import("std");
const relptr = @import("relptr.zig");

pub const VmError = enum(u16) {
    none = 0,
    out_of_memory = 1,
    invalid_srk = 2,
    type_mismatch = 3,
    bounds_out_of_range = 4,
    division_by_zero = 5,
    integer_overflow = 6,
    unreachable_trap = 7,
    call_stack_overflow = 8,
    invalid_function_id = 9,
    invalid_safepoint = 10,
    guard_failed = 11,
    host_import_rejected = 12,
    wasm_decode_failed = 13,
    wasm_validation_failed = 14,
    jit_compile_failed = 15,
    jit_unsupported = 16,
    tlb_fault = 17,
    suspended = 18,
    gc_heap_exhausted = 19,
    unimplemented = 20,

    const Messages = relptr.PackedStringTable(&.{
        "ok",
        "out of memory",
        "invalid SRK",
        "type mismatch",
        "memory access out of bounds",
        "integer divide by zero",
        "integer overflow",
        "unreachable executed",
        "call stack exhausted",
        "invalid function id",
        "invalid safepoint",
        "speculative guard failed",
        "non-env host import rejected",
        "wasm binary decode failed",
        "wasm validation failed",
        "jit compilation failed",
        "jit unsupported by PAL",
        "virtual memory fault",
        "fiber suspended",
        "managed gc heap exhausted",
        "unimplemented operation",
    });

    /// Returns a packed static ASCII description from a pointer-free flat
    /// `.rodata` blob (`PackedStringTable`), preventing LLVM `SwitchToLookupTable`
    /// from emitting `.data.rel.ro` pointer arrays.
    pub fn message(self: VmError) []const u8 {
        return Messages.get(@intFromEnum(self));
    }
};

pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: VmError,

        pub inline fn isOk(self: @This()) bool {
            return self == .ok;
        }

        pub inline fn isErr(self: @This()) bool {
            return self == .err;
        }
    };
}

test "VmError codes and messages are dense and non-empty" {
    try std.testing.expectEqual(@as(u16, 0), @intFromEnum(VmError.none));
    try std.testing.expectEqualStrings("ok", VmError.none.message());
    try std.testing.expectEqualStrings("memory access out of bounds", VmError.bounds_out_of_range.message());
    try std.testing.expectEqualStrings("fiber suspended", VmError.suspended.message());

    const R = Result(u32);
    const ok_val: R = .{ .ok = 42 };
    const err_val: R = .{ .err = .out_of_memory };
    try std.testing.expect(ok_val.isOk());
    try std.testing.expect(!ok_val.isErr());
    try std.testing.expect(err_val.isErr());
}
