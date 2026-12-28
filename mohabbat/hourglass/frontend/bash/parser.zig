//! Zero-relocation POSIX/Bash recursive-descent parser and incremental
//! completeness classifier (`checkCompleteness`) for the Hourglass Bash Frontend.
//! Supports pipelines, `&&`/`||`, `;`, `&`, redirections, `if`/`elif`/`else`/`fi`,
//! `while`/`until`/`do`/`done`, `for`/`in`/`do`/`done`, `( ... )` subshells, and
//! `{ ...; }` groups.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const errors = @import("../../core/errors.zig");
const lex_mod = @import("lexer.zig");

const Token = lex_mod.Token;
const TokenKind = lex_mod.TokenKind;

pub const Completeness = enum(u8) {
    empty = 0,
    complete = 1,
    incomplete = 2,
    syntax_error = 3,
};

pub const RedirKind = enum(u8) {
    out_trunc = 0, // >
    out_append = 1, // >>
    in_file = 2, // <
    err_trunc = 3, // 2>
    err_append = 4, // 2>>
    err_to_out = 5, // 2>&1
};

pub const Redir = struct {
    kind: RedirKind,
    target: []const u8 = &.{},
};

pub const Assign = struct {
    name: []const u8,
    val: []const u8,
};

pub const SimpleCmd = struct {
    assigns: arena_mod.PalVec(Assign) = .{},
    words: arena_mod.PalVec([]const u8) = .{},
    redirs: arena_mod.PalVec(Redir) = .{},

    pub fn deinit(self: *SimpleCmd, arena: *arena_mod.PalArena) void {
        self.assigns.deinit(arena);
        self.words.deinit(arena);
        self.redirs.deinit(arena);
    }
};

pub const CmdKind = enum(u8) {
    simple = 0,
    if_stmt = 1,
    while_stmt = 2,
    for_stmt = 3,
    subshell = 4,
    group = 5,
};

pub const Command = struct {
    kind: CmdKind = .simple,
    simple: SimpleCmd = .{},
    // Compound fields (populated according to `kind`)
    cond: ?*List = null,
    body: ?*List = null,
    else_body: ?*List = null,
    for_var: []const u8 = &.{},
    for_words: arena_mod.PalVec([]const u8) = .{},
    is_until: bool = false,

    pub fn deinit(self: *Command, arena: *arena_mod.PalArena) void {
        self.simple.deinit(arena);
        self.for_words.deinit(arena);
        if (self.cond) |l| {
            l.deinit(arena);
            arena.destroy(l);
        }
        if (self.body) |l| {
            l.deinit(arena);
            arena.destroy(l);
        }
        if (self.else_body) |l| {
            l.deinit(arena);
            arena.destroy(l);
        }
    }
};

pub const Pipeline = struct {
    negated: bool = false,
    cmds: arena_mod.PalVec(*Command) = .{},

    pub fn deinit(self: *Pipeline, arena: *arena_mod.PalArena) void {
        for (self.cmds.items) |c| {
            c.deinit(arena);
            arena.destroy(c);
        }
        self.cmds.deinit(arena);
    }
};

pub const ListOp = enum(u8) {
    seq = 0, // ; or \n
    and_if = 1, // &&
    or_if = 2, // ||
    bg = 3, // &
};

pub const ListEntry = struct {
    pipeline: Pipeline = .{},
    op: ListOp = .seq,
};

pub const List = struct {
    entries: arena_mod.PalVec(ListEntry) = .{},

    pub fn deinit(self: *List, arena: *arena_mod.PalArena) void {
        for (self.entries.items) |*e| e.pipeline.deinit(arena);
        self.entries.deinit(arena);
    }
};

pub fn isValidName(s: []const u8) bool {
    if (s.len == 0) return false;
    const c0 = s[0];
    if (!((c0 >= 'a' and c0 <= 'z') or (c0 >= 'A' and c0 <= 'Z') or c0 == '_')) return false;
    for (s[1..]) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_')) return false;
    }
    return true;
}

fn splitAssign(word: []const u8) ?Assign {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return null;
    if (eq == 0) return null;
    const name = word[0..eq];
    if (!isValidName(name)) return null;
    return .{ .name = name, .val = word[eq + 1 ..] };
}

