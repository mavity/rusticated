//! Zero-relocation POSIX/Bash lexer for the Hourglass Bash Frontend.
//! Preserves raw word spans (including quotes/expansions) for word expansion
//! and tracks unclosed quotes/continuations for incremental completeness checks.

const std = @import("std");

pub const TokenKind = enum(u8) {
    eof = 0,
    word,
    newline,
    semi, // ;
    dsemi, // ;;
    amp, // &
    pipe, // |
    and_if, // &&
    or_if, // ||
    lparen, // (
    rparen, // )
    redir_out, // >
    redir_append, // >>
    redir_in, // <
    redir_heredoc, // <<
    redir_heredoc_strip, // <<-
    redir_herestring, // <<<
    redir_err, // 2>
    redir_err_append, // 2>>
    redir_err_to_out, // 2>&1
    unterminated, // unclosed quote, $(), or trailing backslash
};

pub const Token = struct {
    kind: TokenKind,
    text: []const u8,
};

pub const Lexer = struct {
    src: []const u8,
    pos: usize = 0,

    pub fn init(src: []const u8) Lexer {
        return .{ .src = src };
    }

    fn skipSpaces(self: *Lexer) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r') {
                self.pos += 1;
            } else if (c == '\\' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '\n') {
                self.pos += 2; // line continuation
            } else if (c == '#') {
                while (self.pos < self.src.len and self.src[self.pos] != '\n') : (self.pos += 1) {}
            } else {
                break;
            }
        }
    }

    fn isMeta(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\r' or c == '\n' or
            c == ';' or c == '&' or c == '|' or c == '(' or c == ')' or
            c == '<' or c == '>';
    }

    pub fn next(self: *Lexer) Token {
        self.skipSpaces();
        if (self.pos >= self.src.len) return .{ .kind = .eof, .text = &.{} };

        const start = self.pos;
        const c = self.src[self.pos];

        if (c == '\n') {
            self.pos += 1;
            return .{ .kind = .newline, .text = self.src[start..self.pos] };
        }
        if (c == ';') {
            self.pos += 1;
            if (self.pos < self.src.len and self.src[self.pos] == ';') {
                self.pos += 1;
                return .{ .kind = .dsemi, .text = self.src[start..self.pos] };
            }
            return .{ .kind = .semi, .text = self.src[start..self.pos] };
        }
        if (c == '(') {
            self.pos += 1;
            return .{ .kind = .lparen, .text = self.src[start..self.pos] };
        }
        if (c == ')') {
            self.pos += 1;
            return .{ .kind = .rparen, .text = self.src[start..self.pos] };
        }
        if (c == '|') {
            self.pos += 1;
            if (self.pos < self.src.len and self.src[self.pos] == '|') {
                self.pos += 1;
                return .{ .kind = .or_if, .text = self.src[start..self.pos] };
            }
            return .{ .kind = .pipe, .text = self.src[start..self.pos] };
        }
        if (c == '&') {
            self.pos += 1;
            if (self.pos < self.src.len and self.src[self.pos] == '&') {
                self.pos += 1;
                return .{ .kind = .and_if, .text = self.src[start..self.pos] };
            }
            return .{ .kind = .amp, .text = self.src[start..self.pos] };
        }
        if (c == '>') {
            self.pos += 1;
            if (self.pos < self.src.len and self.src[self.pos] == '>') {
                self.pos += 1;
                return .{ .kind = .redir_append, .text = self.src[start..self.pos] };
            }
            return .{ .kind = .redir_out, .text = self.src[start..self.pos] };
        }
        if (c == '<') {
            self.pos += 1;
            if (self.pos < self.src.len and self.src[self.pos] == '<') {
                self.pos += 1;
                if (self.pos < self.src.len and self.src[self.pos] == '<') {
                    self.pos += 1;
                    return .{ .kind = .redir_herestring, .text = self.src[start..self.pos] };
                }
                if (self.pos < self.src.len and self.src[self.pos] == '-') {
                    self.pos += 1;
                    return .{ .kind = .redir_heredoc_strip, .text = self.src[start..self.pos] };
                }
                return .{ .kind = .redir_heredoc, .text = self.src[start..self.pos] };
            }
            return .{ .kind = .redir_in, .text = self.src[start..self.pos] };
        }
        if (c == '2' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '>') {
            if (self.pos + 3 < self.src.len and std.mem.eql(u8, self.src[self.pos .. self.pos + 4], "2>&1")) {
                self.pos += 4;
                return .{ .kind = .redir_err_to_out, .text = self.src[start..self.pos] };
            }
            if (self.pos + 2 < self.src.len and self.src[self.pos + 2] == '>') {
                self.pos += 3;
                return .{ .kind = .redir_err_append, .text = self.src[start..self.pos] };
            }
            self.pos += 2;
            return .{ .kind = .redir_err, .text = self.src[start..self.pos] };
        }

        // Scan a word (respecting single quotes, double quotes, backslashes, `$(...)`, and `${...}`).
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (isMeta(ch)) break;
            if (ch == '\\') {
                if (self.pos + 1 >= self.src.len) {
                    self.pos += 1;
                    return .{ .kind = .unterminated, .text = self.src[start..self.pos] };
                }
                self.pos += 2;
                continue;
            }
            if (ch == '\'') {
                self.pos += 1;
                while (self.pos < self.src.len and self.src[self.pos] != '\'') : (self.pos += 1) {}
                if (self.pos >= self.src.len) return .{ .kind = .unterminated, .text = self.src[start..self.pos] };
                self.pos += 1;
                continue;
            }
            if (ch == '"') {
                self.pos += 1;
                while (self.pos < self.src.len and self.src[self.pos] != '"') {
                    if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                        self.pos += 2;
                    } else if (self.src[self.pos] == '$' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '(') {
                        if (!self.skipParenSub()) return .{ .kind = .unterminated, .text = self.src[start..self.pos] };
                    } else {
                        self.pos += 1;
                    }
                }
                if (self.pos >= self.src.len) return .{ .kind = .unterminated, .text = self.src[start..self.pos] };
                self.pos += 1;
                continue;
            }
            if (ch == '$' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '(') {
                if (!self.skipParenSub()) return .{ .kind = .unterminated, .text = self.src[start..self.pos] };
                continue;
            }
            if (ch == '$' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '{') {
                if (!self.skipBraceSub()) return .{ .kind = .unterminated, .text = self.src[start..self.pos] };
                continue;
            }
            self.pos += 1;
        }
        return .{ .kind = .word, .text = self.src[start..self.pos] };
    }

    /// Skips `$(...)` or `$((...))` starting at `$`. Returns false if unclosed.
    fn skipParenSub(self: *Lexer) bool {
        self.pos += 2; // skip "$("
        var depth: u32 = 1;
        while (self.pos < self.src.len and depth > 0) {
            const c = self.src[self.pos];
            if (c == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 2;
                continue;
            }
            if (c == '\'') {
                self.pos += 1;
                while (self.pos < self.src.len and self.src[self.pos] != '\'') : (self.pos += 1) {}
                if (self.pos >= self.src.len) return false;
                self.pos += 1;
                continue;
            }
            if (c == '"') {
                self.pos += 1;
                while (self.pos < self.src.len and self.src[self.pos] != '"') {
                    if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) self.pos += 2 else self.pos += 1;
                }
                if (self.pos >= self.src.len) return false;
                self.pos += 1;
                continue;
            }
            if (c == '(') depth += 1 else if (c == ')') depth -= 1;
            self.pos += 1;
        }
        return depth == 0;
    }

    /// Skips `${...}` starting at `$`. Returns false if unclosed.
    fn skipBraceSub(self: *Lexer) bool {
        self.pos += 2; // skip "${"
        var depth: u32 = 1;
        while (self.pos < self.src.len and depth > 0) {
            const c = self.src[self.pos];
            if (c == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 2;
                continue;
            }
            if (c == '{') depth += 1 else if (c == '}') depth -= 1;
            self.pos += 1;
        }
        return depth == 0;
    }
};

test "Bash Lexer tokenizes pipelines, quotes, command substitutions, and detects unclosed quotes" {
    var l = Lexer.init("echo \"hello $(echo world)\" | tr a-z A-Z && echo ok\n");
    try std.testing.expectEqualStrings("echo", l.next().text);
    try std.testing.expectEqualStrings("\"hello $(echo world)\"", l.next().text);
    try std.testing.expectEqual(TokenKind.pipe, l.next().kind);
    try std.testing.expectEqualStrings("tr", l.next().text);
    try std.testing.expectEqualStrings("a-z", l.next().text);
    try std.testing.expectEqualStrings("A-Z", l.next().text);
    try std.testing.expectEqual(TokenKind.and_if, l.next().kind);
    try std.testing.expectEqualStrings("echo", l.next().text);
    try std.testing.expectEqualStrings("ok", l.next().text);
    try std.testing.expectEqual(TokenKind.newline, l.next().kind);
    try std.testing.expectEqual(TokenKind.eof, l.next().kind);

    var l2 = Lexer.init("echo \"unclosed");
    try std.testing.expectEqual(TokenKind.word, l2.next().kind);
    try std.testing.expectEqual(TokenKind.unterminated, l2.next().kind);
}
