//! Freestanding, zero-relocation ECMAScript-subset RegExp engine for the
//! Hourglass JS runtime (`^`, `$`, `.`, `[...]`, `[^...]`, `\d/\w/\s`,
//! `\xNN`, `\uXXXX`, `(?:...)`, `(...)`, `|`, `*`, `+`, `?`, `*?`, `+?`, `??`,
//! `{n,m}`, flags `g`, `i`, `m`, `s`).

const std = @import("std");

pub const MAX_CAPTURES = 16;

pub const Match = struct {
    start: usize = 0,
    end: usize = 0,
    cap_count: usize = 1,
    cap_start: [MAX_CAPTURES]usize = @splat(0),
    cap_end: [MAX_CAPTURES]usize = @splat(0),
    cap_valid: [MAX_CAPTURES]bool = @splat(false),
};

pub const Flags = struct {
    global: bool = false,
    ignore_case: bool = false,
    multiline: bool = false,
    dot_all: bool = false,

    pub fn parse(s: []const u8) Flags {
        var f: Flags = .{};
        for (s) |c| {
            switch (c) {
                'g' => f.global = true,
                'i' => f.ignore_case = true,
                'm' => f.multiline = true,
                's' => f.dot_all = true,
                else => {},
            }
        }
        return f;
    }
};

fn isWordChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

fn isSpaceChar(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0B or c == 0x0C;
}

