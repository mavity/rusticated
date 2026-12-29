//! Interned UTF-8 atom table (`JSAtom`) for the JavaScript / TypeScript Frontend.
//! Atoms are 32-bit IDs compatible with `DynVal.fromSymbol(atom)` (`TAG_SYM`).
//! Uses an open-addressed FNV-1a hash table for O(1) interning.
//! Zero relocations; backed by concrete `*PalArena`.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");

pub const Atom = enum(u32) {
    none = 0,
    _,

    pub inline fn raw(self: Atom) u32 {
        return @intFromEnum(self);
    }
};

const Entry = struct {
    off: u32,
    len: u32,
    hash: u32,
};

pub const AtomTable = struct {
    arena: *arena_mod.PalArena,
    bytes: arena_mod.PalVec(u8) = .{},
    entries: arena_mod.PalVec(Entry) = .{},
    /// Open-addressed hash buckets storing 1-based atom IDs (`0` = empty).
    buckets: []u32 = &.{},

    pub fn init(arena: *arena_mod.PalArena) AtomTable {
        return .{ .arena = arena };
    }

    pub fn deinit(self: *AtomTable) void {
        self.bytes.deinit(self.arena);
        self.entries.deinit(self.arena);
        if (self.buckets.len > 0) self.arena.freeSlice(self.buckets);
        self.buckets = &.{};
    }

    fn hashBytes(s: []const u8) u32 {
        var h: u32 = 2166136261;
        for (s) |c| {
            h ^= c;
            h *%= 16777619;
        }
        return if (h == 0) 1 else h;
    }

    pub fn ensureBuckets(self: *AtomTable) bool {
        const want_min = (self.entries.items.len + 1) * 2;
        if (self.buckets.len >= want_min and self.buckets.len >= 64) return true;

        var new_cap: usize = if (self.buckets.len == 0) 64 else self.buckets.len * 2;
        while (new_cap < want_min) new_cap *= 2;
        const new_buckets = self.arena.allocSlice(u32, new_cap) orelse return false;
        @memset(new_buckets, 0);
        const mask = new_cap - 1;
        for (self.entries.items, 0..) |e, idx| {
            var slot: usize = @as(usize, e.hash) & mask;
            while (new_buckets[slot] != 0) slot = (slot + 1) & mask;
            new_buckets[slot] = @intCast(idx + 1);
        }
        if (self.buckets.len > 0) self.arena.freeSlice(self.buckets);
        self.buckets = new_buckets;
        return true;
    }

    pub fn intern(self: *AtomTable, s: []const u8) ?Atom {
        const h = hashBytes(s);
        if (self.buckets.len > 0) {
            const mask = self.buckets.len - 1;
            var slot: usize = @as(usize, h) & mask;
            while (self.buckets[slot] != 0) {
                const id = self.buckets[slot];
                const e = self.entries.items[id - 1];
                if (e.hash == h and e.len == s.len) {
                    const existing = self.bytes.items[e.off .. e.off + e.len];
                    if (std.mem.eql(u8, existing, s)) {
                        return @enumFromInt(id);
                    }
                }
                slot = (slot + 1) & mask;
            }
        }
        if (!self.ensureBuckets()) return null;
        const off: u32 = @intCast(self.bytes.items.len);
        if (!self.bytes.appendSlice(self.arena, s)) return null;
        if (!self.entries.append(self.arena, .{ .off = off, .len = @intCast(s.len), .hash = h })) return null;
        const new_id: u32 = @intCast(self.entries.items.len);
        const mask = self.buckets.len - 1;
        var slot: usize = @as(usize, h) & mask;
        while (self.buckets[slot] != 0) slot = (slot + 1) & mask;
        self.buckets[slot] = new_id;
        return @enumFromInt(new_id);
    }

    pub fn lookup(self: *const AtomTable, s: []const u8) ?Atom {
        if (self.buckets.len == 0) return null;
        const h = hashBytes(s);
        const mask = self.buckets.len - 1;
        var slot: usize = @as(usize, h) & mask;
        while (self.buckets[slot] != 0) {
            const id = self.buckets[slot];
            const e = self.entries.items[id - 1];
            if (e.hash == h and e.len == s.len) {
                const existing = self.bytes.items[e.off .. e.off + e.len];
                if (std.mem.eql(u8, existing, s)) return @enumFromInt(id);
            }
            slot = (slot + 1) & mask;
        }
        return null;
    }

    pub fn slice(self: *const AtomTable, atom: Atom) ?[]const u8 {
        const id = atom.raw();
        if (id == 0 or id > self.entries.items.len) return null;
        const e = self.entries.items[id - 1];
        return self.bytes.items[e.off .. e.off + e.len];
    }
};

test "AtomTable interns identical strings to the same 32-bit JSAtom" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var tbl = AtomTable.init(&arena);
    defer tbl.deinit();

    const a1 = tbl.intern("length").?;
    const a2 = tbl.intern("prototype").?;
    const a3 = tbl.intern("length").?;
    try std.testing.expectEqual(a1, a3);
    try std.testing.expect(a1 != a2);
    try std.testing.expectEqualStrings("length", tbl.slice(a1).?);
    try std.testing.expectEqualStrings("prototype", tbl.slice(a2).?);
    try std.testing.expectEqual(a1, tbl.lookup("length").?);
    try std.testing.expect(tbl.lookup("missing") == null);
}
