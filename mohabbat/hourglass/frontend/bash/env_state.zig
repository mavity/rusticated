//! Arena-backed shell environment state (`ShellEnv`) for the Hourglass Bash Frontend.
//! Holds variables, exports, positional parameters, `$?`, `cwd`, `IFS`, and
//! shell functions with copy-on-subshell cloning (`cloneForSubshell`).
//! Zero relocations; concrete `*PalArena`.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");

pub const VarEntry = struct {
    name: []u8,
    val: []u8,
    exported: bool = false,
};

pub const FuncEntry = struct {
    name: []u8,
    body: []u8,
};

pub const ShellEnv = struct {
    vars: arena_mod.PalVec(VarEntry) = .{},
    funcs: arena_mod.PalVec(FuncEntry) = .{},
    pos_args: arena_mod.PalVec([]u8) = .{},
    arg0: []u8 = &.{},
    cwd: []u8 = &.{},
    last_status: i32 = 0,
    errexit: bool = false,
    nounset: bool = false,
    exited: bool = false,
    exit_code: i32 = 0,
    returning: bool = false,

    pub fn init(arena: *arena_mod.PalArena, cwd: []const u8) ?ShellEnv {
        var env: ShellEnv = .{};
        env.cwd = dupBytes(arena, if (cwd.len > 0) cwd else "/") orelse return null;
        env.arg0 = dupBytes(arena, "sh") orelse return null;
        if (!env.setVar(arena, "IFS", " \t\n", false)) return null;
        if (!env.setVar(arena, "PWD", env.cwd, true)) return null;
        return env;
    }

    pub fn deinit(self: *ShellEnv, arena: *arena_mod.PalArena) void {
        for (self.vars.items) |v| {
            arena.freeSlice(v.name);
            arena.freeSlice(v.val);
        }
        self.vars.deinit(arena);
        for (self.funcs.items) |f| {
            arena.freeSlice(f.name);
            arena.freeSlice(f.body);
        }
        self.funcs.deinit(arena);
        for (self.pos_args.items) |a| arena.freeSlice(a);
        self.pos_args.deinit(arena);
        arena.freeSlice(self.arg0);
        arena.freeSlice(self.cwd);
        self.* = .{};
    }

    pub fn dupBytes(arena: *arena_mod.PalArena, s: []const u8) ?[]u8 {
        if (s.len == 0) return &.{};
        const out = arena.allocSlice(u8, s.len) orelse return null;
        @memcpy(out, s);
        return out;
    }

    pub fn getVar(self: *const ShellEnv, name: []const u8) ?[]const u8 {
        for (self.vars.items) |v| {
            if (std.mem.eql(u8, v.name, name)) return v.val;
        }
        return null;
    }

    pub fn setVar(self: *ShellEnv, arena: *arena_mod.PalArena, name: []const u8, val: []const u8, export_flag: bool) bool {
        for (self.vars.items) |*v| {
            if (std.mem.eql(u8, v.name, name)) {
                const nv = dupBytes(arena, val) orelse return false;
                arena.freeSlice(v.val);
                v.val = nv;
                if (export_flag) v.exported = true;
                return true;
            }
        }
        const nn = dupBytes(arena, name) orelse return false;
        const nv = dupBytes(arena, val) orelse {
            arena.freeSlice(nn);
            return false;
        };
        if (!self.vars.append(arena, .{ .name = nn, .val = nv, .exported = export_flag })) {
            arena.freeSlice(nn);
            arena.freeSlice(nv);
            return false;
        }
        return true;
    }

    pub fn unsetVar(self: *ShellEnv, arena: *arena_mod.PalArena, name: []const u8) void {
        for (self.vars.items, 0..) |v, i| {
            if (std.mem.eql(u8, v.name, name)) {
                arena.freeSlice(v.name);
                arena.freeSlice(v.val);
                const last = self.vars.items.len - 1;
                self.vars.items[i] = self.vars.items[last];
                self.vars.items.len = last;
                return;
            }
        }
    }

    pub fn setFunc(self: *ShellEnv, arena: *arena_mod.PalArena, name: []const u8, body: []const u8) bool {
        for (self.funcs.items) |*f| {
            if (std.mem.eql(u8, f.name, name)) {
                const nb = dupBytes(arena, body) orelse return false;
                arena.freeSlice(f.body);
                f.body = nb;
                return true;
            }
        }
        const nn = dupBytes(arena, name) orelse return false;
        const nb = dupBytes(arena, body) orelse {
            arena.freeSlice(nn);
            return false;
        };
        if (!self.funcs.append(arena, .{ .name = nn, .body = nb })) {
            arena.freeSlice(nn);
            arena.freeSlice(nb);
            return false;
        }
        return true;
    }

    pub fn getFunc(self: *const ShellEnv, name: []const u8) ?[]const u8 {
        for (self.funcs.items) |f| {
            if (std.mem.eql(u8, f.name, name)) return f.body;
        }
        return null;
    }

    pub fn setPosArgs(self: *ShellEnv, arena: *arena_mod.PalArena, args: []const []const u8) bool {
        for (self.pos_args.items) |a| arena.freeSlice(a);
        self.pos_args.items.len = 0;
        for (args) |a| {
            const copy = dupBytes(arena, a) orelse return false;
            if (!self.pos_args.append(arena, copy)) {
                arena.freeSlice(copy);
                return false;
            }
        }
        return true;
    }

    /// Deep-clones the shell state for `( ... )`, `$(...)`, and `&` subshells
    /// so mutations inside a subshell never leak into the parent shell.
    pub fn cloneForSubshell(self: *const ShellEnv, arena: *arena_mod.PalArena) ?ShellEnv {
        var child: ShellEnv = .{
            .last_status = self.last_status,
            .errexit = self.errexit,
            .nounset = self.nounset,
        };
        child.cwd = dupBytes(arena, self.cwd) orelse return null;
        child.arg0 = dupBytes(arena, self.arg0) orelse {
            child.deinit(arena);
            return null;
        };
        for (self.vars.items) |v| {
            if (!child.setVar(arena, v.name, v.val, v.exported)) {
                child.deinit(arena);
                return null;
            }
        }
        for (self.funcs.items) |f| {
            if (!child.setFunc(arena, f.name, f.body)) {
                child.deinit(arena);
                return null;
            }
        }
        for (self.pos_args.items) |a| {
            const ca = dupBytes(arena, a) orelse {
                child.deinit(arena);
                return null;
            };
            if (!child.pos_args.append(arena, ca)) {
                arena.freeSlice(ca);
                child.deinit(arena);
                return null;
            }
        }
        return child;
    }
};

test "ShellEnv isolates subshell variable mutations from parent" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var parent = ShellEnv.init(&arena, "/work").?;
    defer parent.deinit(&arena);
    try std.testing.expect(parent.setVar(&arena, "FOO", "outer", true));

    var sub = parent.cloneForSubshell(&arena).?;
    defer sub.deinit(&arena);
    try std.testing.expect(sub.setVar(&arena, "FOO", "inner", true));
    try std.testing.expectEqualStrings("inner", sub.getVar("FOO").?);
    try std.testing.expectEqualStrings("outer", parent.getVar("FOO").?);
}
