//! Zero-relocation POSIX/Bash word expansion (`expand.zig`):
//! - Single/double quote removal and backslash unescaping
//! - Parameter expansion (`$VAR`, `${VAR}`, `${VAR:-def}`, `${VAR:=def}`, `${VAR:+alt}`, `${#VAR}`, `$?`, `$#`, `$0..$9`)
//! - Arithmetic expansion (`$(( expr ))`)
//! - Command substitution (`$( ... )`) via callback
//! - Tilde expansion (`~`, `~/...`)

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const env_mod = @import("env_state.zig");

pub const CmdSubFn = *const fn (?*anyopaque, []const u8, *arena_mod.PalVec(u8)) bool;

pub const ExpandCtx = struct {
    arena: *arena_mod.PalArena,
    env: *env_mod.ShellEnv,
    cmdsub_ctx: ?*anyopaque = null,
    cmdsub_fn: ?CmdSubFn = null,
};

fn appendInt(arena: *arena_mod.PalArena, out: *arena_mod.PalVec(u8), v: i64) bool {
    var buf: [32]u8 = undefined;
    var i: usize = buf.len;
    var mag: u64 = @abs(v);
    if (mag == 0) {
        i -= 1;
        buf[i] = '0';
    } else {
        while (mag > 0) : (mag /= 10) {
            i -= 1;
            buf[i] = @intCast('0' + (mag % 10));
        }
    }
    if (v < 0) {
        i -= 1;
        buf[i] = '-';
    }
    return out.appendSlice(arena, buf[i..]);
}

