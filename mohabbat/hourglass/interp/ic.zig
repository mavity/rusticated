//! Inline-cache feedback slots and hotness profiling counters shared between
//! the Cold Interpreter and the Dynamic Despatch Lowering JIT.

const std = @import("std");

pub const IcState = enum(u8) {
    uninitialized = 0,
    monomorphic = 1,
    polymorphic = 2,
    megamorphic = 3,
};

pub const InlineCacheSlot = extern struct {
    state: IcState = .uninitialized,
    observed_tag: u8 = 0,
    hit_count: u16 = 0,
    shape_id: u32 = 0,
    cached_offset_or_target: u32 = 0,
    miss_count: u32 = 0,

    pub inline fn recordShape(self: *InlineCacheSlot, shape_id: u32, offset: u32) void {
        switch (self.state) {
            .uninitialized => {
                self.state = .monomorphic;
                self.shape_id = shape_id;
                self.cached_offset_or_target = offset;
                self.hit_count = 1;
            },
            .monomorphic => {
                if (self.shape_id == shape_id) {
                    self.hit_count +|= 1;
                } else {
                    self.state = .polymorphic;
                    self.miss_count +|= 1;
                }
            },
            .polymorphic => {
                self.miss_count +|= 1;
                if (self.miss_count >= 8) {
                    self.state = .megamorphic;
                }
            },
            .megamorphic => {
                self.miss_count +|= 1;
            },
        }
    }
};

pub const HotnessCounter = extern struct {
    entry_hits: u32 = 0,
    backedge_hits: u32 = 0,
    jit_threshold: u32 = 256,
    compiled: bool = false,

    pub inline fn tickEntry(self: *HotnessCounter) bool {
        self.entry_hits +|= 1;
        return !self.compiled and self.entry_hits >= self.jit_threshold;
    }

    pub inline fn tickBackedge(self: *HotnessCounter) bool {
        self.backedge_hits +|= 1;
        return !self.compiled and self.backedge_hits >= self.jit_threshold;
    }
};

comptime {
    if (@sizeOf(InlineCacheSlot) != 16) @compileError("InlineCacheSlot must be 16 bytes");
}

test "InlineCacheSlot transitions monomorphic -> polymorphic -> megamorphic" {
    var ic: InlineCacheSlot = .{};
    ic.recordShape(10, 24);
    try std.testing.expectEqual(IcState.monomorphic, ic.state);
    ic.recordShape(10, 24);
    try std.testing.expectEqual(@as(u16, 2), ic.hit_count);
    ic.recordShape(11, 32);
    try std.testing.expectEqual(IcState.polymorphic, ic.state);
    for (0..8) |_| ic.recordShape(12, 40);
    try std.testing.expectEqual(IcState.megamorphic, ic.state);
}
