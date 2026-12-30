//! Zero-relocation single-pass decoder for the `BSH1` flat binary AST wire format
//! produced by `brush_bridge` (`brush-parser`).
//! All string slices point directly into the caller-owned `BSH1` byte buffer.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const parser_mod = @import("parser.zig");

pub const STATUS_COMPLETE: u32 = 0;
pub const STATUS_EMPTY: u32 = 1;
pub const STATUS_INCOMPLETE: u32 = 2;
pub const STATUS_SYNTAX_ERROR: u32 = 3;
pub const STATUS_INTERNAL_ERROR: u32 = 4;

const WireReader = struct {
    buf: []const u8,
    pos: usize = 0,

    fn readU8(self: *WireReader) ?u8 {
        if (self.pos >= self.buf.len) return null;
        const v = self.buf[self.pos];
        self.pos += 1;
        return v;
    }

    fn readU32(self: *WireReader) ?u32 {
        if (self.pos + 4 > self.buf.len) return null;
        const v = std.mem.readInt(u32, self.buf[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    fn readStr(self: *WireReader) ?[]const u8 {
        const len = self.readU32() orelse return null;
        if (self.pos + len > self.buf.len) return null;
        const s = self.buf[self.pos .. self.pos + len];
        self.pos += len;
        return s;
    }
};

fn decodeList(arena: *arena_mod.PalArena, r: *WireReader, depth: u32) ?parser_mod.List {
    if (depth > 128) return null;
    const count = r.readU32() orelse return null;
    var list: parser_mod.List = .{};
    errdefer list.deinit(arena);

    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const op_b = r.readU8() orelse {
            list.deinit(arena);
            return null;
        };
        const op: parser_mod.ListOp = switch (op_b) {
            0 => .seq,
            1 => .and_if,
            2 => .or_if,
            3 => .bg,
            else => {
                list.deinit(arena);
                return null;
            },
        };
        var pipe = decodePipeline(arena, r, depth + 1) orelse {
            list.deinit(arena);
            return null;
        };
        if (!list.entries.append(arena, .{ .pipeline = pipe, .op = op })) {
            pipe.deinit(arena);
            list.deinit(arena);
            return null;
        }
    }
    return list;
}

fn decodeOptListPtr(arena: *arena_mod.PalArena, r: *WireReader, depth: u32) ?*parser_mod.List {
    var lst = decodeList(arena, r, depth + 1) orelse return null;
    const ptr = arena.create(parser_mod.List) orelse {
        lst.deinit(arena);
        return null;
    };
    ptr.* = lst;
    return ptr;
}

fn decodePipeline(arena: *arena_mod.PalArena, r: *WireReader, depth: u32) ?parser_mod.Pipeline {
    const neg_b = r.readU8() orelse return null;
    const cmd_count = r.readU32() orelse return null;
    var pipe: parser_mod.Pipeline = .{ .negated = (neg_b != 0) };
    var i: u32 = 0;
    while (i < cmd_count) : (i += 1) {
        const cmd = decodeCommand(arena, r, depth + 1) orelse {
            pipe.deinit(arena);
            return null;
        };
        if (!pipe.cmds.append(arena, cmd)) {
            cmd.deinit(arena);
            arena.destroy(cmd);
            pipe.deinit(arena);
            return null;
        }
    }
    return pipe;
}

fn decodeCommand(arena: *arena_mod.PalArena, r: *WireReader, depth: u32) ?*parser_mod.Command {
    if (depth > 128) return null;
    const kind_b = r.readU8() orelse return null;
    const cmd = arena.create(parser_mod.Command) orelse return null;
    cmd.* = .{};

    switch (kind_b) {
        0 => {
            cmd.kind = .simple;
            const ac = r.readU32() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            };
            for (0..ac) |_| {
                const name = r.readStr() orelse {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
                const val = r.readStr() orelse {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
                if (!cmd.simple.assigns.append(arena, .{ .name = name, .val = val })) {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                }
            }
            const wc = r.readU32() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            };
            for (0..wc) |_| {
                const w = r.readStr() orelse {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
                if (!cmd.simple.words.append(arena, w)) {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                }
            }
            const rc = r.readU32() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            };
            for (0..rc) |_| {
                const rk_b = r.readU8() orelse {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
                const rk: parser_mod.RedirKind = switch (rk_b) {
                    0 => .out_trunc,
                    1 => .out_append,
                    2 => .in_file,
                    3 => .err_trunc,
                    4 => .err_append,
                    5 => .err_to_out,
                    6 => .heredoc,
                    7 => .heredoc_literal,
                    8 => .herestring,
                    else => {
                        cmd.deinit(arena);
                        arena.destroy(cmd);
                        return null;
                    },
                };
                const tgt = r.readStr() orelse {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
                if (!cmd.simple.redirs.append(arena, .{ .kind = rk, .target = tgt })) {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                }
            }
        },
        1 => {
            cmd.kind = .if_stmt;
            if ((r.readU8() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            }) != 0) {
                cmd.cond = decodeOptListPtr(arena, r, depth) orelse {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
            }
            if ((r.readU8() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            }) != 0) {
                cmd.body = decodeOptListPtr(arena, r, depth) orelse {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
            }
            if ((r.readU8() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            }) != 0) {
                cmd.else_body = decodeOptListPtr(arena, r, depth) orelse {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
            }
        },
        2 => {
            cmd.kind = .while_stmt;
            cmd.is_until = (r.readU8() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            }) != 0;
            if ((r.readU8() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            }) != 0) {
                cmd.cond = decodeOptListPtr(arena, r, depth) orelse {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
            }
            if ((r.readU8() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            }) != 0) {
                cmd.body = decodeOptListPtr(arena, r, depth) orelse {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
            }
        },
        3 => {
            cmd.kind = .for_stmt;
            cmd.for_var = r.readStr() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            };
            cmd.for_has_in = (r.readU8() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            }) != 0;
            const wc = r.readU32() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            };
            for (0..wc) |_| {
                const w = r.readStr() orelse {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
                if (!cmd.for_words.append(arena, w)) {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                }
            }
            if ((r.readU8() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            }) != 0) {
                cmd.body = decodeOptListPtr(arena, r, depth) orelse {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
            }
        },
        4, 5 => {
            cmd.kind = if (kind_b == 4) .subshell else .group;
            if ((r.readU8() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            }) != 0) {
                cmd.body = decodeOptListPtr(arena, r, depth) orelse {
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
            }
        },
        6 => {
            cmd.kind = .func_def;
            cmd.func_name = r.readStr() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            };
            cmd.func_body_src = r.readStr() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            };
        },
        7 => {
            cmd.kind = .case_stmt;
            cmd.case_word = r.readStr() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            };
            const ac = r.readU32() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            };
            for (0..ac) |_| {
                var arm: parser_mod.CaseArm = .{};
                const pc = r.readU32() orelse {
                    arm.deinit(arena);
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                };
                for (0..pc) |_| {
                    const pat = r.readStr() orelse {
                        arm.deinit(arena);
                        cmd.deinit(arena);
                        arena.destroy(cmd);
                        return null;
                    };
                    if (!arm.patterns.append(arena, pat)) {
                        arm.deinit(arena);
                        cmd.deinit(arena);
                        arena.destroy(cmd);
                        return null;
                    }
                }
                if ((r.readU8() orelse {
                    arm.deinit(arena);
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                }) != 0) {
                    arm.body = decodeOptListPtr(arena, r, depth) orelse {
                        arm.deinit(arena);
                        cmd.deinit(arena);
                        arena.destroy(cmd);
                        return null;
                    };
                }
                if (!cmd.case_arms.append(arena, arm)) {
                    arm.deinit(arena);
                    cmd.deinit(arena);
                    arena.destroy(cmd);
                    return null;
                }
            }
        },
        8 => {
            cmd.kind = .arith_cmd;
            cmd.arith_expr = r.readStr() orelse {
                cmd.deinit(arena);
                arena.destroy(cmd);
                return null;
            };
        },
        else => {
            cmd.deinit(arena);
            arena.destroy(cmd);
            return null;
        },
    }
    return cmd;
}

