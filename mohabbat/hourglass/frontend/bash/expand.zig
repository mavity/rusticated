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
    arena: ?*arena_mod.PalArena = null,
    env_mut: ?*env_mod.ShellEnv = null,

    fn skipWs(self: *ArithParser) void {
        while (self.pos < self.src.len and (self.src[self.pos] == ' ' or self.src[self.pos] == '\t' or self.src[self.pos] == '\n')) : (self.pos += 1) {}
    }

    fn setIntVar(self: *ArithParser, name: []const u8, v: i64) void {
        const a = self.arena orelse return;
        const em = self.env_mut orelse return;
        var buf: arena_mod.PalVec(u8) = .{};
        defer buf.deinit(a);
        if (appendInt(a, &buf, v)) {
            _ = em.setVar(a, name, buf.items, false);
        }
    }

    fn getIntVar(self: *const ArithParser, name: []const u8) i64 {
        const val_s = self.env.getVar(name) orelse return 0;
        return std.fmt.parseInt(i64, std.mem.trim(u8, val_s, " \t\n"), 10) catch 0;
    }

    fn isIdentStart(c: u8) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
    }

    fn isIdentChar(c: u8) bool {
        return isIdentStart(c) or (c >= '0' and c <= '9');
    }

    fn parseExpr(self: *ArithParser) i64 {
        return self.parseAssign();
    }

    fn parseAssign(self: *ArithParser) i64 {
        self.skipWs();
        const saved = self.pos;
        if (self.pos < self.src.len and isIdentStart(self.src[self.pos])) {
            const start = self.pos;
            while (self.pos < self.src.len and isIdentChar(self.src[self.pos])) : (self.pos += 1) {}
            const name = self.src[start..self.pos];
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == '=' and (self.pos + 1 >= self.src.len or self.src[self.pos + 1] != '=')) {
                self.pos += 1;
                const v = self.parseAssign();
                self.setIntVar(name, v);
                return v;
            }
            if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '=' and
                (self.src[self.pos] == '+' or self.src[self.pos] == '-' or self.src[self.pos] == '*' or self.src[self.pos] == '/' or self.src[self.pos] == '%'))
            {
                const op = self.src[self.pos];
                self.pos += 2;
                const rhs = self.parseAssign();
                const cur = self.getIntVar(name);
                const nv: i64 = switch (op) {
                    '+' => cur +% rhs,
                    '-' => cur -% rhs,
                    '*' => cur *% rhs,
                    '/' => if (rhs != 0) @divTrunc(cur, rhs) else 0,
                    '%' => if (rhs != 0) @rem(cur, rhs) else 0,
                    else => cur,
                };
                self.setIntVar(name, nv);
                return nv;
            }
            self.pos = saved;
        }
        return self.parseTernary();
    }

    fn parseTernary(self: *ArithParser) i64 {
        const cond = self.parseLogOr();
        self.skipWs();
        if (self.pos < self.src.len and self.src[self.pos] == '?') {
            self.pos += 1;
            const then_v = self.parseExpr();
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == ':') self.pos += 1;
            const else_v = self.parseTernary();
            return if (cond != 0) then_v else else_v;
        }
        return cond;
    }

    fn parseLogOr(self: *ArithParser) i64 {
        var lhs = self.parseLogAnd();
        while (true) {
            self.skipWs();
            if (self.pos + 1 < self.src.len and self.src[self.pos] == '|' and self.src[self.pos + 1] == '|') {
                self.pos += 2;
                const rhs = self.parseLogAnd();
                lhs = if (lhs != 0 or rhs != 0) 1 else 0;
            } else break;
        }
        return lhs;
    }

    fn parseLogAnd(self: *ArithParser) i64 {
        var lhs = self.parseBitOr();
        while (true) {
            self.skipWs();
            if (self.pos + 1 < self.src.len and self.src[self.pos] == '&' and self.src[self.pos + 1] == '&') {
                self.pos += 2;
                const rhs = self.parseBitOr();
                lhs = if (lhs != 0 and rhs != 0) 1 else 0;
            } else break;
        }
        return lhs;
    }

    fn parseBitOr(self: *ArithParser) i64 {
        var lhs = self.parseBitXor();
        while (true) {
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == '|' and (self.pos + 1 >= self.src.len or self.src[self.pos + 1] != '|')) {
                self.pos += 1;
                lhs |= self.parseBitXor();
            } else break;
        }
        return lhs;
    }

    fn parseBitXor(self: *ArithParser) i64 {
        var lhs = self.parseBitAnd();
        while (true) {
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == '^') {
                self.pos += 1;
                lhs ^= self.parseBitAnd();
            } else break;
        }
        return lhs;
    }

    fn parseBitAnd(self: *ArithParser) i64 {
        var lhs = self.parseCmp();
        while (true) {
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == '&' and (self.pos + 1 >= self.src.len or self.src[self.pos + 1] != '&')) {
                self.pos += 1;
                lhs &= self.parseCmp();
            } else break;
        }
        return lhs;
    }

    fn parseCmp(self: *ArithParser) i64 {
        var lhs = self.parseShift();
        while (true) {
            self.skipWs();
            if (self.pos + 1 < self.src.len and self.src[self.pos] == '=' and self.src[self.pos + 1] == '=') {
                self.pos += 2;
                lhs = if (lhs == self.parseShift()) 1 else 0;
            } else if (self.pos + 1 < self.src.len and self.src[self.pos] == '!' and self.src[self.pos + 1] == '=') {
                self.pos += 2;
                lhs = if (lhs != self.parseShift()) 1 else 0;
            } else if (self.pos + 1 < self.src.len and self.src[self.pos] == '<' and self.src[self.pos + 1] == '=') {
                self.pos += 2;
                lhs = if (lhs <= self.parseShift()) 1 else 0;
            } else if (self.pos + 1 < self.src.len and self.src[self.pos] == '>' and self.src[self.pos + 1] == '=') {
                self.pos += 2;
                lhs = if (lhs >= self.parseShift()) 1 else 0;
            } else if (self.pos < self.src.len and self.src[self.pos] == '<' and (self.pos + 1 >= self.src.len or self.src[self.pos + 1] != '<')) {
                self.pos += 1;
                lhs = if (lhs < self.parseShift()) 1 else 0;
            } else if (self.pos < self.src.len and self.src[self.pos] == '>' and (self.pos + 1 >= self.src.len or self.src[self.pos + 1] != '>')) {
                self.pos += 1;
                lhs = if (lhs > self.parseShift()) 1 else 0;
            } else break;
        }
        return lhs;
    }

    fn parseShift(self: *ArithParser) i64 {
        var lhs = self.parseAddSub();
        while (true) {
            self.skipWs();
            if (self.pos + 1 < self.src.len and self.src[self.pos] == '<' and self.src[self.pos + 1] == '<') {
                self.pos += 2;
                const sh: u6 = @truncate(@as(u64, @bitCast(self.parseAddSub())));
                lhs = lhs << sh;
            } else if (self.pos + 1 < self.src.len and self.src[self.pos] == '>' and self.src[self.pos + 1] == '>') {
                self.pos += 2;
                const sh: u6 = @truncate(@as(u64, @bitCast(self.parseAddSub())));
                lhs = lhs >> sh;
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
        var lhs = self.parsePow();
        while (true) {
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == '*' and (self.pos + 1 >= self.src.len or self.src[self.pos + 1] != '*')) {
                self.pos += 1;
                lhs *%= self.parsePow();
            } else if (self.pos < self.src.len and self.src[self.pos] == '/') {
                self.pos += 1;
                const rhs = self.parsePow();
                lhs = if (rhs != 0) @divTrunc(lhs, rhs) else 0;
            } else if (self.pos < self.src.len and self.src[self.pos] == '%') {
                self.pos += 1;
                const rhs = self.parsePow();
                lhs = if (rhs != 0) @rem(lhs, rhs) else 0;
            } else break;
        }
        return lhs;
    }

    fn parsePow(self: *ArithParser) i64 {
        const base = self.parseUnary();
        self.skipWs();
        if (self.pos + 1 < self.src.len and self.src[self.pos] == '*' and self.src[self.pos + 1] == '*') {
            self.pos += 2;
            const exp = self.parsePow();
            if (exp < 0) return 0;
            var res: i64 = 1;
            var b: i64 = base;
            var e: u64 = @intCast(exp);
            while (e > 0) : (e >>= 1) {
                if ((e & 1) != 0) res *%= b;
                b *%= b;
            }
            return res;
        }
        return base;
    }

    fn parseUnary(self: *ArithParser) i64 {
        self.skipWs();
        if (self.pos + 1 < self.src.len and self.src[self.pos] == '+' and self.src[self.pos + 1] == '+') {
            self.pos += 2;
            self.skipWs();
            if (self.pos < self.src.len and isIdentStart(self.src[self.pos])) {
                const start = self.pos;
                while (self.pos < self.src.len and isIdentChar(self.src[self.pos])) : (self.pos += 1) {}
                const name = self.src[start..self.pos];
                const nv = self.getIntVar(name) +% 1;
                self.setIntVar(name, nv);
                return nv;
            }
        }
        if (self.pos + 1 < self.src.len and self.src[self.pos] == '-' and self.src[self.pos + 1] == '-') {
            self.pos += 2;
            self.skipWs();
            if (self.pos < self.src.len and isIdentStart(self.src[self.pos])) {
                const start = self.pos;
                while (self.pos < self.src.len and isIdentChar(self.src[self.pos])) : (self.pos += 1) {}
                const name = self.src[start..self.pos];
                const nv = self.getIntVar(name) -% 1;
                self.setIntVar(name, nv);
                return nv;
            }
        }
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
        if (self.pos < self.src.len and self.src[self.pos] == '~') {
            self.pos += 1;
            return ~self.parseUnary();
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
            if (self.src[self.pos] == '0' and self.pos + 1 < self.src.len and (self.src[self.pos + 1] == 'x' or self.src[self.pos + 1] == 'X')) {
                self.pos += 2;
                const hstart = self.pos;
                while (self.pos < self.src.len and ((self.src[self.pos] >= '0' and self.src[self.pos] <= '9') or (self.src[self.pos] >= 'a' and self.src[self.pos] <= 'f') or (self.src[self.pos] >= 'A' and self.src[self.pos] <= 'F'))) : (self.pos += 1) {}
                return std.fmt.parseInt(i64, self.src[hstart..self.pos], 16) catch 0;
            }
            while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') : (self.pos += 1) {}
            const slice = self.src[start..self.pos];
            if (slice.len > 1 and slice[0] == '0') {
                return std.fmt.parseInt(i64, slice[1..], 8) catch 0;
            }
            return std.fmt.parseInt(i64, slice, 10) catch 0;
        }
        if (self.pos < self.src.len and isIdentStart(self.src[self.pos])) {
            const start = self.pos;
            while (self.pos < self.src.len and isIdentChar(self.src[self.pos])) : (self.pos += 1) {}
            const name = self.src[start..self.pos];
            const cur = self.getIntVar(name);
            if (self.pos + 1 < self.src.len and self.src[self.pos] == '+' and self.src[self.pos + 1] == '+') {
                self.pos += 2;
                self.setIntVar(name, cur +% 1);
                return cur;
            }
            if (self.pos + 1 < self.src.len and self.src[self.pos] == '-' and self.src[self.pos + 1] == '-') {
                self.pos += 2;
                self.setIntVar(name, cur -% 1);
                return cur;
            }
            return cur;
        }
        return 0;
    }
};