pub const Parser = struct {
    arena: *arena_mod.PalArena,
    lex: lex_mod.Lexer,
    cur: Token,
    incomplete_hit: bool = false,
    syntax_err: bool = false,

    pub fn init(arena: *arena_mod.PalArena, src: []const u8) Parser {
        var l = lex_mod.Lexer.init(src);
        const first = l.next();
        return .{ .arena = arena, .lex = l, .cur = first };
    }

    fn advance(self: *Parser) Token {
        const prev = self.cur;
        self.cur = self.lex.next();
        if (self.cur.kind == .unterminated) self.incomplete_hit = true;
        return prev;
    }

    fn skipNewlines(self: *Parser) void {
        while (self.cur.kind == .newline) _ = self.advance();
    }

    fn isWord(self: *const Parser, kw: []const u8) bool {
        return self.cur.kind == .word and std.mem.eql(u8, self.cur.text, kw);
    }

    fn isListTerminator(self: *const Parser) bool {
        if (self.cur.kind == .eof or self.cur.kind == .rparen or self.cur.kind == .unterminated) return true;
        if (self.cur.kind == .word) {
            return std.mem.eql(u8, self.cur.text, "then") or
                std.mem.eql(u8, self.cur.text, "elif") or
                std.mem.eql(u8, self.cur.text, "else") or
                std.mem.eql(u8, self.cur.text, "fi") or
                std.mem.eql(u8, self.cur.text, "do") or
                std.mem.eql(u8, self.cur.text, "done") or
                std.mem.eql(u8, self.cur.text, "}");
        }
        return false;
    }

    pub fn parseScript(self: *Parser) ?List {
        if (self.cur.kind == .unterminated) {
            self.incomplete_hit = true;
            return null;
        }
        var list = self.parseList() orelse return null;
        self.skipNewlines();
        if (self.cur.kind != .eof) {
            if (self.cur.kind == .unterminated) self.incomplete_hit = true else self.syntax_err = true;
            list.deinit(self.arena);
            return null;
        }
        return list;
    }

    fn parseList(self: *Parser) ?List {
        var list: List = .{};
        self.skipNewlines();
        while (!self.isListTerminator()) {
            var pipe = self.parsePipeline() orelse {
                list.deinit(self.arena);
                return null;
            };
            var op: ListOp = .seq;
            switch (self.cur.kind) {
                .and_if => {
                    op = .and_if;
                    _ = self.advance();
                    self.skipNewlines();
                    if (self.cur.kind == .eof) {
                        self.incomplete_hit = true;
                        pipe.deinit(self.arena);
                        list.deinit(self.arena);
                        return null;
                    }
                },
                .or_if => {
                    op = .or_if;
                    _ = self.advance();
                    self.skipNewlines();
                    if (self.cur.kind == .eof) {
                        self.incomplete_hit = true;
                        pipe.deinit(self.arena);
                        list.deinit(self.arena);
                        return null;
                    }
                },
                .amp => {
                    op = .bg;
                    _ = self.advance();
                    self.skipNewlines();
                },
                .semi, .newline => {
                    op = .seq;
                    _ = self.advance();
                    self.skipNewlines();
                },
                else => {},
            }
            if (!list.entries.append(self.arena, .{ .pipeline = pipe, .op = op })) {
                pipe.deinit(self.arena);
                list.deinit(self.arena);
                return null;
            }
        }
        return list;
    }

    fn parsePipeline(self: *Parser) ?Pipeline {
        var pipe: Pipeline = .{};
        if (self.isWord("!")) {
            pipe.negated = true;
            _ = self.advance();
        }
        const first = self.parseCommand() orelse {
            pipe.deinit(self.arena);
            return null;
        };
        if (!pipe.cmds.append(self.arena, first)) {
            first.deinit(self.arena);
            self.arena.destroy(first);
            pipe.deinit(self.arena);
            return null;
        }
        while (self.cur.kind == .pipe) {
            _ = self.advance();
            self.skipNewlines();
            if (self.cur.kind == .eof) {
                self.incomplete_hit = true;
                pipe.deinit(self.arena);
                return null;
            }
            const next_cmd = self.parseCommand() orelse {
                pipe.deinit(self.arena);
                return null;
            };
            if (!pipe.cmds.append(self.arena, next_cmd)) {
                next_cmd.deinit(self.arena);
                self.arena.destroy(next_cmd);
                pipe.deinit(self.arena);
                return null;
            }
        }
        return pipe;
    }

    fn parseCommand(self: *Parser) ?*Command {
        if (self.cur.kind == .unterminated) {
            self.incomplete_hit = true;
            return null;
        }
        if (self.cur.kind == .lparen) return self.parseSubshell();
        if (self.isWord("{")) return self.parseGroup();
        if (self.isWord("if")) return self.parseIf();
        if (self.isWord("while")) return self.parseWhile(false);
        if (self.isWord("until")) return self.parseWhile(true);
        if (self.isWord("for")) return self.parseFor();
        return self.parseSimple();
    }

    fn parseSubshell(self: *Parser) ?*Command {
        _ = self.advance(); // '('
        const body_list = self.parseList() orelse return null;
        if (self.cur.kind != .rparen) {
            if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
            var tmp = body_list;
            tmp.deinit(self.arena);
            return null;
        }
        _ = self.advance(); // ')'
        const cmd = self.arena.create(Command) orelse return null;
        const body_ptr = self.arena.create(List) orelse return null;
        body_ptr.* = body_list;
        cmd.* = .{ .kind = .subshell, .body = body_ptr };
        return cmd;
    }

    fn parseGroup(self: *Parser) ?*Command {
        _ = self.advance(); // '{'
        const body_list = self.parseList() orelse return null;
        if (!self.isWord("}")) {
            if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
            var tmp = body_list;
            tmp.deinit(self.arena);
            return null;
        }
        _ = self.advance(); // '}'
        const cmd = self.arena.create(Command) orelse return null;
        const body_ptr = self.arena.create(List) orelse return null;
        body_ptr.* = body_list;
        cmd.* = .{ .kind = .group, .body = body_ptr };
        return cmd;
    }

    fn parseIf(self: *Parser) ?*Command {
        _ = self.advance(); // 'if'
        const cond_list = self.parseList() orelse return null;
        if (!self.isWord("then")) {
            if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
            var tc = cond_list;
            tc.deinit(self.arena);
            return null;
        }
        _ = self.advance(); // 'then'
        const then_list = self.parseList() orelse {
            var tc = cond_list;
            tc.deinit(self.arena);
            return null;
        };
        var else_ptr: ?*List = null;
        if (self.isWord("else")) {
            _ = self.advance();
            const el = self.parseList() orelse {
                var tc = cond_list;
                tc.deinit(self.arena);
                var tt = then_list;
                tt.deinit(self.arena);
                return null;
            };
            else_ptr = self.arena.create(List) orelse return null;
            else_ptr.?.* = el;
        }
        if (!self.isWord("fi")) {
            if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
            var tc = cond_list;
            tc.deinit(self.arena);
            var tt = then_list;
            tt.deinit(self.arena);
            if (else_ptr) |ep| {
                ep.deinit(self.arena);
                self.arena.destroy(ep);
            }
            return null;
        }
        _ = self.advance(); // 'fi'

        const cmd = self.arena.create(Command) orelse return null;
        const cond_ptr = self.arena.create(List) orelse return null;
        const body_ptr = self.arena.create(List) orelse return null;
        cond_ptr.* = cond_list;
        body_ptr.* = then_list;
        cmd.* = .{ .kind = .if_stmt, .cond = cond_ptr, .body = body_ptr, .else_body = else_ptr };
        return cmd;
    }

    fn parseWhile(self: *Parser, is_until: bool) ?*Command {
        _ = self.advance(); // 'while' / 'until'
        const cond_list = self.parseList() orelse return null;
        if (!self.isWord("do")) {
            if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
            var tc = cond_list;
            tc.deinit(self.arena);
            return null;
        }
        _ = self.advance(); // 'do'
        const body_list = self.parseList() orelse {
            var tc = cond_list;
            tc.deinit(self.arena);
            return null;
        };
        if (!self.isWord("done")) {
            if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
            var tc = cond_list;
            tc.deinit(self.arena);
            var tb = body_list;
            tb.deinit(self.arena);
            return null;
        }
        _ = self.advance(); // 'done'

        const cmd = self.arena.create(Command) orelse return null;
        const cond_ptr = self.arena.create(List) orelse return null;
        const body_ptr = self.arena.create(List) orelse return null;
        cond_ptr.* = cond_list;
        body_ptr.* = body_list;
        cmd.* = .{ .kind = .while_stmt, .cond = cond_ptr, .body = body_ptr, .is_until = is_until };
        return cmd;
    }

    fn parseFor(self: *Parser) ?*Command {
        _ = self.advance(); // 'for'
        if (self.cur.kind != .word or !isValidName(self.cur.text)) {
            if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
            return null;
        }
        const var_name = self.advance().text;
        self.skipNewlines();
        var words: arena_mod.PalVec([]const u8) = .{};
        if (self.isWord("in")) {
            _ = self.advance();
            while (self.cur.kind == .word) {
                if (!words.append(self.arena, self.advance().text)) {
                    words.deinit(self.arena);
                    return null;
                }
            }
            if (self.cur.kind == .semi or self.cur.kind == .newline) _ = self.advance();
            self.skipNewlines();
        } else if (self.cur.kind == .semi) {
            _ = self.advance();
            self.skipNewlines();
        }
        if (!self.isWord("do")) {
            if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
            words.deinit(self.arena);
            return null;
        }
        _ = self.advance(); // 'do'
        const body_list = self.parseList() orelse {
            words.deinit(self.arena);
            return null;
        };
        if (!self.isWord("done")) {
            if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
            words.deinit(self.arena);
            var tb = body_list;
            tb.deinit(self.arena);
            return null;
        }
        _ = self.advance(); // 'done'

        const cmd = self.arena.create(Command) orelse return null;
        const body_ptr = self.arena.create(List) orelse return null;
        body_ptr.* = body_list;
        cmd.* = .{ .kind = .for_stmt, .for_var = var_name, .for_words = words, .body = body_ptr };
        return cmd;
    }

    fn parseSimple(self: *Parser) ?*Command {
        const cmd = self.arena.create(Command) orelse return null;
        cmd.* = .{ .kind = .simple };

        var saw_any = false;
        while (true) {
            switch (self.cur.kind) {
                .word => {
                    if (self.isListTerminator()) break;
                    const w = self.advance().text;
                    saw_any = true;
                    if (cmd.simple.words.items.len == 0) {
                        if (splitAssign(w)) |a| {
                            if (!cmd.simple.assigns.append(self.arena, a)) {
                                cmd.deinit(self.arena);
                                self.arena.destroy(cmd);
                                return null;
                            }
                            continue;
                        }
                    }
                    if (!cmd.simple.words.append(self.arena, w)) {
                        cmd.deinit(self.arena);
                        self.arena.destroy(cmd);
                        return null;
                    }
                },
                .redir_out, .redir_append, .redir_in, .redir_err, .redir_err_append => {
                    const rk: RedirKind = switch (self.cur.kind) {
                        .redir_out => .out_trunc,
                        .redir_append => .out_append,
                        .redir_in => .in_file,
                        .redir_err => .err_trunc,
                        .redir_err_append => .err_append,
                        else => unreachable,
                    };
                    _ = self.advance();
                    if (self.cur.kind != .word) {
                        if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
                        cmd.deinit(self.arena);
                        self.arena.destroy(cmd);
                        return null;
                    }
                    const target = self.advance().text;
                    saw_any = true;
                    if (!cmd.simple.redirs.append(self.arena, .{ .kind = rk, .target = target })) {
                        cmd.deinit(self.arena);
                        self.arena.destroy(cmd);
                        return null;
                    }
                },
                .redir_err_to_out => {
                    _ = self.advance();
                    saw_any = true;
                    if (!cmd.simple.redirs.append(self.arena, .{ .kind = .err_to_out })) {
                        cmd.deinit(self.arena);
                        self.arena.destroy(cmd);
                        return null;
                    }
                },
                .unterminated => {
                    self.incomplete_hit = true;
                    cmd.deinit(self.arena);
                    self.arena.destroy(cmd);
                    return null;
                },
                else => break,
            }
        }
        if (!saw_any) {
            self.syntax_err = true;
            cmd.deinit(self.arena);
            self.arena.destroy(cmd);
            return null;
        }
        return cmd;
    }
};

