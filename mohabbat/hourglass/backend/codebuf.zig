//! Concrete relocation-free machine code emission buffer (`CodeBuf`).
//! Zero `std.Io.Writer` vtable indirection.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");

pub const CodeBuf = struct {
    bytes: arena_mod.PalVec(u8) = .{},

    pub fn deinit(self: *CodeBuf, arena: *arena_mod.PalArena) void {
        self.bytes.deinit(arena);
    }

    pub inline fn len(self: *const CodeBuf) u32 {
        return @intCast(self.bytes.items.len);
    }

    pub inline fn emitU8(self: *CodeBuf, arena: *arena_mod.PalArena, b: u8) bool {
        return self.bytes.append(arena, b);
    }

    pub inline fn emitSlice(self: *CodeBuf, arena: *arena_mod.PalArena, slice: []const u8) bool {
        return self.bytes.appendSlice(arena, slice);
    }

    pub inline fn emitU32(self: *CodeBuf, arena: *arena_mod.PalArena, v: u32) bool {
        var tmp: [4]u8 = undefined;
        std.mem.writeInt(u32, &tmp, v, .little);
        return self.bytes.appendSlice(arena, &tmp);
    }

    pub inline fn emitU64(self: *CodeBuf, arena: *arena_mod.PalArena, v: u64) bool {
        var tmp: [8]u8 = undefined;
        std.mem.writeInt(u64, &tmp, v, .little);
        return self.bytes.appendSlice(arena, &tmp);
    }

    pub inline fn patchU32(self: *CodeBuf, offset: u32, v: u32) void {
        std.mem.writeInt(u32, self.bytes.items[offset..][0..4], v, .little);
    }
};
