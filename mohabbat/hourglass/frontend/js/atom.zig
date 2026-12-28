//! Interned UTF-8 atom table (`JSAtom`) for the JavaScript / TypeScript Frontend.
//! Atoms are 32-bit IDs compatible with `DynVal.fromSym(atom)` (`TAG_SYM`).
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

    pub fn init(arena: *arena_mod.PalArena) AtomTable {
        return .{ .arena = arena };
    }

    pub fn deinit(self: *AtomTable) void {
        self.bytes.deinit(self.arena);
        self.entries.deinit(self.arena);
    }

    fn hashBytes(s: []const u8) u32 {
        var h: u32 = 2166136261;
        for (s) |c| {
            h ^= c;
            h *%= 16777619;
        }
        return h;
    }

    pub fn intern(self: *AtomTable, s: []const u8) ?Atom {
        const h = hashBytes(s);
        for (self.entries.items, 0..) |e, idx| {
            if (e.hash == h and e.len == s.len) {
                const existing = self.bytes.items[e.off .. e.off + e.len];
                if (std.mem.eql(u8, existing, s)) {
                    return @enumFromInt(@as(u32, @intCast(idx + 1)));
                }
            }
        }
        const off: u32 = @intCast(self.bytes.items.len);
        if (!self.bytes.appendSlice(self.arena, s)) return null;
        if (!self.entries.append(self.arena, .{ .off = off, .len = @intCast(s.len), .hash = h })) return null;
        return @enumFromInt(@as(u32, @intCast(self.entries.items.len)));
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
}