/// Incremental completeness check for interactive shells (Kabibi prompt / piped mode).
pub fn checkCompleteness(arena: *arena_mod.PalArena, src: []const u8) Completeness {
    var p = Parser.init(arena, src);
    p.skipNewlines();
    if (p.cur.kind == .eof) return .empty;
    if (p.parseScript()) |list_val| {
        var l = list_val;
        l.deinit(arena);
        return .complete;
    }
    if (p.incomplete_hit) return .incomplete;
    return .syntax_error;
}

test "Bash Parser classifies complete, incomplete, empty, and syntax-error inputs" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    try std.testing.expectEqual(Completeness.empty, checkCompleteness(&arena, "  # just a comment\n"));
    try std.testing.expectEqual(Completeness.complete, checkCompleteness(&arena, "if true; then echo hi; fi"));
    try std.testing.expectEqual(Completeness.incomplete, checkCompleteness(&arena, "if true; then echo hi"));
    try std.testing.expectEqual(Completeness.incomplete, checkCompleteness(&arena, "echo hi |"));
    try std.testing.expectEqual(Completeness.incomplete, checkCompleteness(&arena, "echo \"unclosed"));
    try std.testing.expectEqual(Completeness.complete, checkCompleteness(&arena, "for x in a b c; do echo $x; done"));
}