pub fn evalArith(env: *const env_mod.ShellEnv, expr: []const u8) i64 {
    var ap: ArithParser = .{ .src = expr, .env = env };
    return ap.parseExpr();
}

pub fn evalArithMut(arena: *arena_mod.PalArena, env: *env_mod.ShellEnv, expr: []const u8) i64 {
    var ap: ArithParser = .{ .src = expr, .env = env, .arena = arena, .env_mut = env };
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
                        return appendInt(ctx.arena, out, evalArithMut(ctx.arena, ctx.env, inner));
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
        return expandBracedParam(ctx, inner, out);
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

pub fn globMatch(pat: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;
    while (ti < text.len) {
        if (pi < pat.len and pat[pi] == '[') {
            if (std.mem.indexOfScalarPos(u8, pat, pi + 1, ']')) |close| {
                var neg = false;
                var ci = pi + 1;
                if (ci < close and (pat[ci] == '!' or pat[ci] == '^')) {
                    neg = true;
                    ci += 1;
                }
                var hit = false;
                const ch = text[ti];
                while (ci < close) {
                    if (ci + 2 < close and pat[ci + 1] == '-') {
                        if (ch >= pat[ci] and ch <= pat[ci + 2]) hit = true;
                        ci += 3;
                    } else {
                        if (ch == pat[ci]) hit = true;
                        ci += 1;
                    }
                }
                if (hit != neg) {
                    pi = close + 1;
                    ti += 1;
                    continue;
                }
            }
        }
        if (pi < pat.len and (pat[pi] == '?' or pat[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pat.len and pat[pi] == '*') {
            star_p = pi;
            star_t = ti;
            pi += 1;
        } else if (star_p) |sp| {
            pi = sp + 1;
            star_t += 1;
            ti = star_t;
        } else {
            return false;
        }
    }
    while (pi < pat.len and pat[pi] == '*') : (pi += 1) {}
    return pi == pat.len;
}

fn expandBracedParam(ctx: *ExpandCtx, inner: []const u8, out: *arena_mod.PalVec(u8)) bool {
    if (inner.len == 0) return true;

    // Length `${#...}`
    if (inner.len > 1 and inner[0] == '#') {
        const rest = inner[1..];
        if (std.mem.indexOfScalar(u8, rest, '[')) |lb| {
            if (std.mem.endsWith(u8, rest, "]")) {
                const aname = rest[0..lb];
                const key = rest[lb + 1 .. rest.len - 1];
                if (std.mem.eql(u8, key, "@") or std.mem.eql(u8, key, "*")) {
                    const cnt: usize = if (ctx.env.getArray(aname)) |a| a.elems.items.len else if (ctx.env.getVar(aname) != null) 1 else 0;
                    return appendInt(ctx.arena, out, @intCast(cnt));
                }
                const elem = resolveArrayElem(ctx, aname, key) orelse "";
                return appendInt(ctx.arena, out, @intCast(elem.len));
            }
        }
        if (std.mem.eql(u8, rest, "@") or std.mem.eql(u8, rest, "*")) {
            return appendInt(ctx.arena, out, @intCast(ctx.env.pos_args.items.len));
        }
        const val = ctx.env.getVar(rest) orelse "";
        return appendInt(ctx.arena, out, @intCast(val.len));
    }

    // Keys / Indirect `${!...}`
    if (inner.len > 1 and inner[0] == '!') {
        const rest = inner[1..];
        if (std.mem.indexOfScalar(u8, rest, '[')) |lb| {
            if (std.mem.endsWith(u8, rest, "]")) {
                const aname = rest[0..lb];
                const key = rest[lb + 1 .. rest.len - 1];
                if (std.mem.eql(u8, key, "@") or std.mem.eql(u8, key, "*")) {
                    if (ctx.env.getArray(aname)) |a| {
                        for (a.elems.items, 0..) |e, idx| {
                            if (idx > 0 and !out.append(ctx.arena, ' ')) return false;
                            if (!out.appendSlice(ctx.arena, e.key)) return false;
                        }
                    }
                    return true;
                }
            }
        }
        if (ctx.env.getVar(rest)) |target_name| {
            if (ctx.env.getVar(target_name)) |v| return out.appendSlice(ctx.arena, v);
        }
        return true;
    }

    // Parse parameter name (or `arr[key]`) up to operator
    var name_end: usize = 0;
    if (inner[0] == '?' or inner[0] == '#' or inner[0] == '*' or inner[0] == '@' or (inner[0] >= '0' and inner[0] <= '9')) {
        name_end = 1;
    } else {
        while (name_end < inner.len and ((inner[name_end] >= 'a' and inner[name_end] <= 'z') or (inner[name_end] >= 'A' and inner[name_end] <= 'Z') or (inner[name_end] >= '0' and inner[name_end] <= '9') or inner[name_end] == '_')) : (name_end += 1) {}
    }
    var arr_key: ?[]const u8 = null;
    var op_pos = name_end;
    if (op_pos < inner.len and inner[op_pos] == '[') {
        if (std.mem.indexOfScalarPos(u8, inner, op_pos + 1, ']')) |rb| {
            arr_key = inner[op_pos + 1 .. rb];
            op_pos = rb + 1;
        }
    }
    const name = inner[0..name_end];

    // Pure variable or array element access (no operator)
    if (op_pos >= inner.len) {
        if (arr_key) |k| {
            if (std.mem.eql(u8, k, "@") or std.mem.eql(u8, k, "*")) {
                if (ctx.env.getArray(name)) |a| {
                    for (a.elems.items, 0..) |e, idx| {
                        if (idx > 0 and !out.append(ctx.arena, ' ')) return false;
                        if (!out.appendSlice(ctx.arena, e.val)) return false;
                    }
                    return true;
                }
                if (ctx.env.getVar(name)) |v| return out.appendSlice(ctx.arena, v);
                return true;
            }
            if (resolveArrayElem(ctx, name, k)) |v| return out.appendSlice(ctx.arena, v);
            return true;
        }
        return expandSpecialOrVar(ctx, name, out);
    }

    // Resolve current value of `name` / `name[arr_key]`
    const cur_opt: ?[]const u8 = if (arr_key) |k|
        resolveArrayElem(ctx, name, k)
    else
        ctx.env.getVar(name);
    const cur_val = cur_opt orelse "";
    const op = inner[op_pos..];

    // Default / Assign / Alternate / Error operators (`:-`, `-`, `:=`, `=`, `:+`, `+`, `:?`, `?`)
    if (std.mem.startsWith(u8, op, ":-") or std.mem.startsWith(u8, op, "-")) {
        const colon = op[0] == ':';
        const def = op[if (colon) 2 else 1 ..];
        if (cur_opt) |v| {
            if (!colon or v.len > 0) return out.appendSlice(ctx.arena, v);
        }
        return expandWordInto(ctx, def, out);
    }
    if (std.mem.startsWith(u8, op, ":=") or std.mem.startsWith(u8, op, "=")) {
        const colon = op[0] == ':';
        const def = op[if (colon) 2 else 1 ..];
        if (cur_opt) |v| {
            if (!colon or v.len > 0) return out.appendSlice(ctx.arena, v);
        }
        var val_buf: arena_mod.PalVec(u8) = .{};
        defer val_buf.deinit(ctx.arena);
        if (!expandWordInto(ctx, def, &val_buf)) return false;
        if (!ctx.env.setVar(ctx.arena, name, val_buf.items, false)) return false;
        return out.appendSlice(ctx.arena, val_buf.items);
    }
    if (std.mem.startsWith(u8, op, ":+") or std.mem.startsWith(u8, op, "+")) {
        const colon = op[0] == ':';
        const alt = op[if (colon) 2 else 1 ..];
        if (cur_opt) |v| {
            if (!colon or v.len > 0) return expandWordInto(ctx, alt, out);
        }
        return true;
    }
    if (std.mem.startsWith(u8, op, ":?") or std.mem.startsWith(u8, op, "?")) {
        const colon = op[0] == ':';
        if (cur_opt) |v| {
            if (!colon or v.len > 0) return out.appendSlice(ctx.arena, v);
        }
        return false;
    }

    // Substring `${v:offset}` or `${v:offset:len}`
    if (op[0] == ':') {
        const rest = op[1..];
        var off_str = rest;
        var len_str: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, rest, ':')) |c2| {
            off_str = rest[0..c2];
            len_str = rest[c2 + 1 ..];
        }
        var off_i = evalArith(ctx.env, off_str);
        const slen: i64 = @intCast(cur_val.len);
        if (off_i < 0) off_i = slen + off_i;
        if (off_i < 0) off_i = 0;
        if (off_i >= slen) return true;
        const start_u: usize = @intCast(off_i);
        var end_u: usize = cur_val.len;
        if (len_str) |ls| {
            const li = evalArith(ctx.env, ls);
            if (li < 0) {
                const target_end = slen + li;
                end_u = if (target_end <= off_i) start_u else @intCast(target_end);
            } else {
                end_u = @min(cur_val.len, start_u + @as(usize, @intCast(li)));
            }
        }
        return out.appendSlice(ctx.arena, cur_val[start_u..end_u]);
    }

    // Prefix strip `${v#pat}` / `${v##pat}`
    if (op[0] == '#') {
        const greedy = op.len >= 2 and op[1] == '#';
        const pat_raw = op[if (greedy) 2 else 1 ..];
        var pat_buf: arena_mod.PalVec(u8) = .{};
        defer pat_buf.deinit(ctx.arena);
        if (!expandWordInto(ctx, pat_raw, &pat_buf)) return false;
        const pat = pat_buf.items;
        if (greedy) {
            var cut: usize = cur_val.len;
            while (true) {
                if (globMatch(pat, cur_val[0..cut])) return out.appendSlice(ctx.arena, cur_val[cut..]);
                if (cut == 0) break;
                cut -= 1;
            }
        } else {
            var cut: usize = 0;
            while (cut <= cur_val.len) : (cut += 1) {
                if (globMatch(pat, cur_val[0..cut])) return out.appendSlice(ctx.arena, cur_val[cut..]);
            }
        }
        return out.appendSlice(ctx.arena, cur_val);
    }

    // Suffix strip `${v%pat}` / `${v%%pat}`
    if (op[0] == '%') {
        const greedy = op.len >= 2 and op[1] == '%';
        const pat_raw = op[if (greedy) 2 else 1 ..];
        var pat_buf: arena_mod.PalVec(u8) = .{};
        defer pat_buf.deinit(ctx.arena);
        if (!expandWordInto(ctx, pat_raw, &pat_buf)) return false;
        const pat = pat_buf.items;
        if (greedy) {
            var cut: usize = 0;
            while (cut <= cur_val.len) : (cut += 1) {
                if (globMatch(pat, cur_val[cut..])) return out.appendSlice(ctx.arena, cur_val[0..cut]);
            }
        } else {
            var cut: usize = cur_val.len;
            while (true) {
                if (globMatch(pat, cur_val[cut..])) return out.appendSlice(ctx.arena, cur_val[0..cut]);
                if (cut == 0) break;
                cut -= 1;
            }
        }
        return out.appendSlice(ctx.arena, cur_val);
    }

    // Pattern substitution `${v/pat/rep}` / `${v//pat/rep}`
    if (op[0] == '/') {
        const all = op.len >= 2 and op[1] == '/';
        const rest = op[if (all) 2 else 1 ..];
        var pat_raw = rest;
        var rep_raw: []const u8 = "";
        if (std.mem.indexOfScalar(u8, rest, '/')) |s2| {
            pat_raw = rest[0..s2];
            rep_raw = rest[s2 + 1 ..];
        }
        var pat_buf: arena_mod.PalVec(u8) = .{};
        defer pat_buf.deinit(ctx.arena);
        var rep_buf: arena_mod.PalVec(u8) = .{};
        defer rep_buf.deinit(ctx.arena);
        if (!expandWordInto(ctx, pat_raw, &pat_buf)) return false;
        if (!expandWordInto(ctx, rep_raw, &rep_buf)) return false;
        const pat = pat_buf.items;
        const rep = rep_buf.items;
        if (pat.len == 0) return out.appendSlice(ctx.arena, cur_val);
        var idx: usize = 0;
        var replaced_any = false;
        while (idx < cur_val.len) {
            if (!replaced_any or all) {
                // Find longest match starting at `idx`
                var mlen: ?usize = null;
                var end_i: usize = cur_val.len;
                while (end_i > idx) : (end_i -= 1) {
                    if (globMatch(pat, cur_val[idx..end_i])) {
                        mlen = end_i - idx;
                        break;
                    }
                }
                if (mlen) |ml| {
                    if (!out.appendSlice(ctx.arena, rep)) return false;
                    idx += ml;
                    replaced_any = true;
                    continue;
                }
            }
            if (!out.append(ctx.arena, cur_val[idx])) return false;
            idx += 1;
        }
        return true;
    }

    // Case modification `${v^^}`, `${v^}`, `${v,,}`, `${v,}`
    if (op[0] == '^' or op[0] == ',') {
        const to_upper = op[0] == '^';
        const all = op.len >= 2 and op[1] == op[0];
        for (cur_val, 0..) |ch, idx| {
            const do_it = all or idx == 0;
            const mapped: u8 = if (do_it and to_upper and ch >= 'a' and ch <= 'z')
                ch - 32
            else if (do_it and !to_upper and ch >= 'A' and ch <= 'Z')
                ch + 32
            else
                ch;
            if (!out.append(ctx.arena, mapped)) return false;
        }
        return true;
    }

    return expandSpecialOrVar(ctx, inner, out);
}

fn resolveArrayElem(ctx: *ExpandCtx, name: []const u8, key_raw: []const u8) ?[]const u8 {
    if (ctx.env.getArray(name)) |a| {
        if (a.assoc) {
            var kbuf: arena_mod.PalVec(u8) = .{};
            defer kbuf.deinit(ctx.arena);
            if (!expandWordInto(ctx, key_raw, &kbuf)) return null;
            return ctx.env.getArrayElem(name, kbuf.items);
        }
        const idx = evalArith(ctx.env, key_raw);
        var kbuf: arena_mod.PalVec(u8) = .{};
        defer kbuf.deinit(ctx.arena);
        if (!appendInt(ctx.arena, &kbuf, idx)) return null;
        return ctx.env.getArrayElem(name, kbuf.items);
    }
    const idx = evalArith(ctx.env, key_raw);
    if (idx == 0) return ctx.env.getVar(name);
    return null;
}

/// Expands a single level of Bash brace expansion (`pre{a,b}post`, `pre{1..5}post`,
/// `pre{1..10..2}post`, `pre{a..e}post`) into `out_words`.
pub fn expandBraces(arena: *arena_mod.PalArena, word: []const u8, out_words: *arena_mod.PalVec([]u8)) bool {
    // Find first unquoted `{ ... }` that contains `,` or `..`
    var in_sq = false;
    var in_dq = false;
    var i: usize = 0;
    var open_idx: ?usize = null;
    var close_idx: ?usize = null;
    while (i < word.len) : (i += 1) {
        const c = word[i];
        if (c == '\\' and !in_sq) {
            i += 1;
            continue;
        }
        if (c == '\'' and !in_dq) {
            in_sq = !in_sq;
            continue;
        }
        if (c == '"' and !in_sq) {
            in_dq = !in_dq;
            continue;
        }
        if (in_sq or in_dq) continue;
        if (c == '$' and i + 1 < word.len and (word[i + 1] == '{' or word[i + 1] == '(')) {
            const open_ch = word[i + 1];
            const close_ch: u8 = if (open_ch == '{') '}' else ')';
            var depth: u32 = 1;
            i += 2;
            while (i < word.len and depth > 0) : (i += 1) {
                if (word[i] == open_ch) depth += 1 else if (word[i] == close_ch) {
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
            continue;
        }
        if (c == '{') {
            var depth: u32 = 1;
            var j = i + 1;
            var has_comma = false;
            var has_dots = false;
            while (j < word.len and depth > 0) : (j += 1) {
                if (word[j] == '{') depth += 1 else if (word[j] == '}') {
                    depth -= 1;
                    if (depth == 0) break;
                } else if (depth == 1) {
                    if (word[j] == ',') has_comma = true;
                    if (word[j] == '.' and j + 1 < word.len and word[j + 1] == '.') has_dots = true;
                }
            }
            if (depth == 0 and (has_comma or has_dots)) {
                open_idx = i;
                close_idx = j;
                break;
            }
        }
    }
    const lb = open_idx orelse {
        const dup = env_mod.ShellEnv.dupBytes(arena, word) orelse return false;
        return out_words.append(arena, dup);
    };
    const rb = close_idx.?;
    const pre = word[0..lb];
    const body = word[lb + 1 .. rb];
    const post = word[rb + 1 ..];

    // Check comma list first
    var has_top_comma = false;
    {
        var d: u32 = 0;
        for (body) |ch| {
            if (ch == '{') d += 1 else if (ch == '}' and d > 0) d -= 1 else if (ch == ',' and d == 0) {
                has_top_comma = true;
                break;
            }
        }
    }
    if (has_top_comma) {
        var seg_start: usize = 0;
        var d: u32 = 0;
        for (body, 0..) |ch, idx| {
            if (ch == '{') d += 1 else if (ch == '}' and d > 0) d -= 1;
            if ((ch == ',' and d == 0) or idx + 1 == body.len) {
                const seg_end = if (ch == ',' and d == 0) idx else idx + 1;
                var combined: arena_mod.PalVec(u8) = .{};
                defer combined.deinit(arena);
                _ = combined.appendSlice(arena, pre);
                _ = combined.appendSlice(arena, body[seg_start..seg_end]);
                _ = combined.appendSlice(arena, post);
                if (!expandBraces(arena, combined.items, out_words)) return false;
                if (ch == ',' and d == 0) {
                    seg_start = idx + 1;
                    if (idx + 1 == body.len) {
                        var empty_c: arena_mod.PalVec(u8) = .{};
                        defer empty_c.deinit(arena);
                        _ = empty_c.appendSlice(arena, pre);
                        _ = empty_c.appendSlice(arena, post);
                        if (!expandBraces(arena, empty_c.items, out_words)) return false;
                    }
                }
            }
        }
        return true;
    }

    // Sequence `{start..end}` or `{start..end..step}`
    if (std.mem.indexOf(u8, body, "..")) |d1| {
        const s_str = body[0..d1];
        const rest = body[d1 + 2 ..];
        var e_str = rest;
        var step_str: ?[]const u8 = null;
        if (std.mem.indexOf(u8, rest, "..")) |d2| {
            e_str = rest[0..d2];
            step_str = rest[d2 + 2 ..];
        }
        if (std.fmt.parseInt(i64, s_str, 10)) |sv| {
            if (std.fmt.parseInt(i64, e_str, 10)) |ev| {
                const raw_step: i64 = if (step_str) |ss| (std.fmt.parseInt(i64, ss, 10) catch 1) else 1;
                const abs_step: i64 = if (raw_step == 0) 1 else @intCast(@abs(raw_step));
                const step: i64 = if (sv <= ev) abs_step else -abs_step;
                var cur = sv;
                var guard: usize = 0;
                while (guard < 4096) : (guard += 1) {
                    var combined: arena_mod.PalVec(u8) = .{};
                    defer combined.deinit(arena);
                    _ = combined.appendSlice(arena, pre);
                    _ = appendInt(arena, &combined, cur);
                    _ = combined.appendSlice(arena, post);
                    if (!expandBraces(arena, combined.items, out_words)) return false;
                    if ((step > 0 and cur + step > ev) or (step < 0 and cur + step < ev)) break;
                    cur += step;
                }
                return true;
            } else |_| {}
        } else |_| {}
        if (s_str.len == 1 and e_str.len == 1) {
            const sc: i32 = s_str[0];
            const ec: i32 = e_str[0];
            const step: i32 = if (sc <= ec) 1 else -1;
            var cur = sc;
            while (true) {
                var combined: arena_mod.PalVec(u8) = .{};
                defer combined.deinit(arena);
                _ = combined.appendSlice(arena, pre);
                _ = combined.append(arena, @intCast(cur));
                _ = combined.appendSlice(arena, post);
                if (!expandBraces(arena, combined.items, out_words)) return false;
                if (cur == ec) break;
                cur += step;
            }
            return true;
        }
    }

    const dup = env_mod.ShellEnv.dupBytes(arena, word) orelse return false;
    return out_words.append(arena, dup);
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
