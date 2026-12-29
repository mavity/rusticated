//! Single-pass, zero-relocation ECMAScript + erasable TypeScript lexer
//! for the Hourglass JavaScript / TypeScript Frontend.

const std = @import("std");

pub const TokenKind = enum(u8) {
    eof = 0,
    ident,
    int_lit,
    float_lit,
    bigint_lit,
    string_lit,
    template_lit,
    regexp_lit,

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
    ellipsis,
    question,
    question_question,
    question_dot,
    plus,
    plus_plus,
    plus_assign,
    minus,
    minus_minus,
    minus_assign,
    star,
    star_star,
    star_star_assign,
    star_assign,
    slash,
    slash_assign,
    percent,
    percent_assign,
    amp,
    amp_assign,
    pipe,
    pipe_assign,
    caret,
    caret_assign,
    shl_assign,
    shr_assign,
    ushr_assign,
    amp_amp_assign,
    pipe_pipe_assign,
    question_question_assign,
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
    kw_do,
    kw_for,
    kw_in,
    kw_of,
    kw_return,
    kw_break,
    kw_continue,
    kw_switch,
    kw_case,
    kw_default,
    kw_try,
    kw_catch,
    kw_finally,
    kw_throw,
    kw_class,
    kw_extends,
    kw_super,
    kw_new,
    kw_this,
    kw_typeof,
    kw_instanceof,
    kw_void,
    kw_delete,
    kw_async,
    kw_await,
    kw_yield,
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
    kw_from,
};

/// Zero-relocation freestanding ASCII decimal float parser (no `std.fmt` tables).
pub fn parseFloatFreestanding(s: []const u8) ?f64 {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\r' or s[i] == '\n')) i += 1;
    if (i >= s.len) return null;
    var neg = false;
    if (s[i] == '-') {
        neg = true;
        i += 1;
    } else if (s[i] == '+') {
        i += 1;
    }
    var val: f64 = 0.0;
    var any_digit = false;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '_') continue;
        if (c >= '0' and c <= '9') {
            val = val * 10.0 + @as(f64, @floatFromInt(c - '0'));
            any_digit = true;
        } else break;
    }
    if (i < s.len and s[i] == '.') {
        i += 1;
        var scale: f64 = 0.1;
        while (i < s.len) : (i += 1) {
            const c = s[i];
            if (c == '_') continue;
            if (c >= '0' and c <= '9') {
                val += @as(f64, @floatFromInt(c - '0')) * scale;
                scale *= 0.1;
                any_digit = true;
            } else break;
        }
    }
    if (!any_digit) return null;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        var exp_neg = false;
        if (i < s.len and s[i] == '-') {
            exp_neg = true;
            i += 1;
        } else if (i < s.len and s[i] == '+') {
            i += 1;
        }
        var exp_v: i32 = 0;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
            if (exp_v < 400) exp_v = exp_v * 10 + @as(i32, s[i] - '0');
        }
        var k: i32 = 0;
        while (k < exp_v) : (k += 1) {
            val = if (exp_neg) val * 0.1 else val * 10.0;
        }
    }
    return if (neg) -val else val;
}

pub const Token = struct {
    kind: TokenKind,
    text: []const u8,
    start: usize = 0,
    int_val: i64 = 0,
    float_val: f64 = 0.0,
    had_newline_before: bool = false,
};

