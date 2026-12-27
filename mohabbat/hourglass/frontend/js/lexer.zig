//! Single-pass, zero-relocation ECMAScript + erasable TypeScript lexer
//! for the Hourglass JavaScript / TypeScript Frontend.

const std = @import("std");

pub const TokenKind = enum(u8) {
    eof = 0,
    ident,
    int_lit,
    string_lit,

    // Punctuation & operators
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    semi,
    comma,
    colon,
    dot,
    question,
    plus,
    minus,
    star,
    slash,
    percent,
    amp,
    pipe,
    caret,
    bang,
    tilde,
    assign,
    eq_eq,
    eq_eq_eq,
    bang_eq,
    bang_eq_eq,
    lt,
    le,
    gt,
    ge,
    shl,
    shr,
    ushr,
    amp_amp,
    pipe_pipe,
    arrow,

    // JS & erasable TS keywords
    kw_function,
    kw_let,
    kw_const,
    kw_var,
    kw_if,
    kw_else,
    kw_while,
    kw_for,
    kw_return,
    kw_true,
    kw_false,
    kw_null,
    kw_undefined,
    kw_interface,
    kw_type,
    kw_as,
    kw_satisfies,
    kw_export,
    kw_import,
};

pub const Token = struct {
    kind: TokenKind,
    text: []const u8,
    int_val: i64 = 0,
};