const ArithParser = struct {
    src: []const u8,
    pos: usize = 0,
    env: *const env_mod.ShellEnv,

    fn skipWs(self: *ArithParser) void {
        while (self.pos < self.src.len and (self.src[self.pos] == ' ' or self.src[self.pos] == '\t' or self.src[self.pos] == '\n')) : (self.pos += 1) {}
    }

    fn parseExpr(self: *ArithParser) i64 {
        return self.parseCmp();
    }

    fn parseCmp(self: *ArithParser) i64 {
        var lhs = self.parseAddSub();
        while (true) {
            self.skipWs();
            if (self.pos + 1 < self.src.len and self.src[self.pos] == '=' and self.src[self.pos + 1] == '=') {
                self.pos += 2;
                lhs = if (lhs == self.parseAddSub()) 1 else 0;
            } else if (self.pos + 1 < self.src.len and self.src[self.pos] == '!' and self.src[self.pos + 1] == '=') {
                self.pos += 2;
                lhs = if (lhs != self.parseAddSub()) 1 else 0;
            } else if (self.pos + 1 < self.src.len and self.src[self.pos] == '<' and self.src[self.pos + 1] == '=') {
                self.pos += 2;
                lhs = if (lhs <= self.parseAddSub()) 1 else 0;
            } else if (self.pos + 1 < self.src.len and self.src[self.pos] == '>' and self.src[self.pos + 1] == '=') {
                self.pos += 2;
                lhs = if (lhs >= self.parseAddSub()) 1 else 0;
            } else if (self.pos < self.src.len and self.src[self.pos] == '<') {
                self.pos += 1;
                lhs = if (lhs < self.parseAddSub()) 1 else 0;
            } else if (self.pos < self.src.len and self.src[self.pos] == '>') {
                self.pos += 1;
                lhs = if (lhs > self.parseAddSub()) 1 else 0;
            } else break;
        }
        return lhs;
    }

    fn parseAddSub(self: *ArithParser) i64 {
        var lhs = self.parseMulDiv();
        while (true) {
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == '+') {
                self.pos += 1;
                lhs +%= self.parseMulDiv();
            } else if (self.pos < self.src.len and self.src[self.pos] == '-') {
                self.pos += 1;
                lhs -%= self.parseMulDiv();
            } else break;
        }
        return lhs;
    }

    fn parseMulDiv(self: *ArithParser) i64 {
        var lhs = self.parseUnary();
        while (true) {
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == '*') {
                self.pos += 1;
                lhs *%= self.parseUnary();
            } else if (self.pos < self.src.len and self.src[self.pos] == '/') {
                self.pos += 1;
                const rhs = self.parseUnary();
                lhs = if (rhs != 0) @divTrunc(lhs, rhs) else 0;
            } else if (self.pos < self.src.len and self.src[self.pos] == '%') {
                self.pos += 1;
                const rhs = self.parseUnary();
                lhs = if (rhs != 0) @rem(lhs, rhs) else 0;
            } else break;
        }
        return lhs;
    }

    fn parseUnary(self: *ArithParser) i64 {
        self.skipWs();
        if (self.pos < self.src.len and self.src[self.pos] == '-') {
            self.pos += 1;
            return -%self.parseUnary();
        }
        if (self.pos < self.src.len and self.src[self.pos] == '+') {
            self.pos += 1;
            return self.parseUnary();
        }
        if (self.pos < self.src.len and self.src[self.pos] == '!') {
            self.pos += 1;
            return if (self.parseUnary() == 0) 1 else 0;
        }
        return self.parseAtom();
    }

    fn parseAtom(self: *ArithParser) i64 {
        self.skipWs();
        if (self.pos >= self.src.len) return 0;
        if (self.src[self.pos] == '(') {
            self.pos += 1;
            const v = self.parseExpr();
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == ')') self.pos += 1;
            return v;
        }
        if (self.src[self.pos] == '$') self.pos += 1;
        if (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') {
            const start = self.pos;
            while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') : (self.pos += 1) {}
            return std.fmt.parseInt(i64, self.src[start..self.pos], 10) catch 0;
        }
        if (self.pos < self.src.len and ((self.src[self.pos] >= 'a' and self.src[self.pos] <= 'z') or (self.src[self.pos] >= 'A' and self.src[self.pos] <= 'Z') or self.src[self.pos] == '_')) {
            const start = self.pos;
            while (self.pos < self.src.len and ((self.src[self.pos] >= 'a' and self.src[self.pos] <= 'z') or (self.src[self.pos] >= 'A' and self.src[self.pos] <= 'Z') or (self.src[self.pos] >= '0' and self.src[self.pos] <= '9') or self.src[self.pos] == '_')) : (self.pos += 1) {}
            const name = self.src[start..self.pos];
            const val_s = self.env.getVar(name) orelse return 0;
            return std.fmt.parseInt(i64, std.mem.trim(u8, val_s, " \t\n"), 10) catch 0;
        }
        return 0;
    }
};

pub fn evalArith(env: *const env_mod.ShellEnv, expr: []const u8) i64 {
    var ap: ArithParser = .{ .src = expr, .env = env };
    return ap.parseExpr();
}

fn expandSpecialOrVar(ctx: *ExpandCtx, name: []const u8, out: *arena_mod.PalVec(u8)) bool {
    if (std.mem.eql(u8, name, "?")) return appendInt(ctx.arena, out, ctx.env.last_status);
    if (std.mem.eql(u8, name, "#")) return appendInt(ctx.arena, out, @intCast(ctx.env.pos_args.items.len));
    if (std.mem.eql(u8, name, "0")) return out.appendSlice(ctx.arena, ctx.env.arg0);
    if (name.len == 1 and name[0] >= '1' and name[0] <= '9') {
        const idx: usize = name[0] - '1';
        if (idx < ctx.env.pos_args.items.len) return out.appendSlice(ctx.arena, ctx.env.pos_args.items[idx]);
        return true;
    }
    if (std.mem.eql(u8, name, "*") or std.mem.eql(u8, name, "@")) {
        for (ctx.env.pos_args.items, 0..) |arg, idx| {
            if (idx > 0 and !out.append(ctx.arena, ' ')) return false;
            if (!out.appendSlice(ctx.arena, arg)) return false;
        }
        return true;
    }
    if (ctx.env.getVar(name)) |v| return out.appendSlice(ctx.arena, v);
    return true;
}