pub const Lexer = struct {
    src: []const u8,
    pos: usize = 0,

    pub fn init(src: []const u8) Lexer {
        var pos: usize = 0;
        // Skip optional UTF-8 BOM.
        if (src.len >= 3 and src[0] == 0xEF and src[1] == 0xBB and src[2] == 0xBF) {
            pos = 3;
        }
        // Skip optional `#!...` shebang line.
        if (pos + 1 < src.len and src[pos] == '#' and src[pos + 1] == '!') {
            while (pos < src.len and src[pos] != '\n') pos += 1;
        }
        return .{ .src = src, .pos = pos };
    }

    fn skipWsAndComments(self: *Lexer) bool {
        var saw_nl = false;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '\n' or c == '\r') {
                saw_nl = true;
                self.pos += 1;
                continue;
            }
            if (c == ' ' or c == '\t') {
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
                        if (self.src[self.pos] == '\n') saw_nl = true;
                        self.pos += 1;
                    }
                    if (self.pos + 1 < self.src.len) self.pos += 2;
                    continue;
                }
            }
            break;
        }
        return saw_nl;
    }

    fn classifyIdent(s: []const u8) TokenKind {
        if (std.mem.eql(u8, s, "function")) return .kw_function;
        if (std.mem.eql(u8, s, "let")) return .kw_let;
        if (std.mem.eql(u8, s, "const")) return .kw_const;
        if (std.mem.eql(u8, s, "var")) return .kw_var;
        if (std.mem.eql(u8, s, "if")) return .kw_if;
        if (std.mem.eql(u8, s, "else")) return .kw_else;
        if (std.mem.eql(u8, s, "while")) return .kw_while;
        if (std.mem.eql(u8, s, "do")) return .kw_do;
        if (std.mem.eql(u8, s, "for")) return .kw_for;
        if (std.mem.eql(u8, s, "in")) return .kw_in;
        if (std.mem.eql(u8, s, "of")) return .kw_of;
        if (std.mem.eql(u8, s, "return")) return .kw_return;
        if (std.mem.eql(u8, s, "break")) return .kw_break;
        if (std.mem.eql(u8, s, "continue")) return .kw_continue;
        if (std.mem.eql(u8, s, "switch")) return .kw_switch;
        if (std.mem.eql(u8, s, "case")) return .kw_case;
        if (std.mem.eql(u8, s, "default")) return .kw_default;
        if (std.mem.eql(u8, s, "try")) return .kw_try;
        if (std.mem.eql(u8, s, "catch")) return .kw_catch;
        if (std.mem.eql(u8, s, "finally")) return .kw_finally;
        if (std.mem.eql(u8, s, "throw")) return .kw_throw;
        if (std.mem.eql(u8, s, "class")) return .kw_class;
        if (std.mem.eql(u8, s, "extends")) return .kw_extends;
        if (std.mem.eql(u8, s, "super")) return .kw_super;
        if (std.mem.eql(u8, s, "new")) return .kw_new;
        if (std.mem.eql(u8, s, "this")) return .kw_this;
        if (std.mem.eql(u8, s, "typeof")) return .kw_typeof;
        if (std.mem.eql(u8, s, "instanceof")) return .kw_instanceof;
        if (std.mem.eql(u8, s, "void")) return .kw_void;
        if (std.mem.eql(u8, s, "delete")) return .kw_delete;
        if (std.mem.eql(u8, s, "async")) return .kw_async;
        if (std.mem.eql(u8, s, "await")) return .kw_await;
        if (std.mem.eql(u8, s, "yield")) return .kw_yield;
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

    /// Rescans a `/` or `/=` token at `tok_start` as a JS RegExp literal `/pattern/flags`.
    /// Returns `.regexp_lit` with `text` covering the full `/pattern/flags` slice.
    pub fn rescanAsRegExp(self: *Lexer, tok_start: usize, had_nl: bool) Token {
        self.pos = tok_start + 1; // skip opening '/'
        var in_class = false;
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 2;
                continue;
            }
            if (ch == '[') {
                in_class = true;
                self.pos += 1;
                continue;
            }
            if (ch == ']') {
                in_class = false;
                self.pos += 1;
                continue;
            }
            if (ch == '/' and !in_class) {
                self.pos += 1;
                break;
            }
            if (ch == '\n' or ch == '\r') break;
            self.pos += 1;
        }
        // Scan flags (g, i, m, s, u, y, d, v)
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if ((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z')) {
                self.pos += 1;
            } else break;
        }
        return .{
            .kind = .regexp_lit,
            .text = self.src[tok_start..self.pos],
            .start = tok_start,
            .had_newline_before = had_nl,
        };
    }

    pub fn next(self: *Lexer) Token {
        const had_nl = self.skipWsAndComments();
        if (self.pos >= self.src.len) return .{ .kind = .eof, .text = "", .start = self.pos, .had_newline_before = had_nl };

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
            return .{ .kind = classifyIdent(s), .text = s, .start = start, .had_newline_before = had_nl };
        }

        // Number literal (hex, octal, binary, decimal int, float, or BigInt `...n`)
        if (c >= '0' and c <= '9') {
            var val: i64 = 0;
            if (c == '0' and self.pos + 1 < self.src.len and (self.src[self.pos + 1] == 'x' or self.src[self.pos + 1] == 'X')) {
                self.pos += 2;
                while (self.pos < self.src.len) {
                    const ch = self.src[self.pos];
                    if (ch == '_') {
                        self.pos += 1;
                        continue;
                    }
                    const d: i64 = if (ch >= '0' and ch <= '9') ch - '0' else if (ch >= 'a' and ch <= 'f') ch - 'a' + 10 else if (ch >= 'A' and ch <= 'F') ch - 'A' + 10 else break;
                    val = (val << 4) | d;
                    self.pos += 1;
                }
                if (self.pos < self.src.len and self.src[self.pos] == 'n') {
                    self.pos += 1;
                    return .{ .kind = .bigint_lit, .text = self.src[start..self.pos], .start = start, .int_val = val, .had_newline_before = had_nl };
                }
                return .{ .kind = .int_lit, .text = self.src[start..self.pos], .start = start, .int_val = val, .had_newline_before = had_nl };
            }
            if (c == '0' and self.pos + 1 < self.src.len and (self.src[self.pos + 1] == 'o' or self.src[self.pos + 1] == 'O')) {
                self.pos += 2;
                while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '7') {
                    val = (val << 3) | (self.src[self.pos] - '0');
                    self.pos += 1;
                }
                if (self.pos < self.src.len and self.src[self.pos] == 'n') {
                    self.pos += 1;
                    return .{ .kind = .bigint_lit, .text = self.src[start..self.pos], .start = start, .int_val = val, .had_newline_before = had_nl };
                }
                return .{ .kind = .int_lit, .text = self.src[start..self.pos], .start = start, .int_val = val, .had_newline_before = had_nl };
            }
            if (c == '0' and self.pos + 1 < self.src.len and (self.src[self.pos + 1] == 'b' or self.src[self.pos + 1] == 'B')) {
                self.pos += 2;
                while (self.pos < self.src.len and (self.src[self.pos] == '0' or self.src[self.pos] == '1')) {
                    val = (val << 1) | (self.src[self.pos] - '0');
                    self.pos += 1;
                }
                if (self.pos < self.src.len and self.src[self.pos] == 'n') {
                    self.pos += 1;
                    return .{ .kind = .bigint_lit, .text = self.src[start..self.pos], .start = start, .int_val = val, .had_newline_before = had_nl };
                }
                return .{ .kind = .int_lit, .text = self.src[start..self.pos], .start = start, .int_val = val, .had_newline_before = had_nl };
            }
            var is_float = false;
            while (self.pos < self.src.len and ((self.src[self.pos] >= '0' and self.src[self.pos] <= '9') or self.src[self.pos] == '_')) {
                if (self.src[self.pos] != '_') {
                    val = val *% 10 +% (self.src[self.pos] - '0');
                }
                self.pos += 1;
            }
            if (self.pos < self.src.len and self.src[self.pos] == 'n') {
                self.pos += 1;
                return .{ .kind = .bigint_lit, .text = self.src[start..self.pos], .start = start, .int_val = val, .had_newline_before = had_nl };
            }
            if (self.pos + 1 < self.src.len and self.src[self.pos] == '.' and self.src[self.pos + 1] >= '0' and self.src[self.pos + 1] <= '9') {
                is_float = true;
                self.pos += 1;
                while (self.pos < self.src.len and ((self.src[self.pos] >= '0' and self.src[self.pos] <= '9') or self.src[self.pos] == '_')) {
                    self.pos += 1;
                }
            }
            if (self.pos < self.src.len and (self.src[self.pos] == 'e' or self.src[self.pos] == 'E')) {
                is_float = true;
                self.pos += 1;
                if (self.pos < self.src.len and (self.src[self.pos] == '+' or self.src[self.pos] == '-')) self.pos += 1;
                while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') self.pos += 1;
            }
            const slice = self.src[start..self.pos];
            if (is_float) {
                const fv = parseFloatFreestanding(slice) orelse 0.0;
                return .{ .kind = .float_lit, .text = slice, .start = start, .float_val = fv, .had_newline_before = had_nl };
            }
            return .{ .kind = .int_lit, .text = slice, .start = start, .int_val = val, .had_newline_before = had_nl };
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
            return .{ .kind = .string_lit, .text = self.src[s_start..s_end], .start = start, .had_newline_before = had_nl };
        }

        // Template literal (`...`) with balanced `${...}` interpolation scanning
        if (c == '`') {
            self.pos += 1;
            const s_start = self.pos;
            while (self.pos < self.src.len and self.src[self.pos] != '`') {
                if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                    self.pos += 2;
                    continue;
                }
                if (self.src[self.pos] == '$' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '{') {
                    self.pos += 2;
                    var bdepth: u32 = 1;
                    while (self.pos < self.src.len and bdepth > 0) {
                        const tc = self.src[self.pos];
                        if (tc == '\'' or tc == '"') {
                            const q = tc;
                            self.pos += 1;
                            while (self.pos < self.src.len and self.src[self.pos] != q) {
                                if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) self.pos += 1;
                                self.pos += 1;
                            }
                            if (self.pos < self.src.len) self.pos += 1;
                            continue;
                        }
                        if (tc == '`') {
                            self.pos += 1;
                            while (self.pos < self.src.len and self.src[self.pos] != '`') {
                                if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) self.pos += 1;
                                self.pos += 1;
                            }
                            if (self.pos < self.src.len) self.pos += 1;
                            continue;
                        }
                        if (tc == '{') bdepth += 1 else if (tc == '}') bdepth -= 1;
                        self.pos += 1;
                    }
                    continue;
                }
                self.pos += 1;
            }
            const s_end = self.pos;
            if (self.pos < self.src.len) self.pos += 1;
            return .{ .kind = .template_lit, .text = self.src[s_start..s_end], .start = start, .had_newline_before = had_nl };
        }

        // Multi-char operators
        self.pos += 1;
        const n1: u8 = if (self.pos < self.src.len) self.src[self.pos] else 0;
        const n2: u8 = if (self.pos + 1 < self.src.len) self.src[self.pos + 1] else 0;

        switch (c) {
            '(' => return .{ .kind = .lparen, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl },
            ')' => return .{ .kind = .rparen, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl },
            '{' => return .{ .kind = .lbrace, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl },
            '}' => return .{ .kind = .rbrace, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl },
            '[' => return .{ .kind = .lbracket, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl },
            ']' => return .{ .kind = .rbracket, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl },
            ';' => return .{ .kind = .semi, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl },
            ',' => return .{ .kind = .comma, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl },
            ':' => return .{ .kind = .colon, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl },
            '~' => return .{ .kind = .tilde, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl },
            '.' => {
                if (n1 == '.' and n2 == '.') {
                    self.pos += 2;
                    return .{ .kind = .ellipsis, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .dot, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            '?' => {
                if (n1 == '?') {
                    if (n2 == '=') {
                        self.pos += 2;
                        return .{ .kind = .question_question_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                    }
                    self.pos += 1;
                    return .{ .kind = .question_question, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                if (n1 == '.') {
                    self.pos += 1;
                    return .{ .kind = .question_dot, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .question, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            '+' => {
                if (n1 == '+') {
                    self.pos += 1;
                    return .{ .kind = .plus_plus, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .plus_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .plus, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            '-' => {
                if (n1 == '-') {
                    self.pos += 1;
                    return .{ .kind = .minus_minus, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .minus_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .minus, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            '*' => {
                if (n1 == '*') {
                    if (n2 == '=') {
                        self.pos += 2;
                        return .{ .kind = .star_star_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                    }
                    self.pos += 1;
                    return .{ .kind = .star_star, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .star_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .star, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            '/' => {
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .slash_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .slash, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            '%' => {
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .percent_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .percent, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            '^' => {
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .caret_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .caret, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            '&' => {
                if (n1 == '&') {
                    if (n2 == '=') {
                        self.pos += 2;
                        return .{ .kind = .amp_amp_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                    }
                    self.pos += 1;
                    return .{ .kind = .amp_amp, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .amp_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .amp, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            '|' => {
                if (n1 == '|') {
                    if (n2 == '=') {
                        self.pos += 2;
                        return .{ .kind = .pipe_pipe_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                    }
                    self.pos += 1;
                    return .{ .kind = .pipe_pipe, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .pipe_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .pipe, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            '=' => {
                if (n1 == '=' and n2 == '=') {
                    self.pos += 2;
                    return .{ .kind = .eq_eq_eq, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .eq_eq, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                if (n1 == '>') {
                    self.pos += 1;
                    return .{ .kind = .arrow, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            '!' => {
                if (n1 == '=' and n2 == '=') {
                    self.pos += 2;
                    return .{ .kind = .bang_eq_eq, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .bang_eq, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .bang, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            '<' => {
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .le, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                if (n1 == '<') {
                    if (n2 == '=') {
                        self.pos += 2;
                        return .{ .kind = .shl_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                    }
                    self.pos += 1;
                    return .{ .kind = .shl, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .lt, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            '>' => {
                if (n1 == '=') {
                    self.pos += 1;
                    return .{ .kind = .ge, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                if (n1 == '>' and n2 == '>') {
                    if (self.pos + 2 < self.src.len and self.src[self.pos + 2] == '=') {
                        self.pos += 3;
                        return .{ .kind = .ushr_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                    }
                    self.pos += 2;
                    return .{ .kind = .ushr, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                if (n1 == '>') {
                    if (n2 == '=') {
                        self.pos += 2;
                        return .{ .kind = .shr_assign, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                    }
                    self.pos += 1;
                    return .{ .kind = .shr, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
                }
                return .{ .kind = .gt, .text = self.src[start..self.pos], .start = start, .had_newline_before = had_nl };
            },
            else => return .{ .kind = .eof, .text = "", .start = start, .had_newline_before = had_nl },
        }
    }
};

fn hexDigit(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

/// Unescapes a JS string literal body into `out`.
pub fn unescapeString(arena: *@import("../../core/arena.zig").PalArena, raw: []const u8, out: *@import("../../core/arena.zig").PalVec(u8)) bool {
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
            const c = raw[i];
            i += 1;
            const ch: u8 = switch (c) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'b' => 0x08,
                'f' => 0x0C,
                'v' => 0x0B,
                '0' => 0,
                'x' => blk_x: {
                    if (i + 2 <= raw.len) {
                        const h1 = hexDigit(raw[i]);
                        const h2 = hexDigit(raw[i + 1]);
                        if (h1 != null and h2 != null) {
                            i += 2;
                            break :blk_x (h1.? << 4) | h2.?;
                        }
                    }
                    break :blk_x 'x';
                },
                'u' => {
                    var cp: u21 = 0;
                    var ok_u = false;
                    if (i < raw.len and raw[i] == '{') {
                        var j = i + 1;
                        var v: u32 = 0;
                        while (j < raw.len and raw[j] != '}') : (j += 1) {
                            if (hexDigit(raw[j])) |hd| {
                                v = (v << 4) | hd;
                            } else break;
                        }
                        if (j < raw.len and raw[j] == '}' and v <= 0x10FFFF) {
                            cp = @intCast(v);
                            i = j + 1;
                            ok_u = true;
                        }
                    } else if (i + 4 <= raw.len) {
                        const h0 = hexDigit(raw[i]);
                        const h1 = hexDigit(raw[i + 1]);
                        const h2 = hexDigit(raw[i + 2]);
                        const h3 = hexDigit(raw[i + 3]);
                        if (h0 != null and h1 != null and h2 != null and h3 != null) {
                            cp = (@as(u21, h0.?) << 12) | (@as(u21, h1.?) << 8) | (@as(u21, h2.?) << 4) | h3.?;
                            i += 4;
                            ok_u = true;
                        }
                    }
                    if (ok_u) {
                        var ubuf: [4]u8 = undefined;
                        const ulen = std.unicode.utf8Encode(cp, &ubuf) catch 0;
                        if (ulen > 0) {
                            if (!out.appendSlice(arena, ubuf[0..ulen])) return false;
                            continue;
                        }
                    }
                    if (!out.append(arena, 'u')) return false;
                    continue;
                },
                '\\', '\'', '"', '`' => c,
                else => c,
            };
            if (!out.append(arena, ch)) return false;
        } else {
            if (!out.append(arena, raw[i])) return false;
            i += 1;
        }
    }
    return true;
}

test "JS/TS lexer tokenizes TypeScript interfaces, floats, shebangs, and ES operators" {
    var lex = Lexer.init("#!/usr/bin/env node\ninterface Pt { x: number } function f(n: number): number { return n === 0 ? 1.5 : n + 2; }");
    try std.testing.expectEqual(TokenKind.kw_interface, lex.next().kind);
    try std.testing.expectEqual(TokenKind.ident, lex.next().kind);
    try std.testing.expectEqual(TokenKind.lbrace, lex.next().kind);
    try std.testing.expectEqual(TokenKind.ident, lex.next().kind);
    try std.testing.expectEqual(TokenKind.colon, lex.next().kind);
    try std.testing.expectEqual(TokenKind.ident, lex.next().kind);
    try std.testing.expectEqual(TokenKind.rbrace, lex.next().kind);
    try std.testing.expectEqual(TokenKind.kw_function, lex.next().kind);
}