pub const Lexer = struct {
    src: []const u8,
    pos: usize = 0,

    pub fn init(src: []const u8) Lexer {
        return .{ .src = src };
    }

    fn skipWsAndComments(self: *Lexer) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
                self.pos += 1;
                continue;
            }
            if (c == '/' and self.pos + 1 < self.src.len) {
                if (self.src[self.pos + 1] == '/') {
                    self.pos += 2;
                    while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
                    continue;
                }
                if (self.src[self.pos + 1] == '*') {
                    self.pos += 2;
                    while (self.pos + 1 < self.src.len and !(self.src[self.pos] == '*' and self.src[self.pos + 1] == '/')) {
                        self.pos += 1;
                    }
                    if (self.pos + 1 < self.src.len) self.pos += 2;
                    continue;
                }
            }
            break;
        }
    }

    fn classifyIdent(s: []const u8) TokenKind {
        if (std.mem.eql(u8, s, "function")) return .kw_function;
        if (std.mem.eql(u8, s, "let")) return .kw_let;
        if (std.mem.eql(u8, s, "const")) return .kw_const;
        if (std.mem.eql(u8, s, "var")) return .kw_var;
        if (std.mem.eql(u8, s, "if")) return .kw_if;
        if (std.mem.eql(u8, s, "else")) return .kw_else;
        if (std.mem.eql(u8, s, "while")) return .kw_while;
        if (std.mem.eql(u8, s, "for")) return .kw_for;
        if (std.mem.eql(u8, s, "return")) return .kw_return;
        if (std.mem.eql(u8, s, "true")) return .kw_true;
        if (std.mem.eql(u8, s, "false")) return .kw_false;
        if (std.mem.eql(u8, s, "null")) return .kw_null;
        if (std.mem.eql(u8, s, "undefined")) return .kw_undefined;
        if (std.mem.eql(u8, s, "interface")) return .kw_interface;
        if (std.mem.eql(u8, s, "type")) return .kw_type;
        if (std.mem.eql(u8, s, "as")) return .kw_as;
        if (std.mem.eql(u8, s, "satisfies")) return .kw_satisfies;
        if (std.mem.eql(u8, s, "export")) return .kw_export;
        if (std.mem.eql(u8, s, "import")) return .kw_import;
        return .ident;
    }

    pub fn next(self: *Lexer) Token {
        self.skipWsAndComments();
        if (self.pos >= self.src.len) return .{ .kind = .eof, .text = "" };

        const start = self.pos;
        const c = self.src[self.pos];

        // Identifier / keyword
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$') {
            self.pos += 1;
            while (self.pos < self.src.len) {
                const ch = self.src[self.pos];
                if ((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '$') {
                    self.pos += 1;
                } else break;
            }
            const s = self.src[start..self.pos];
            return .{ .kind = classifyIdent(s), .text = s };
        }

        // Integer literal (decimal / hex)
        if (c >= '0' and c <= '9') {
            var val: i64 = 0;
            if (c == '0' and self.pos + 1 < self.src.len and (self.src[self.pos + 1] == 'x' or self.src[self.pos + 1] == 'X')) {
                self.pos += 2;
                while (self.pos < self.src.len) {
                    const ch = self.src[self.pos];
                    const d: i64 = if (ch >= '0' and ch <= '9') ch - '0' else if (ch >= 'a' and ch <= 'f') ch - 'a' + 10 else if (ch >= 'A' and ch <= 'F') ch - 'A' + 10 else break;
                    val = (val << 4) | d;
                    self.pos += 1;
                }
            } else {
                while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') {
                    val = val *% 10 +% (self.src[self.pos] - '0');
                    self.pos += 1;
                }
            }
            return .{ .kind = .int_lit, .text = self.src[start..self.pos], .int_val = val };
        }

        // String literal ('...' or "...")
        if (c == '\'' or c == '"') {
            const quote = c;
            self.pos += 1;
            const s_start = self.pos;
            while (self.pos < self.src.len and self.src[self.pos] != quote) {
                if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) self.pos += 1;
                self.pos += 1;
            }
            const s_end = self.pos;
            if (self.pos < self.src.len) self.pos += 1;
            return .{ .kind = .string_lit, .text = self.src[s_start..s_end] };
        }

        // Multi-char operators
        self.pos += 1;
        const n1: u8 = if (self.pos < self.src.len) self.src[self.pos] else 0;
        const n2: u8 = if (self.pos + 1 < self.src.len) self.src[self.pos + 1] else 0;

        switch (c) {
            '(' => return .{ .kind = .lparen, .text = self.src[start..self.pos] },
            ')' => return .{ .kind = .rparen, .text = self.src[start..self.pos] },
            '{' => return .{ .kind = .lbrace, .text = self.src[start..self.pos] },
            '}' => return .{ .kind = .rbrace, .text = self.src[start..self.pos] },
            '[' => return .{ .kind = .lbracket, .text = self.src[start..self.pos] },
            ']' => return .{ .kind = .rbracket, .text = self.src[start..self.pos] },
            ';' => return .{ .kind = .semi, .text = self.src[start..self.pos] },
            ',' => return .{ .kind = .comma, .text = self.src[start..self.pos] },
            ':' => return .{ .kind = .colon, .text = self.src[start..self.pos] },
            '.' => return .{ .kind = .dot, .text = self.src[start..self.pos] },
            '?' => return .{ .kind = .question, .text = self.src[start..self.pos] },
            '+' => return .{ .kind = .plus, .text = self.src[start..self.pos] },
            '-' => return .{ .kind = .minus, .text = self.src[start..self.pos] },
            '*' => return .{ .kind = .star, .text = self.src[start..self.pos] },
            '/' => return .{ .kind = .slash, .text = self.src[start..self.pos] },
            '%' => return .{ .kind = .percent, .text = self.src[start..self.pos] },
            '^' => return .{ .kind = .caret, .text = self.src[start..self.pos] },
            '~' => return .{ .kind = .tilde, .text = self.src[start..self.pos] },
            '&' => {
                if (n1 == '&') {
                    self.pos += 1;
                    return .{ .kind = .amp_amp, .text = self.src[start..self.pos] };
                }
                return .{ .kind = .amp, .text = self.src[start..self.pos] };
            },
            '|' => {
                if (n1 == '|') {
                    self.pos += 1;
                    return .{ .kind = .pipe_pipe, .text = self.src[start..self.pos] };
                }
                return .{ .kind = .pipe, .text = self.src[start..self.pos] };
            },
            '=' => {
                if (n1 == '=' and n2 == '=') {
                    self.pos += 2;
                    return .{ .kind = .eq_eq_eq, .text = self.src[start..self.pos] };
                }
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .eq_eq, .text = self.src[start..self.pos] };
                }
                if (n1 == '>') {
                    self.pos += 1;
                    return .{ .kind = .arrow, .text = self.src[start..self.pos] };
                }
                return .{ .kind = .assign, .text = self.src[start..self.pos] };
            },
            '!' => {
                if (n1 == '=' and n2 == '=') {
                    self.pos += 2;
                    return .{ .kind = .bang_eq_eq, .text = self.src[start..self.pos] };
                }
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .bang_eq, .text = self.src[start..self.pos] };
                }
                return .{ .kind = .bang, .text = self.src[start..self.pos] };
            },
            '<' => {
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .le, .text = self.src[start..self.pos] };
                }
                if (n1 == '<') {
                    self.pos += 1;
                    return .{ .kind = .shl, .text = self.src[start..self.pos] };
                }
                return .{ .kind = .lt, .text = self.src[start..self.pos] };
            },
            '>' => {
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .ge, .text = self.src[start..self.pos] };
                }
                if (n1 == '>' and n2 == '>') {
                    self.pos += 2;
                    return .{ .kind = .ushr, .text = self.src[start..self.pos] };
                }
                if (n1 == '>') {
                    self.pos += 1;
                    return .{ .kind = .shr, .text = self.src[start..self.pos] };
                }
                return .{ .kind = .gt, .text = self.src[start..self.pos] };
            },
            else => return .{ .kind = .eof, .text = "" },
        }
    }
};

test "JS/TS lexer tokenizes TypeScript interfaces, annotations, and JS operators" {
    var lex = Lexer.init("interface Pt { x: number } function f(n: number): number { return n === 0 ? 1 : n + 2; }");
    try std.testing.expectEqual(TokenKind.kw_interface, lex.next().kind);
    try std.testing.expectEqual(TokenKind.ident, lex.next().kind);
    try std.testing.expectEqual(TokenKind.lbrace, lex.next().kind);
    try std.testing.expectEqual(TokenKind.ident, lex.next().kind);
    try std.testing.expectEqual(TokenKind.colon, lex.next().kind);
    try std.testing.expectEqual(TokenKind.ident, lex.next().kind);
    try std.testing.expectEqual(TokenKind.rbrace, lex.next().kind);
    try std.testing.expectEqual(TokenKind.kw_function, lex.next().kind);
}