fn hexVal(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn eqChar(a: u8, b: u8, icase: bool) bool {
    if (a == b) return true;
    if (!icase) return false;
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

fn decodeEscape(pat: []const u8, pos: usize) struct { ch: u8, next: usize, special: u8 } {
    if (pos >= pat.len) return .{ .ch = '\\', .next = pos, .special = 0 };
    const c = pat[pos];
    switch (c) {
        'd', 'D', 'w', 'W', 's', 'S', 'b', 'B' => return .{ .ch = c, .next = pos + 1, .special = c },
        'n' => return .{ .ch = '\n', .next = pos + 1, .special = 0 },
        'r' => return .{ .ch = '\r', .next = pos + 1, .special = 0 },
        't' => return .{ .ch = '\t', .next = pos + 1, .special = 0 },
        'f' => return .{ .ch = 0x0C, .next = pos + 1, .special = 0 },
        'v' => return .{ .ch = 0x0B, .next = pos + 1, .special = 0 },
        '0' => return .{ .ch = 0, .next = pos + 1, .special = 0 },
        'x' => {
            if (pos + 3 <= pat.len) {
                const h1 = hexVal(pat[pos + 1]);
                const h2 = hexVal(pat[pos + 2]);
                if (h1 != null and h2 != null) {
                    return .{ .ch = (h1.? << 4) | h2.?, .next = pos + 3, .special = 0 };
                }
            }
            return .{ .ch = 'x', .next = pos + 1, .special = 0 };
        },
        'u' => {
            if (pos + 5 <= pat.len) {
                const h0 = hexVal(pat[pos + 1]);
                const h1 = hexVal(pat[pos + 2]);
                const h2 = hexVal(pat[pos + 3]);
                const h3 = hexVal(pat[pos + 4]);
                if (h0 != null and h1 != null and h2 != null and h3 != null) {
                    const v: u16 = (@as(u16, h0.?) << 12) | (@as(u16, h1.?) << 8) | (@as(u16, h2.?) << 4) | h3.?;
                    return .{ .ch = @truncate(v), .next = pos + 5, .special = 0 };
                }
            }
            return .{ .ch = 'u', .next = pos + 1, .special = 0 };
        },
        else => return .{ .ch = c, .next = pos + 1, .special = 0 },
    }
}

fn matchSpecialClass(special: u8, ch: u8) bool {
    return switch (special) {
        'd' => ch >= '0' and ch <= '9',
        'D' => !(ch >= '0' and ch <= '9'),
        'w' => isWordChar(ch),
        'W' => !isWordChar(ch),
        's' => isSpaceChar(ch),
        'S' => !isSpaceChar(ch),
        else => false,
    };
}

fn findClassEnd(pat: []const u8, start: usize) usize {
    var i = start + 1;
    if (i < pat.len and pat[i] == '^') i += 1;
    if (i < pat.len and pat[i] == ']') i += 1;
    while (i < pat.len) {
        if (pat[i] == '\\' and i + 1 < pat.len) {
            i += 2;
            continue;
        }
        if (pat[i] == ']') return i + 1;
        i += 1;
    }
    return pat.len;
}

fn matchCharClass(pat: []const u8, cls_start: usize, cls_end: usize, ch: u8, icase: bool) bool {
    var i = cls_start + 1;
    var negated = false;
    if (i < cls_end and pat[i] == '^') {
        negated = true;
        i += 1;
    }
    const body_end = if (cls_end > cls_start and pat[cls_end - 1] == ']') cls_end - 1 else cls_end;
    var matched = false;
    while (i < body_end) {
        var c1: u8 = 0;
        var sp1: u8 = 0;
        if (pat[i] == '\\' and i + 1 < body_end) {
            const esc = decodeEscape(pat, i + 1);
            c1 = esc.ch;
            sp1 = esc.special;
            i = esc.next;
        } else {
            c1 = pat[i];
            i += 1;
        }
        if (sp1 != 0) {
            if (matchSpecialClass(sp1, ch)) matched = true;
            continue;
        }
        if (i + 1 < body_end and pat[i] == '-') {
            i += 1; // skip '-'
            var c2: u8 = 0;
            if (pat[i] == '\\' and i + 1 < body_end) {
                const esc2 = decodeEscape(pat, i + 1);
                c2 = esc2.ch;
                i = esc2.next;
            } else {
                c2 = pat[i];
                i += 1;
            }
            const t = if (icase) std.ascii.toLower(ch) else ch;
            const lo = if (icase) std.ascii.toLower(c1) else c1;
            const hi = if (icase) std.ascii.toLower(c2) else c2;
            if (t >= lo and t <= hi) matched = true;
        } else {
            if (eqChar(ch, c1, icase)) matched = true;
        }
    }
    return if (negated) !matched else matched;
}

fn findGroupEnd(pat: []const u8, start: usize, limit: usize) usize {
    var i = start + 1;
    var depth: u32 = 1;
    while (i < limit) {
        if (pat[i] == '\\' and i + 1 < limit) {
            i += 2;
            continue;
        }
        if (pat[i] == '[') {
            i = findClassEnd(pat, i);
            continue;
        }
        if (pat[i] == '(') depth += 1 else if (pat[i] == ')') {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
        i += 1;
    }
    return limit;
}

const Quant = struct {
    min: usize = 1,
    max: usize = 1,
    lazy: bool = false,
    next: usize = 0,
};

fn parseQuantifier(pat: []const u8, pos: usize, limit: usize) Quant {
    if (pos >= limit) return .{ .next = pos };
    var q: Quant = .{ .next = pos };
    switch (pat[pos]) {
        '*' => {
            q.min = 0;
            q.max = 1_000_000;
            q.next = pos + 1;
        },
        '+' => {
            q.min = 1;
            q.max = 1_000_000;
            q.next = pos + 1;
        },
        '?' => {
            q.min = 0;
            q.max = 1;
            q.next = pos + 1;
        },
        '{' => {
            var i = pos + 1;
            var min_v: usize = 0;
            var any_d = false;
            while (i < limit and pat[i] >= '0' and pat[i] <= '9') : (i += 1) {
                min_v = min_v * 10 + (pat[i] - '0');
                any_d = true;
            }
            if (any_d and i < limit and pat[i] == '}') {
                q.min = min_v;
                q.max = min_v;
                q.next = i + 1;
            } else if (any_d and i < limit and pat[i] == ',') {
                i += 1;
                if (i < limit and pat[i] == '}') {
                    q.min = min_v;
                    q.max = 1_000_000;
                    q.next = i + 1;
                } else {
                    var max_v: usize = 0;
                    var any_m = false;
                    while (i < limit and pat[i] >= '0' and pat[i] <= '9') : (i += 1) {
                        max_v = max_v * 10 + (pat[i] - '0');
                        any_m = true;
                    }
                    if (any_m and i < limit and pat[i] == '}') {
                        q.min = min_v;
                        q.max = max_v;
                        q.next = i + 1;
                    }
                }
            }
        },
        else => return q,
    }
    if (q.next > pos and q.next < limit and pat[q.next] == '?') {
        q.lazy = true;
        q.next += 1;
    }
    return q;
}

const Matcher = struct {
    pat: []const u8,
    text: []const u8,
    flags: Flags,
    cap_start: [MAX_CAPTURES]usize = @splat(0),
    cap_end: [MAX_CAPTURES]usize = @splat(0),
    cap_valid: [MAX_CAPTURES]bool = @splat(false),
    cap_count: usize = 1,
    steps: u32 = 0,

    fn matchAlt(self: *Matcher, p_start: usize, p_end: usize, t_pos: usize, next_cap: usize) ?usize {
        var branch_start = p_start;
        var i = p_start;
        var depth: u32 = 0;
        var cur_cap = next_cap;
        while (i <= p_end) {
            if (i < p_end) {
                if (self.pat[i] == '\\' and i + 1 < p_end) {
                    i += 2;
                    continue;
                }
                if (self.pat[i] == '[') {
                    i = findClassEnd(self.pat, i);
                    continue;
                }
                if (self.pat[i] == '(') {
                    depth += 1;
                    i += 1;
                    continue;
                }
                if (self.pat[i] == ')') {
                    if (depth > 0) depth -= 1;
                    i += 1;
                    continue;
                }
            }
            if (i == p_end or (depth == 0 and self.pat[i] == '|')) {
                const saved_s = self.cap_start;
                const saved_e = self.cap_end;
                const saved_v = self.cap_valid;
                if (self.matchSeq(branch_start, i, t_pos, cur_cap)) |end_pos| {
                    return end_pos;
                }
                self.cap_start = saved_s;
                self.cap_end = saved_e;
                self.cap_valid = saved_v;
                cur_cap += countCaptures(self.pat, branch_start, i);
                branch_start = i + 1;
            }
            i += 1;
        }
        return null;
    }

    fn countCaptures(pat: []const u8, start: usize, end: usize) usize {
        var cnt: usize = 0;
        var i = start;
        while (i < end) {
            if (pat[i] == '\\' and i + 1 < end) {
                i += 2;
                continue;
            }
            if (pat[i] == '[') {
                i = findClassEnd(pat, i);
                continue;
            }
            if (pat[i] == '(') {
                if (!(i + 1 < end and pat[i + 1] == '?')) cnt += 1;
            }
            i += 1;
        }
        return cnt;
    }

    fn matchAtomOnce(self: *Matcher, a_start: usize, a_end: usize, t_pos: usize, next_cap: usize) ?usize {
        if (a_start >= a_end) return t_pos;
        const c = self.pat[a_start];
        if (c == '(') {
            var inner_start = a_start + 1;
            const inner_end = if (a_end > a_start and self.pat[a_end - 1] == ')') a_end - 1 else a_end;
            var is_cap = true;
            const cap_idx = next_cap;
            if (inner_start + 1 < inner_end and self.pat[inner_start] == '?' and self.pat[inner_start + 1] == ':') {
                is_cap = false;
                inner_start += 2;
            } else if (is_cap) {
                if (cap_idx + 1 > self.cap_count and cap_idx < MAX_CAPTURES) self.cap_count = cap_idx + 1;
            }
            const sub_cap = if (is_cap) next_cap + 1 else next_cap;
            const res = self.matchAlt(inner_start, inner_end, t_pos, sub_cap) orelse return null;
            if (is_cap and cap_idx < MAX_CAPTURES) {
                self.cap_start[cap_idx] = t_pos;
                self.cap_end[cap_idx] = res;
                self.cap_valid[cap_idx] = true;
            }
            return res;
        }
        if (t_pos >= self.text.len) return null;
        const ch = self.text[t_pos];
        if (c == '.') {
            if (!self.flags.dot_all and (ch == '\n' or ch == '\r')) return null;
            return t_pos + 1;
        }
        if (c == '[') {
            return if (matchCharClass(self.pat, a_start, a_end, ch, self.flags.ignore_case)) t_pos + 1 else null;
        }
        if (c == '\\') {
            const esc = decodeEscape(self.pat, a_start + 1);
            if (esc.special != 0) {
                return if (matchSpecialClass(esc.special, ch)) t_pos + 1 else null;
            }
            return if (eqChar(ch, esc.ch, self.flags.ignore_case)) t_pos + 1 else null;
        }
        return if (eqChar(ch, c, self.flags.ignore_case)) t_pos + 1 else null;
    }

    fn matchSeq(self: *Matcher, p_start: usize, p_end: usize, t_pos: usize, next_cap: usize) ?usize {
        self.steps += 1;
        if (self.steps > 200_000) return null;
        if (p_start >= p_end) return t_pos;

        const c = self.pat[p_start];
        // Zero-width assertions
        if (c == '^') {
            const ok = (t_pos == 0) or (self.flags.multiline and t_pos > 0 and self.text[t_pos - 1] == '\n');
            return if (ok) self.matchSeq(p_start + 1, p_end, t_pos, next_cap) else null;
        }
        if (c == '$') {
            const ok = (t_pos == self.text.len) or (self.flags.multiline and t_pos < self.text.len and self.text[t_pos] == '\n');
            return if (ok) self.matchSeq(p_start + 1, p_end, t_pos, next_cap) else null;
        }
        if (c == '\\' and p_start + 1 < p_end and (self.pat[p_start + 1] == 'b' or self.pat[p_start + 1] == 'B')) {
            const prev_w = t_pos > 0 and isWordChar(self.text[t_pos - 1]);
            const cur_w = t_pos < self.text.len and isWordChar(self.text[t_pos]);
            const is_b = (prev_w != cur_w);
            const ok = if (self.pat[p_start + 1] == 'b') is_b else !is_b;
            return if (ok) self.matchSeq(p_start + 2, p_end, t_pos, next_cap) else null;
        }

        // Determine atom span [p_start .. a_end]
        var a_end: usize = p_start + 1;
        if (c == '(') {
            a_end = findGroupEnd(self.pat, p_start, p_end);
        } else if (c == '[') {
            a_end = @min(findClassEnd(self.pat, p_start), p_end);
        } else if (c == '\\') {
            a_end = @min(decodeEscape(self.pat, p_start + 1).next, p_end);
        }
        const caps_in_atom = countCaptures(self.pat, p_start, a_end);
        const q = parseQuantifier(self.pat, a_end, p_end);

        if (q.min == 1 and q.max == 1) {
            const after = self.matchAtomOnce(p_start, a_end, t_pos, next_cap) orelse return null;
            return self.matchSeq(q.next, p_end, after, next_cap + caps_in_atom);
        }

        if (q.lazy) {
            var count: usize = 0;
            var cur_t = t_pos;
            while (count <= q.max) {
                if (count >= q.min) {
                    if (self.matchSeq(q.next, p_end, cur_t, next_cap + caps_in_atom)) |r| return r;
                }
                const nxt = self.matchAtomOnce(p_start, a_end, cur_t, next_cap) orelse break;
                if (nxt == cur_t and count >= q.min) break;
                cur_t = nxt;
                count += 1;
            }
            return null;
        }

        // Greedy quantifier: collect positions up to q.max, then backtrack from longest.
        var positions: [256]usize = undefined;
        positions[0] = t_pos;
        var count: usize = 0;
        var cur_t = t_pos;
        while (count < q.max and count + 1 < positions.len) {
            const nxt = self.matchAtomOnce(p_start, a_end, cur_t, next_cap) orelse break;
            if (nxt == cur_t and count >= q.min) break;
            count += 1;
            positions[count] = nxt;
            cur_t = nxt;
        }
        var k: usize = count + 1;
        while (k > q.min) {
            k -= 1;
            if (self.matchSeq(q.next, p_end, positions[k], next_cap + caps_in_atom)) |r| return r;
        }
        return null;
    }
};

pub fn exec(pat: []const u8, flags_str: []const u8, text: []const u8, start_at: usize) ?Match {
    const flags = Flags.parse(flags_str);
    var pos = start_at;
    while (pos <= text.len) : (pos += 1) {
        var m: Matcher = .{ .pat = pat, .text = text, .flags = flags };
        if (m.matchAlt(0, pat.len, pos, 1)) |end_pos| {
            var out: Match = .{
                .start = pos,
                .end = end_pos,
                .cap_count = m.cap_count,
                .cap_start = m.cap_start,
                .cap_end = m.cap_end,
                .cap_valid = m.cap_valid,
            };
            out.cap_start[0] = pos;
            out.cap_end[0] = end_pos;
            out.cap_valid[0] = true;
            return out;
        }
    }
    return null;
}

test "regex engine matches anchors, classes, captures, alternation, ANSI escapes, and flags" {
    const m1 = exec("^([a-z]+):(\\d+)$", "i", "Port:8080", 0).?;
    try std.testing.expectEqual(@as(usize, 0), m1.start);
    try std.testing.expectEqual(@as(usize, 9), m1.end);
    try std.testing.expectEqualStrings("Port", "Port:8080"[m1.cap_start[1]..m1.cap_end[1]]);
    try std.testing.expectEqualStrings("8080", "Port:8080"[m1.cap_start[2]..m1.cap_end[2]]);

    const m2 = exec("\\u001b\\[[0-9;]*m", "g", "hi \x1b[31mred\x1b[0m", 0).?;
    try std.testing.expectEqual(@as(usize, 3), m2.start);
    try std.testing.expectEqual(@as(usize, 8), m2.end);
}
