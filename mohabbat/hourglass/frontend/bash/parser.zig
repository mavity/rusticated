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
    heredoc = 6, // <<EOF (expand vars)
    heredoc_literal = 7, // <<'EOF' (no expansion)
    herestring = 8, // <<<word (expand word + '\n')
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
    func_def = 6,
    case_stmt = 7,
    arith_cmd = 8,
};

pub const CaseArm = struct {
    patterns: arena_mod.PalVec([]const u8) = .{},
    body: ?*List = null,

    pub fn deinit(self: *CaseArm, arena: *arena_mod.PalArena) void {
        self.patterns.deinit(arena);
        if (self.body) |b| {
            b.deinit(arena);
            arena.destroy(b);
        }
    }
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
    for_has_in: bool = true,
    is_until: bool = false,
    func_name: []const u8 = &.{},
    func_body_src: []const u8 = &.{},
    case_word: []const u8 = &.{},
    case_arms: arena_mod.PalVec(CaseArm) = .{},
    arith_expr: []const u8 = &.{},

    pub fn deinit(self: *Command, arena: *arena_mod.PalArena) void {
        self.simple.deinit(arena);
        self.for_words.deinit(arena);
        for (self.case_arms.items) |*arm| arm.deinit(arena);
        self.case_arms.deinit(arena);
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
    const raw_lhs = word[0..eq];
    const check_lhs = if (raw_lhs.len > 1 and raw_lhs[raw_lhs.len - 1] == '+') raw_lhs[0 .. raw_lhs.len - 1] else raw_lhs;
    const base_name = if (std.mem.indexOfScalar(u8, check_lhs, '[')) |lb| blk: {
        if (!std.mem.endsWith(u8, check_lhs, "]")) return null;
        break :blk check_lhs[0..lb];
    } else check_lhs;
    if (!isValidName(base_name)) return null;
    return .{ .name = raw_lhs, .val = word[eq + 1 ..] };
}

pub const Parser = struct {
    arena: *arena_mod.PalArena,
    lex: lex_mod.Lexer,
    cur: Token,
    incomplete_hit: bool = false,
    syntax_err: bool = false,
    heredoc_resume_pos: ?usize = null,

    pub fn init(arena: *arena_mod.PalArena, src: []const u8) Parser {
        var l = lex_mod.Lexer.init(src);
        const first = l.next();
        return .{ .arena = arena, .lex = l, .cur = first };
    }

    fn advance(self: *Parser) Token {
        const prev = self.cur;
        if (prev.kind == .newline) {
            if (self.heredoc_resume_pos) |rpos| {
                self.lex.pos = rpos;
                self.heredoc_resume_pos = null;
            }
        }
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
        if (self.cur.kind == .eof or self.cur.kind == .rparen or self.cur.kind == .dsemi or self.cur.kind == .unterminated) return true;
        if (self.cur.kind == .word) {
            return std.mem.eql(u8, self.cur.text, "then") or
                std.mem.eql(u8, self.cur.text, "elif") or
                std.mem.eql(u8, self.cur.text, "else") or
                std.mem.eql(u8, self.cur.text, "fi") or
                std.mem.eql(u8, self.cur.text, "do") or
                std.mem.eql(u8, self.cur.text, "done") or
                std.mem.eql(u8, self.cur.text, "esac") or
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
        if (self.cur.kind == .lparen) {
            // Distinguish `(( arith ))` from `( subshell )` when the second `(` immediately follows.
            if (self.lex.pos < self.lex.src.len and self.lex.src[self.lex.pos] == '(') {
                return self.parseArithCmd();
            }
            return self.parseSubshell();
        }
        if (self.isWord("{")) return self.parseGroup();
        if (self.isWord("if")) return self.parseIf();
        if (self.isWord("while")) return self.parseWhile(false);
        if (self.isWord("until")) return self.parseWhile(true);
        if (self.isWord("for")) return self.parseFor();
        if (self.isWord("case")) return self.parseCase();
        if (self.isWord("function")) return self.parseFuncKeyword();
        return self.parseSimpleOrFunc();
    }

    fn parseArithCmd(self: *Parser) ?*Command {
        // Consume first `(` (already in `self.cur`), then second `(` in `self.lex`.
        const start = self.lex.pos + 1;
        var pos = start;
        var depth: usize = 0;
        while (pos + 1 < self.lex.src.len) : (pos += 1) {
            if (self.lex.src[pos] == '(') {
                depth += 1;
            } else if (self.lex.src[pos] == ')') {
                if (depth == 0 and self.lex.src[pos + 1] == ')') {
                    const expr = self.lex.src[start..pos];
                    self.lex.pos = pos + 2;
                    self.cur = self.lex.next();
                    const cmd = self.arena.create(Command) orelse return null;
                    cmd.* = .{ .kind = .arith_cmd, .arith_expr = expr };
                    return cmd;
                }
                if (depth > 0) depth -= 1;
            }
        }
        self.incomplete_hit = true;
        return null;
    }

    fn parseCase(self: *Parser) ?*Command {
        _ = self.advance(); // 'case'
        if (self.cur.kind != .word) {
            if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
            return null;
        }
        const word = self.advance().text;
        self.skipNewlines();
        if (!self.isWord("in")) {
            if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
            return null;
        }
        _ = self.advance(); // 'in'
        self.skipNewlines();

        var arms: arena_mod.PalVec(CaseArm) = .{};
        while (!self.isWord("esac")) {
            if (self.cur.kind == .eof or self.cur.kind == .unterminated) {
                self.incomplete_hit = true;
                for (arms.items) |*a| a.deinit(self.arena);
                arms.deinit(self.arena);
                return null;
            }
            if (self.cur.kind == .lparen) _ = self.advance(); // optional leading '('
            var arm: CaseArm = .{};
            while (true) {
                if (self.cur.kind != .word) {
                    self.syntax_err = true;
                    arm.deinit(self.arena);
                    for (arms.items) |*a| a.deinit(self.arena);
                    arms.deinit(self.arena);
                    return null;
                }
                if (!arm.patterns.append(self.arena, self.advance().text)) {
                    arm.deinit(self.arena);
                    for (arms.items) |*a| a.deinit(self.arena);
                    arms.deinit(self.arena);
                    return null;
                }
                if (self.cur.kind == .pipe) {
                    _ = self.advance();
                    continue;
                }
                break;
            }
            if (self.cur.kind != .rparen) {
                if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
                arm.deinit(self.arena);
                for (arms.items) |*a| a.deinit(self.arena);
                arms.deinit(self.arena);
                return null;
            }
            _ = self.advance(); // ')'
            self.skipNewlines();
            const body_list = self.parseList() orelse {
                arm.deinit(self.arena);
                for (arms.items) |*a| a.deinit(self.arena);
                arms.deinit(self.arena);
                return null;
            };
            const body_ptr = self.arena.create(List) orelse {
                var tb = body_list;
                tb.deinit(self.arena);
                arm.deinit(self.arena);
                for (arms.items) |*a| a.deinit(self.arena);
                arms.deinit(self.arena);
                return null;
            };
            body_ptr.* = body_list;
            arm.body = body_ptr;
            if (!arms.append(self.arena, arm)) {
                arm.deinit(self.arena);
                for (arms.items) |*a| a.deinit(self.arena);
                arms.deinit(self.arena);
                return null;
            }
            if (self.cur.kind == .dsemi) _ = self.advance();
            self.skipNewlines();
        }
        _ = self.advance(); // 'esac'

        const cmd = self.arena.create(Command) orelse {
            for (arms.items) |*a| a.deinit(self.arena);
            arms.deinit(self.arena);
            return null;
        };
        cmd.* = .{ .kind = .case_stmt, .case_word = word, .case_arms = arms };
        return cmd;
    }

    fn parseFuncKeyword(self: *Parser) ?*Command {
        _ = self.advance(); // 'function'
        if (self.cur.kind != .word) {
            if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
            return null;
        }
        const name = self.advance().text;
        if (self.cur.kind == .lparen) {
            _ = self.advance();
            if (self.cur.kind != .rparen) {
                self.syntax_err = true;
                return null;
            }
            _ = self.advance();
        }
        return self.parseFuncBody(name);
    }

    fn parseFuncBody(self: *Parser, name: []const u8) ?*Command {
        self.skipNewlines();
        if (!self.isWord("{")) {
            if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
            return null;
        }
        // Capture the raw source slice inside `{ ... }` so the function body can be
        // stored in `ShellEnv.funcs` and re-parsed on invocation with zero AST cloning.
        const body_start = self.lex.pos;
        var depth: usize = 1;
        _ = self.advance(); // consume '{'
        var body_end = body_start;
        while (depth > 0) {
            if (self.cur.kind == .eof or self.cur.kind == .unterminated) {
                self.incomplete_hit = true;
                return null;
            }
            if (self.isWord("{")) {
                depth += 1;
                _ = self.advance();
            } else if (self.isWord("}")) {
                depth -= 1;
                if (depth == 0) {
                    body_end = @intFromPtr(self.cur.text.ptr) - @intFromPtr(self.lex.src.ptr);
                    _ = self.advance();
                    break;
                }
                _ = self.advance();
            } else {
                _ = self.advance();
            }
        }
        const body_src = if (body_end >= body_start and body_end <= self.lex.src.len)
            self.lex.src[body_start..body_end]
        else
            &.{};
        const cmd = self.arena.create(Command) orelse return null;
        cmd.* = .{
            .kind = .func_def,
            .func_name = name,
            .func_body_src = body_src,
        };
        return cmd;
    }

    fn parseSimpleOrFunc(self: *Parser) ?*Command {
        if (self.cur.kind == .word and !self.isListTerminator()) {
            // Peek ahead for `name()` without disturbing state if not a function definition.
            const saved_lex = self.lex;
            const saved_cur = self.cur;
            const maybe_name = self.advance().text;
            if (self.cur.kind == .lparen) {
                _ = self.advance();
                if (self.cur.kind == .rparen) {
                    _ = self.advance();
                    return self.parseFuncBody(maybe_name);
                }
            }
            self.lex = saved_lex;
            self.cur = saved_cur;
        }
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
        return self.parseIfClause(true);
    }

    fn parseIfClause(self: *Parser, consume_fi: bool) ?*Command {
        _ = self.advance(); // 'if' or 'elif'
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
        if (self.isWord("elif")) {
            const elif_cmd = self.parseIfClause(false) orelse {
                var tc = cond_list;
                tc.deinit(self.arena);
                var tt = then_list;
                tt.deinit(self.arena);
                return null;
            };
            var el_list: List = .{};
            var el_pipe: Pipeline = .{};
            if (!el_pipe.cmds.append(self.arena, elif_cmd) or !el_list.entries.append(self.arena, .{ .pipeline = el_pipe, .op = .seq })) {
                elif_cmd.deinit(self.arena);
                self.arena.destroy(elif_cmd);
                el_pipe.deinit(self.arena);
                el_list.deinit(self.arena);
                var tc = cond_list;
                tc.deinit(self.arena);
                var tt = then_list;
                tt.deinit(self.arena);
                return null;
            }
            else_ptr = self.arena.create(List) orelse return null;
            else_ptr.?.* = el_list;
        } else if (self.isWord("else")) {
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
        if (consume_fi) {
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
        }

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
        var has_in = false;
        if (self.isWord("in")) {
            has_in = true;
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
        cmd.* = .{ .kind = .for_stmt, .for_var = var_name, .for_words = words, .for_has_in = has_in, .body = body_ptr };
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
                .redir_out, .redir_append, .redir_in, .redir_err, .redir_err_append, .redir_herestring => {
                    const rk: RedirKind = switch (self.cur.kind) {
                        .redir_out => .out_trunc,
                        .redir_append => .out_append,
                        .redir_in => .in_file,
                        .redir_err => .err_trunc,
                        .redir_err_append => .err_append,
                        .redir_herestring => .herestring,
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
                .redir_heredoc, .redir_heredoc_strip => {
                    const strip_tabs = self.cur.kind == .redir_heredoc_strip;
                    _ = self.advance();
                    if (self.cur.kind != .word) {
                        if (self.cur.kind == .eof) self.incomplete_hit = true else self.syntax_err = true;
                        cmd.deinit(self.arena);
                        self.arena.destroy(cmd);
                        return null;
                    }
                    const delim_raw = self.advance().text;
                    const quoted = (delim_raw.len >= 2 and
                        ((delim_raw[0] == '\'' and delim_raw[delim_raw.len - 1] == '\'') or
                            (delim_raw[0] == '"' and delim_raw[delim_raw.len - 1] == '"')));
                    const delim = if (quoted) delim_raw[1 .. delim_raw.len - 1] else delim_raw;

                    // Locate the body starting after the next newline (or after a prior heredoc on this line).
                    const scan_from = if (self.heredoc_resume_pos) |rp|
                        rp
                    else if (self.cur.kind == .newline)
                        self.lex.pos
                    else blk: {
                        const nl_rel = std.mem.indexOfScalar(u8, self.lex.src[self.lex.pos..], '\n') orelse {
                            self.incomplete_hit = true;
                            cmd.deinit(self.arena);
                            self.arena.destroy(cmd);
                            return null;
                        };
                        break :blk self.lex.pos + nl_rel + 1;
                    };

                    var line_start = scan_from;
                    var body_end: ?usize = null;
                    var next_resume: usize = self.lex.src.len;
                    while (line_start <= self.lex.src.len) {
                        const rem = self.lex.src[line_start..];
                        const nl_idx = std.mem.indexOfScalar(u8, rem, '\n');
                        const raw_line = if (nl_idx) |idx| rem[0..idx] else rem;
                        const clean_line = std.mem.trimEnd(u8, raw_line, "\r");
                        const cmp_line = if (strip_tabs) std.mem.trimStart(u8, clean_line, "\t") else clean_line;
                        if (std.mem.eql(u8, cmp_line, delim)) {
                            body_end = line_start;
                            next_resume = if (nl_idx) |idx| line_start + idx + 1 else self.lex.src.len;
                            break;
                        }
                        if (nl_idx) |idx| {
                            line_start += idx + 1;
                        } else {
                            break;
                        }
                    }
                    const end_pos = body_end orelse {
                        self.incomplete_hit = true;
                        cmd.deinit(self.arena);
                        self.arena.destroy(cmd);
                        return null;
                    };
                    self.heredoc_resume_pos = next_resume;
                    saw_any = true;
                    const rk: RedirKind = if (quoted) .heredoc_literal else .heredoc;
                    if (!cmd.simple.redirs.append(self.arena, .{ .kind = rk, .target = self.lex.src[scan_from..end_pos] })) {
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