fn expandDollar(ctx: *ExpandCtx, word: []const u8, pos: *usize, out: *arena_mod.PalVec(u8)) bool {
    pos.* += 1; // skip '$'
    if (pos.* >= word.len) return out.append(ctx.arena, '$');

    const c = word[pos.*];
    // Arithmetic `$(( ... ))` or command substitution `$( ... )`
    if (c == '(') {
        if (pos.* + 1 < word.len and word[pos.* + 1] == '(') {
            pos.* += 2;
            const start = pos.*;
            var depth: u32 = 1;
            while (pos.* < word.len and depth > 0) {
                if (word[pos.*] == '(') depth += 1 else if (word[pos.*] == ')') {
                    if (depth == 1 and pos.* + 1 < word.len and word[pos.* + 1] == ')') {
                        const inner = word[start..pos.*];
                        pos.* += 2;
                        return appendInt(ctx.arena, out, evalArith(ctx.env, inner));
                    }
                    depth -= 1;
                }
                pos.* += 1;
            }
            return true;
        }
        pos.* += 1;
        const start = pos.*;
        var depth: u32 = 1;
        while (pos.* < word.len and depth > 0) : (pos.* += 1) {
            if (word[pos.*] == '(') depth += 1 else if (word[pos.*] == ')') depth -= 1;
        }
        const inner = if (pos.* > start) word[start .. pos.* - 1] else "";
        if (ctx.cmdsub_fn) |cb| {
            var tmp: arena_mod.PalVec(u8) = .{};
            defer tmp.deinit(ctx.arena);
            if (!cb(ctx.cmdsub_ctx, inner, &tmp)) return false;
            var s = tmp.items;
            while (s.len > 0 and s[s.len - 1] == '\n') s = s[0 .. s.len - 1];
            return out.appendSlice(ctx.arena, s);
        }
        return true;
    }

    // Braced `${...}`
    if (c == '{') {
        pos.* += 1;
        const start = pos.*;
        var depth: u32 = 1;
        while (pos.* < word.len and depth > 0) : (pos.* += 1) {
            if (word[pos.*] == '{') depth += 1 else if (word[pos.*] == '}') depth -= 1;
        }
        const inner = if (pos.* > start) word[start .. pos.* - 1] else "";
        if (inner.len > 1 and inner[0] == '#') {
            const val = ctx.env.getVar(inner[1..]) orelse "";
            return appendInt(ctx.arena, out, @intCast(val.len));
        }
        if (std.mem.indexOf(u8, inner, ":-")) |sep| {
            const name = inner[0..sep];
            const def = inner[sep + 2 ..];
            if (ctx.env.getVar(name)) |v| {
                if (v.len > 0) return out.appendSlice(ctx.arena, v);
            }
            return expandWordInto(ctx, def, out);
        }
        if (std.mem.indexOf(u8, inner, ":=")) |sep| {
            const name = inner[0..sep];
            const def = inner[sep + 2 ..];
            if (ctx.env.getVar(name)) |v| {
                if (v.len > 0) return out.appendSlice(ctx.arena, v);
            }
            var val_buf: arena_mod.PalVec(u8) = .{};
            defer val_buf.deinit(ctx.arena);
            if (!expandWordInto(ctx, def, &val_buf)) return false;
            if (!ctx.env.setVar(ctx.arena, name, val_buf.items, false)) return false;
            return out.appendSlice(ctx.arena, val_buf.items);
        }
        if (std.mem.indexOf(u8, inner, ":+")) |sep| {
            const name = inner[0..sep];
            const alt = inner[sep + 2 ..];
            if (ctx.env.getVar(name)) |v| {
                if (v.len > 0) return expandWordInto(ctx, alt, out);
            }
            return true;
        }
        return expandSpecialOrVar(ctx, inner, out);
    }

    // Special 1-char parameters `$?`, `$#`, `$0..$9`, `$*`, `$@`
    if (c == '?' or c == '#' or c == '*' or c == '@' or (c >= '0' and c <= '9')) {
        pos.* += 1;
        return expandSpecialOrVar(ctx, word[pos.* - 1 .. pos.*], out);
    }

    // Bare `$NAME`
    if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_') {
        const start = pos.*;
        while (pos.* < word.len and ((word[pos.*] >= 'a' and word[pos.*] <= 'z') or (word[pos.*] >= 'A' and word[pos.*] <= 'Z') or (word[pos.*] >= '0' and word[pos.*] <= '9') or word[pos.*] == '_')) : (pos.* += 1) {}
        return expandSpecialOrVar(ctx, word[start..pos.*], out);
    }

    return out.append(ctx.arena, '$');
}