/// Decodes a `BSH1` flat binary buffer into a `PalArena`-allocated `parser.List`.
/// String slices in the returned `List` borrow directly from `bsh1_bytes`.
pub fn decodeBsh1(arena: *arena_mod.PalArena, bsh1_bytes: []const u8) ?parser_mod.List {
    if (bsh1_bytes.len < 8) return null;
    if (!std.mem.eql(u8, bsh1_bytes[0..4], "BSH1")) return null;
    var r: WireReader = .{ .buf = bsh1_bytes, .pos = 4 };
    return decodeList(arena, &r, 0);
}

test "ast_wire decodes BSH1 simple command buffer" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // Hand-encoded BSH1 for: `FOO=1 echo hi`
    const wire = [_]u8{
        'B', 'S', 'H', '1',
        1, 0, 0, 0, // 1 list entry
        0, // op = seq
        0, // negated = false
        1, 0, 0, 0, // 1 command
        0, // kind = simple
        1, 0, 0, 0, // 1 assign
        3, 0, 0, 0, 'F', 'O', 'O',
        1, 0, 0, 0, '1',
        2, 0, 0, 0, // 2 words
        4, 0, 0, 0, 'e', 'c', 'h', 'o',
        2, 0, 0, 0, 'h', 'i',
        0, 0, 0, 0, // 0 redirs
    };
    var lst = decodeBsh1(&arena, &wire) orelse return error.DecodeFailed;
    defer lst.deinit(&arena);
    try std.testing.expectEqual(@as(usize, 1), lst.entries.items.len);
    const cmd = lst.entries.items[0].pipeline.cmds.items[0];
    try std.testing.expectEqual(parser_mod.CmdKind.simple, cmd.kind);
    try std.testing.expectEqualStrings("FOO", cmd.simple.assigns.items[0].name);
    try std.testing.expectEqualStrings("1", cmd.simple.assigns.items[0].val);
    try std.testing.expectEqualStrings("echo", cmd.simple.words.items[0]);
    try std.testing.expectEqualStrings("hi", cmd.simple.words.items[1]);
}
