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
    readonly: bool = false,
};

pub const FuncEntry = struct {
    name: []u8,
    body: []u8,
};

pub const ArrayElem = struct {
    key: []u8,
    val: []u8,
};

pub const ArrayEntry = struct {
    name: []u8,
    assoc: bool = false,
    elems: arena_mod.PalVec(ArrayElem) = .{},

    pub fn deinit(self: *ArrayEntry, arena: *arena_mod.PalArena) void {
        arena.freeSlice(self.name);
        for (self.elems.items) |e| {
            arena.freeSlice(e.key);
            arena.freeSlice(e.val);
        }
        self.elems.deinit(arena);
    }
};

pub const ShellEnv = struct {
    vars: arena_mod.PalVec(VarEntry) = .{},
    arrays: arena_mod.PalVec(ArrayEntry) = .{},
    funcs: arena_mod.PalVec(FuncEntry) = .{},
    aliases: arena_mod.PalVec(FuncEntry) = .{},
    pos_args: arena_mod.PalVec([]u8) = .{},
    arg0: []u8 = &.{},
    cwd: []u8 = &.{},
    trap_exit: []u8 = &.{},
    trap_err: []u8 = &.{},
    last_status: i32 = 0,
    errexit: bool = false,
    nounset: bool = false,
    pipefail: bool = false,
    nullglob: bool = false,
    dotglob: bool = false,
    extglob: bool = false,
    globstar: bool = false,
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
        for (self.arrays.items) |*a| a.deinit(arena);
        self.arrays.deinit(arena);
        for (self.funcs.items) |f| {
            arena.freeSlice(f.name);
            arena.freeSlice(f.body);
        }
        self.funcs.deinit(arena);
        for (self.aliases.items) |al| {
            arena.freeSlice(al.name);
            arena.freeSlice(al.body);
        }
        self.aliases.deinit(arena);
        for (self.pos_args.items) |a| arena.freeSlice(a);
        self.pos_args.deinit(arena);
        arena.freeSlice(self.arg0);
        arena.freeSlice(self.cwd);
        arena.freeSlice(self.trap_exit);
        arena.freeSlice(self.trap_err);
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
                if (v.readonly) return false;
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

    pub fn setReadonly(self: *ShellEnv, arena: *arena_mod.PalArena, name: []const u8) bool {
        for (self.vars.items) |*v| {
            if (std.mem.eql(u8, v.name, name)) {
                v.readonly = true;
                return true;
            }
        }
        if (!self.setVar(arena, name, "", false)) return false;
        for (self.vars.items) |*v| {
            if (std.mem.eql(u8, v.name, name)) {
                v.readonly = true;
                return true;
            }
        }
        return false;
    }

    pub fn isReadonly(self: *const ShellEnv, name: []const u8) bool {
        for (self.vars.items) |v| {
            if (std.mem.eql(u8, v.name, name)) return v.readonly;
        }
        return false;
    }

    pub fn getArray(self: *const ShellEnv, name: []const u8) ?*const ArrayEntry {
        for (self.arrays.items) |*a| {
            if (std.mem.eql(u8, a.name, name)) return a;
        }
        return null;
    }

    fn getOrCreateArray(self: *ShellEnv, arena: *arena_mod.PalArena, name: []const u8, assoc: bool) ?*ArrayEntry {
        for (self.arrays.items) |*a| {
            if (std.mem.eql(u8, a.name, name)) {
                if (assoc) a.assoc = true;
                return a;
            }
        }
        const nn = dupBytes(arena, name) orelse return null;
        if (!self.arrays.append(arena, .{ .name = nn, .assoc = assoc })) {
            arena.freeSlice(nn);
            return null;
        }
        return &self.arrays.items[self.arrays.items.len - 1];
    }

    pub fn declareArray(self: *ShellEnv, arena: *arena_mod.PalArena, name: []const u8, assoc: bool) bool {
        return self.getOrCreateArray(arena, name, assoc) != null;
    }

    pub fn setArrayElem(self: *ShellEnv, arena: *arena_mod.PalArena, name: []const u8, key: []const u8, val: []const u8) bool {
        const arr = self.getOrCreateArray(arena, name, false) orelse return false;
        for (arr.elems.items) |*e| {
            if (std.mem.eql(u8, e.key, key)) {
                const nv = dupBytes(arena, val) orelse return false;
                arena.freeSlice(e.val);
                e.val = nv;
                return true;
            }
        }
        const nk = dupBytes(arena, key) orelse return false;
        const nv = dupBytes(arena, val) orelse {
            arena.freeSlice(nk);
            return false;
        };
        if (!arr.elems.append(arena, .{ .key = nk, .val = nv })) {
            arena.freeSlice(nk);
            arena.freeSlice(nv);
            return false;
        }
        return true;
    }

    pub fn appendArrayElem(self: *ShellEnv, arena: *arena_mod.PalArena, name: []const u8, val: []const u8) bool {
        const arr = self.getOrCreateArray(arena, name, false) orelse return false;
        var next_idx: i64 = 0;
        for (arr.elems.items) |e| {
            if (std.fmt.parseInt(i64, e.key, 10)) |idx| {
                if (idx >= next_idx) next_idx = idx + 1;
            } else |_| {}
        }
        var kbuf: [24]u8 = undefined;
        var ki: usize = kbuf.len;
        var mag: u64 = @intCast(@max(0, next_idx));
        if (mag == 0) {
            ki -= 1;
            kbuf[ki] = '0';
        } else {
            while (mag > 0) : (mag /= 10) {
                ki -= 1;
                kbuf[ki] = @intCast('0' + (mag % 10));
            }
        }
        return self.setArrayElem(arena, name, kbuf[ki..], val);
    }

    pub fn setArrayValues(self: *ShellEnv, arena: *arena_mod.PalArena, name: []const u8, vals: []const []const u8) bool {
        self.unsetArray(arena, name);
        const arr = self.getOrCreateArray(arena, name, false) orelse return false;
        _ = arr;
        for (vals, 0..) |v, idx| {
            var kbuf: [24]u8 = undefined;
            var ki: usize = kbuf.len;
            var mag: usize = idx;
            if (mag == 0) {
                ki -= 1;
                kbuf[ki] = '0';
            } else {
                while (mag > 0) : (mag /= 10) {
                    ki -= 1;
                    kbuf[ki] = @intCast('0' + (mag % 10));
                }
            }
            if (!self.setArrayElem(arena, name, kbuf[ki..], v)) return false;
        }
        return true;
    }

    pub fn getArrayElem(self: *const ShellEnv, name: []const u8, key: []const u8) ?[]const u8 {
        const arr = self.getArray(name) orelse return null;
        for (arr.elems.items) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.val;
        }
        return null;
    }

    pub fn unsetArray(self: *ShellEnv, arena: *arena_mod.PalArena, name: []const u8) void {
        for (self.arrays.items, 0..) |*a, i| {
            if (std.mem.eql(u8, a.name, name)) {
                a.deinit(arena);
                const last = self.arrays.items.len - 1;
                self.arrays.items[i] = self.arrays.items[last];
                self.arrays.items.len = last;
                return;
            }
        }
    }

    pub fn unsetArrayElem(self: *ShellEnv, arena: *arena_mod.PalArena, name: []const u8, key: []const u8) void {
        for (self.arrays.items) |*a| {
            if (std.mem.eql(u8, a.name, name)) {
                for (a.elems.items, 0..) |e, ei| {
                    if (std.mem.eql(u8, e.key, key)) {
                        arena.freeSlice(e.key);
                        arena.freeSlice(e.val);
                        const last = a.elems.items.len - 1;
                        a.elems.items[ei] = a.elems.items[last];
                        a.elems.items.len = last;
                        return;
                    }
                }
                return;
            }
        }
    }

    pub fn setTrapExit(self: *ShellEnv, arena: *arena_mod.PalArena, cmd: []const u8) bool {
        const nc = dupBytes(arena, cmd) orelse return false;
        arena.freeSlice(self.trap_exit);
        self.trap_exit = nc;
        return true;
    }

    pub fn setTrapErr(self: *ShellEnv, arena: *arena_mod.PalArena, cmd: []const u8) bool {
        const nc = dupBytes(arena, cmd) orelse return false;
        arena.freeSlice(self.trap_err);
        self.trap_err = nc;
        return true;
    }

    pub fn setAlias(self: *ShellEnv, arena: *arena_mod.PalArena, name: []const u8, val: []const u8) bool {
        for (self.aliases.items) |*al| {
            if (std.mem.eql(u8, al.name, name)) {
                const nb = dupBytes(arena, val) orelse return false;
                arena.freeSlice(al.body);
                al.body = nb;
                return true;
            }
        }
        const nn = dupBytes(arena, name) orelse return false;
        const nb = dupBytes(arena, val) orelse {
            arena.freeSlice(nn);
            return false;
        };
        if (!self.aliases.append(arena, .{ .name = nn, .body = nb })) {
            arena.freeSlice(nn);
            arena.freeSlice(nb);
            return false;
        }
        return true;
    }

    pub fn getAlias(self: *const ShellEnv, name: []const u8) ?[]const u8 {
        for (self.aliases.items) |al| {
            if (std.mem.eql(u8, al.name, name)) return al.body;
        }
        return null;
    }

    pub fn unsetAlias(self: *ShellEnv, arena: *arena_mod.PalArena, name: []const u8) void {
        for (self.aliases.items, 0..) |al, i| {
            if (std.mem.eql(u8, al.name, name)) {
                arena.freeSlice(al.name);
                arena.freeSlice(al.body);
                const last = self.aliases.items.len - 1;
                self.aliases.items[i] = self.aliases.items[last];
                self.aliases.items.len = last;
                return;
            }
        }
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
            .pipefail = self.pipefail,
            .nullglob = self.nullglob,
            .dotglob = self.dotglob,
            .extglob = self.extglob,
            .globstar = self.globstar,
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
            if (v.readonly) _ = child.setReadonly(arena, v.name);
        }
        for (self.arrays.items) |a| {
            if (!child.declareArray(arena, a.name, a.assoc)) {
                child.deinit(arena);
                return null;
            }
            for (a.elems.items) |e| {
                if (!child.setArrayElem(arena, a.name, e.key, e.val)) {
                    child.deinit(arena);
                    return null;
                }
            }
        }
        for (self.aliases.items) |al| {
            if (!child.setAlias(arena, al.name, al.body)) {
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