pub fn expandWordInto(ctx: *ExpandCtx, word: []const u8, out: *arena_mod.PalVec(u8)) bool {
    var i: usize = 0;

    // Leading tilde expansion (`~` or `~/...`)
    if (word.len > 0 and word[0] == '~' and (word.len == 1 or word[1] == '/')) {
        if (ctx.env.getVar("HOME")) |home| {
            if (!out.appendSlice(ctx.arena, home)) return false;
            i = 1;
        }
    }

    while (i < word.len) {
        const c = word[i];
        if (c == '\'') {
            i += 1;
            while (i < word.len and word[i] != '\'') : (i += 1) {
                if (!out.append(ctx.arena, word[i])) return false;
            }
            if (i < word.len) i += 1;
            continue;
        }
        if (c == '"') {
            i += 1;
            while (i < word.len and word[i] != '"') {
                if (word[i] == '\\' and i + 1 < word.len) {
                    const nxt = word[i + 1];
                    if (nxt == '"' or nxt == '\\' or nxt == '$' or nxt == '`') {
                        if (!out.append(ctx.arena, nxt)) return false;
                        i += 2;
                        continue;
                    }
                }
                if (word[i] == '$') {
                    if (!expandDollar(ctx, word, &i, out)) return false;
                    continue;
                }
                if (!out.append(ctx.arena, word[i])) return false;
                i += 1;
            }
            if (i < word.len) i += 1;
            continue;
        }
        if (c == '\\' and i + 1 < word.len) {
            if (!out.append(ctx.arena, word[i + 1])) return false;
            i += 2;
            continue;
        }
        if (c == '$') {
            if (!expandDollar(ctx, word, &i, out)) return false;
            continue;
        }
        if (!out.append(ctx.arena, c)) return false;
        i += 1;
    }
    return true;
}

pub fn expandWord(ctx: *ExpandCtx, word: []const u8) ?[]u8 {
    var buf: arena_mod.PalVec(u8) = .{};
    if (!expandWordInto(ctx, word, &buf)) {
        buf.deinit(ctx.arena);
        return null;
    }
    return buf.items;
}

test "Bash Expand handles parameter defaults, length, arithmetic, quotes, and tilde" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var env = env_mod.ShellEnv.init(&arena, "/").?;
    defer env.deinit(&arena);
    try std.testing.expect(env.setVar(&arena, "NAME", "kabibi", false));
    try std.testing.expect(env.setVar(&arena, "HOME", "/home/u", true));
    try std.testing.expect(env.setVar(&arena, "X", "6", false));

    var ctx: ExpandCtx = .{ .arena = &arena, .env = &env };

    const s1 = expandWord(&ctx, "\"hello $NAME (${#NAME}) $((X * 7))\"").?;
    defer arena.freeSlice(s1);
    try std.testing.expectEqualStrings("hello kabibi (6) 42", s1);

    const s2 = expandWord(&ctx, "${MISSING:-fallback}").?;
    defer arena.freeSlice(s2);
    try std.testing.expectEqualStrings("fallback", s2);

    const s3 = expandWord(&ctx, "~/src").?;
    defer arena.freeSlice(s3);
    try std.testing.expectEqualStrings("/home/u/src", s3);

    const s4 = expandWord(&ctx, "'$NAME literal'").?;
    defer arena.freeSlice(s4);
    try std.testing.expectEqualStrings("$NAME literal", s4);
}
