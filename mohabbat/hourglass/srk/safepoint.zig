//! Safepoint side-tables for implicit suspension, deoptimization from Hot
//! Optimizing JIT back to Cold Interpreter, and precise Managed Heap GC root
//! scanning. Zero host unwind tables (`.eh_frame`) required.

const std = @import("std");

pub const SafepointKind = enum(u8) {
    poll = 0,
    call = 1,
    host_call = 2,
    guard_exit = 3,
    tlb_miss = 4,
    gc_alloc = 5,
};

/// Physical storage location of one abstract Cold Interpreter slot at a JIT safepoint.
pub const PhysLocKind = enum(u8) {
    gpr = 0,
    vec_reg = 1,
    stack_slot = 2,
    const_pool = 3,
    imm_zero = 4,
};

pub const PhysLoc = extern struct {
    slot_idx: u16,
    kind: PhysLocKind,
    is_gc_traced: u8, // 0 = raw scalar, 1 = gc_ref, 2 = dyn_val
    location: i32, // register index, frame-pointer-relative stack offset, or const index
};

pub const SafepointEntry = extern struct {
    native_pc_rel: u32, // Byte offset from compiled function start
    srk_inst_idx: u32, // Exact SrkInst / Cold Interpreter resume PC
    deopt_map_off: u32, // Start index into `PhysLoc[]`
    gc_bitmap_off: u32, // Start byte offset into bit-packed GC root bitmap
    live_slots: u16, // Number of `PhysLoc` entries for this safepoint
    flags: u16, // Low byte: `SafepointKind`, high byte: bit flags

    pub inline fn kind(self: SafepointEntry) SafepointKind {
        return @enumFromInt(@as(u8, @truncate(self.flags)));
    }
};

comptime {
    if (@sizeOf(PhysLoc) != 8) @compileError("PhysLoc must be 8 bytes");
    if (@sizeOf(SafepointEntry) != 20) @compileError("SafepointEntry must be 20 bytes");
}

pub const SafepointTable = struct {
    entries: []const SafepointEntry = &.{},
    locs: []const PhysLoc = &.{},
    gc_bitmaps: []const u8 = &.{},

    /// Binary search by `native_pc_rel` (entries are sorted ascending by emitter).
    pub fn findByPcRel(self: *const SafepointTable, pc_rel: u32) ?*const SafepointEntry {
        var lo: usize = 0;
        var hi: usize = self.entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const entry = &self.entries[mid];
            if (entry.native_pc_rel == pc_rel) return entry;
            if (entry.native_pc_rel < pc_rel) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return null;
    }

    pub fn entryLocs(self: *const SafepointTable, entry: *const SafepointEntry) []const PhysLoc {
        return self.locs[entry.deopt_map_off .. entry.deopt_map_off + entry.live_slots];
    }

    pub fn isSlotGcRoot(self: *const SafepointTable, entry: *const SafepointEntry, slot_bit: u16) bool {
        const byte_idx = entry.gc_bitmap_off + (slot_bit >> 3);
        if (byte_idx >= self.gc_bitmaps.len) return false;
        return ((self.gc_bitmaps[byte_idx] >> @as(u3, @truncate(slot_bit))) & 1) != 0;
    }
};

test "SafepointTable finds entries by PC offset and decodes GC root bitmaps" {
    const entries = [_]SafepointEntry{
        .{ .native_pc_rel = 0x10, .srk_inst_idx = 3, .deopt_map_off = 0, .gc_bitmap_off = 0, .live_slots = 2, .flags = @intFromEnum(SafepointKind.poll) },
        .{ .native_pc_rel = 0x28, .srk_inst_idx = 9, .deopt_map_off = 2, .gc_bitmap_off = 1, .live_slots = 1, .flags = @intFromEnum(SafepointKind.host_call) },
        .{ .native_pc_rel = 0x44, .srk_inst_idx = 15, .deopt_map_off = 3, .gc_bitmap_off = 2, .live_slots = 1, .flags = @intFromEnum(SafepointKind.guard_exit) },
    };
    const locs = [_]PhysLoc{
        .{ .slot_idx = 0, .kind = .gpr, .is_gc_traced = 0, .location = 0 },
        .{ .slot_idx = 1, .kind = .stack_slot, .is_gc_traced = 1, .location = -16 },
        .{ .slot_idx = 2, .kind = .gpr, .is_gc_traced = 2, .location = 3 },
        .{ .slot_idx = 0, .kind = .imm_zero, .is_gc_traced = 0, .location = 0 },
    };
    const bitmaps = [_]u8{ 0b0000_0010, 0b0000_0100, 0b0000_0000 };

    const table: SafepointTable = .{
        .entries = &entries,
        .locs = &locs,
        .gc_bitmaps = &bitmaps,
    };

    const hit = table.findByPcRel(0x28).?;
    try std.testing.expectEqual(@as(u32, 9), hit.srk_inst_idx);
    try std.testing.expectEqual(SafepointKind.host_call, hit.kind());
    try std.testing.expectEqual(@as(usize, 1), table.entryLocs(hit).len);
    try std.testing.expect(table.isSlotGcRoot(hit, 2));
    try std.testing.expect(!table.isSlotGcRoot(hit, 0));
    try std.testing.expect(table.findByPcRel(0x29) == null);
}
