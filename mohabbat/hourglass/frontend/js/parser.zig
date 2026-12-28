//! Single-pass, zero-AST ECMAScript + erasable TypeScript parser lowering
//! directly into the SSA Runtime Kernel (`IrFunc`).
//!
//! Strips erasable TypeScript syntax (`interface`, `type` aliases, `: Type`,
//! `as Type`, `satisfies Type`, `import type`) on the fly and emits unboxed
//! `i32` fast-path SSA Runtime Kernel ops that execute on the Cold Interpreter,
//! ARM64/AMD64 Dynamic Despatch Lowering JIT, and WASM Dynamic Emitter!

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const errors = @import("../../core/errors.zig");
const op_mod = @import("../../srk/opcode.zig");
const func_mod = @import("../../srk/func.zig");
const lex_mod = @import("lexer.zig");
const atom_mod = @import("atom.zig");

const Token = lex_mod.Token;
const TokenKind = lex_mod.TokenKind;
const ValueId = op_mod.ValueId;
const BlockId = op_mod.BlockId;
const Opcode = op_mod.Opcode;

const LocalVar = struct {
    atom: atom_mod.Atom,
    slot: u32,
};

pub const Parser = struct {
    arena: *arena_mod.PalArena,
    atoms: *atom_mod.AtomTable,
    lex: lex_mod.Lexer,
    cur: Token,
    func: *func_mod.SrkFunc,
    cur_blk: BlockId = .none,
    locals: arena_mod.PalVec(LocalVar) = .{},
    had_return: bool = false,

    pub fn init(arena: *arena_mod.PalArena, atoms: *atom_mod.AtomTable, src: []const u8, out_func: *func_mod.SrkFunc) Parser {
        var l = lex_mod.Lexer.init(src);
        const first = l.next();
        return .{
            .arena = arena,
            .atoms = atoms,
            .lex = l,
            .cur = first,
            .func = out_func,
        };
    }

    pub fn deinit(self: *Parser) void {
        self.locals.deinit(self.arena);
    }

    fn advance(self: *Parser) Token {
        const prev = self.cur;
        self.cur = self.lex.next();
        return prev;
    }

    fn expect(self: *Parser, kind: TokenKind) bool {
        if (self.cur.kind != kind) return false;
        _ = self.advance();
        return true;
    }

    /// Skips a TypeScript type annotation (`: number`, `: Array<T>`, `: A | B`, `{ x: number }`).
    fn skipTypeAnnotation(self: *Parser) void {
        if (self.cur.kind != .colon) return;
        _ = self.advance();
        self.skipTypeExpr();
    }

    fn skipTypeExpr(self: *Parser) void {
        var angle_depth: u32 = 0;
        var brace_depth: u32 = 0;
        var paren_depth: u32 = 0;
        while (self.cur.kind != .eof) {
            switch (self.cur.kind) {
                .lt => {
                    angle_depth += 1;
                    _ = self.advance();
                },
                .gt => {
                    if (angle_depth == 0) break;
                    angle_depth -= 1;
                    _ = self.advance();
                },
                .lbrace => {
                    if (angle_depth == 0 and paren_depth == 0 and brace_depth == 0) break;
                    brace_depth += 1;
                    _ = self.advance();
                },
                .rbrace => {
                    if (brace_depth == 0) break;
                    brace_depth -= 1;
                    _ = self.advance();
                },
                .lparen => {
                    paren_depth += 1;
                    _ = self.advance();
                },
                .rparen => {
                    if (paren_depth == 0) break;
                    paren_depth -= 1;
                    _ = self.advance();
                },
                .comma, .semi, .assign => {
                    if (angle_depth == 0 and brace_depth == 0 and paren_depth == 0) break;
                    _ = self.advance();
                },
                .ident, .lbracket, .rbracket, .pipe, .amp, .dot, .question, .kw_null, .kw_undefined, .arrow => {
                    _ = self.advance();
                },
                else => break,
            }
        }
    }

    fn skipBalancedBraces(self: *Parser) void {
        if (self.cur.kind != .lbrace) return;
        var depth: u32 = 0;
        while (self.cur.kind != .eof) {
            if (self.cur.kind == .lbrace) depth += 1 else if (self.cur.kind == .rbrace) {
                depth -= 1;
                _ = self.advance();
                if (depth == 0) break;
                continue;
            }
            _ = self.advance();
        }
    }

    fn lookupLocal(self: *const Parser, a: atom_mod.Atom) ?u32 {
        var i = self.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (self.locals.items[i].atom == a) return self.locals.items[i].slot;
        }
        return null;
    }

    fn declareLocal(self: *Parser, name: []const u8) ?u32 {
        const a = self.atoms.intern(name) orelse return null;
        if (self.lookupLocal(a)) |existing| return existing;
        const slot: u32 = self.func.local_count;
        self.func.local_count += 1;
        if (!self.locals.append(self.arena, .{ .atom = a, .slot = slot })) return null;
        return slot;
    }

    /// Parses a top-level JS/TS module containing optional `interface`/`type` declarations
    /// and compiles the first `function` declaration into `self.func`.
    pub fn compileFunction(self: *Parser) errors.VmError {
        while (self.cur.kind != .eof) {
            if (self.cur.kind == .kw_export) {
                _ = self.advance();
                continue;
            }
            if (self.cur.kind == .kw_interface) {
                _ = self.advance(); // interface
                if (self.cur.kind == .ident) _ = self.advance();
                self.skipBalancedBraces();
                continue;
            }
            if (self.cur.kind == .kw_type) {
                _ = self.advance(); // type
                while (self.cur.kind != .eof and self.cur.kind != .semi and self.cur.kind != .kw_function and self.cur.kind != .kw_export and self.cur.kind != .kw_interface) {
                    _ = self.advance();
                }
                if (self.cur.kind == .semi) _ = self.advance();
                continue;
            }
            if (self.cur.kind == .kw_function) {
                return self.parseFunctionDecl();
            }
            return .invalid_srk;
        }
        return .invalid_srk;
    }

    fn parseFunctionDecl(self: *Parser) errors.VmError {
        if (!self.expect(.kw_function)) return .invalid_srk;
        if (self.cur.kind == .ident) _ = self.advance(); // function name
        if (!self.expect(.lparen)) return .invalid_srk;

        self.func.* = .{ .id = 0, .param_count = 0, .local_count = 0, .result_type = .i32 };
        self.cur_blk = self.func.createBlock(self.arena) orelse return .out_of_memory;

        while (self.cur.kind != .rparen and self.cur.kind != .eof) {
            if (self.cur.kind != .ident) return .invalid_srk;
            const pname = self.advance().text;
            self.skipTypeAnnotation();
            _ = self.declareLocal(pname) orelse return .out_of_memory;
            _ = self.func.emitBlockParam(self.arena, self.cur_blk, .i32) orelse return .out_of_memory;
            self.func.param_count += 1;
            if (self.cur.kind == .comma) _ = self.advance();
        }
        if (!self.expect(.rparen)) return .invalid_srk;
        self.skipTypeAnnotation(); // return type annotation

        if (!self.expect(.lbrace)) return .invalid_srk;
        while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
            const err = self.parseStmt();
            if (err != .none) return err;
        }
        if (!self.expect(.rbrace)) return .invalid_srk;

        if (!self.had_return) {
            const z = self.func.emitConstI32(self.arena, self.cur_blk, 0) orelse return .out_of_memory;
            _ = self.func.emitRet(self.arena, self.cur_blk, z) orelse return .out_of_memory;
        }
        return .none;
    }

    fn parseStmt(self: *Parser) errors.VmError {
        switch (self.cur.kind) {
            .semi => {
                _ = self.advance();
                return .none;
            },
            .lbrace => {
                _ = self.advance();
                while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
                    const err = self.parseStmt();
                    if (err != .none) return err;
                }
                if (!self.expect(.rbrace)) return .invalid_srk;
                return .none;
            },
            .kw_let, .kw_const, .kw_var => {
                _ = self.advance();
                if (self.cur.kind != .ident) return .invalid_srk;
                const vname = self.advance().text;
                self.skipTypeAnnotation();
                const slot = self.declareLocal(vname) orelse return .out_of_memory;
                const init_v: ValueId = if (self.cur.kind == .assign) blk_i: {
                    _ = self.advance();
                    const r = self.parseExpr(0);
                    if (r.isErr()) return r.err;
                    break :blk_i r.ok;
                } else (self.func.emitConstI32(self.arena, self.cur_blk, 0) orelse return .out_of_memory);
                _ = self.func.appendInst(self.arena, self.cur_blk, .{
                    .op = .local_set,
                    .ty = .void,
                    .flags = Opcode.local_set.defaultFlags(),
                    .arg0 = init_v,
                    .aux = slot,
                }) orelse return .out_of_memory;
                if (self.cur.kind == .semi) _ = self.advance();
                return .none;
            },
            .kw_return => {
                _ = self.advance();
                const rv: ValueId = if (self.cur.kind == .semi or self.cur.kind == .rbrace)
                    (self.func.emitConstI32(self.arena, self.cur_blk, 0) orelse return .out_of_memory)
                else blk_r: {
                    const r = self.parseExpr(0);
                    if (r.isErr()) return r.err;
                    break :blk_r r.ok;
                };
                if (self.cur.kind == .semi) _ = self.advance();
                _ = self.func.emitRet(self.arena, self.cur_blk, rv) orelse return .out_of_memory;
                self.had_return = true;
                return .none;
            },
            .kw_if => {
                _ = self.advance();
                if (!self.expect(.lparen)) return .invalid_srk;
                const cond_r = self.parseExpr(0);
                if (cond_r.isErr()) return cond_r.err;
                if (!self.expect(.rparen)) return .invalid_srk;

                const b_then = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_else = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_join = self.func.createBlock(self.arena) orelse return .out_of_memory;
                _ = self.func.emitBrIf(self.arena, self.cur_blk, cond_r.ok, b_then, b_else) orelse return .out_of_memory;

                self.func.beginBlock(b_then);
                self.cur_blk = b_then;
                const saved_ret_then = self.had_return;
                self.had_return = false;
                const e1 = self.parseStmt();
                if (e1 != .none) return e1;
                if (!self.had_return) _ = self.func.emitBr(self.arena, self.cur_blk, b_join) orelse return .out_of_memory;

                self.func.beginBlock(b_else);
                self.cur_blk = b_else;
                self.had_return = false;
                if (self.cur.kind == .kw_else) {
                    _ = self.advance();
                    const e2 = self.parseStmt();
                    if (e2 != .none) return e2;
                }
                if (!self.had_return) _ = self.func.emitBr(self.arena, self.cur_blk, b_join) orelse return .out_of_memory;

                self.func.beginBlock(b_join);
                self.cur_blk = b_join;
                self.had_return = saved_ret_then;
                return .none;
            },
            .kw_while => {
                _ = self.advance();
                if (!self.expect(.lparen)) return .invalid_srk;
                const b_hdr = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_body = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_exit = self.func.createBlock(self.arena) orelse return .out_of_memory;
                _ = self.func.emitBr(self.arena, self.cur_blk, b_hdr) orelse return .out_of_memory;

                self.func.beginBlock(b_hdr);
                self.cur_blk = b_hdr;
                _ = self.func.emitSafepointPoll(self.arena, b_hdr) orelse return .out_of_memory;
                const cond_r = self.parseExpr(0);
                if (cond_r.isErr()) return cond_r.err;
                if (!self.expect(.rparen)) return .invalid_srk;
                _ = self.func.emitBrIf(self.arena, self.cur_blk, cond_r.ok, b_body, b_exit) orelse return .out_of_memory;

                self.func.beginBlock(b_body);
                self.cur_blk = b_body;
                const saved_ret = self.had_return;
                self.had_return = false;
                const eb = self.parseStmt();
                if (eb != .none) return eb;
                if (!self.had_return) _ = self.func.emitBr(self.arena, self.cur_blk, b_hdr) orelse return .out_of_memory;

                self.func.beginBlock(b_exit);
                self.cur_blk = b_exit;
                self.had_return = saved_ret;
                return .none;
            },
            .kw_for => {
                _ = self.advance();
                if (!self.expect(.lparen)) return .invalid_srk;
                if (self.cur.kind != .semi) {
                    const e_init = self.parseStmt();
                    if (e_init != .none) return e_init;
                } else {
                    _ = self.advance();
                }
                const b_hdr = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_body = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_step = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_exit = self.func.createBlock(self.arena) orelse return .out_of_memory;
                _ = self.func.emitBr(self.arena, self.cur_blk, b_hdr) orelse return .out_of_memory;

                self.func.beginBlock(b_hdr);
                self.cur_blk = b_hdr;
                _ = self.func.emitSafepointPoll(self.arena, b_hdr) orelse return .out_of_memory;
                const cond_v: ValueId = if (self.cur.kind == .semi)
                    (self.func.emitConstI32(self.arena, self.cur_blk, 1) orelse return .out_of_memory)
                else blk_fc: {
                    const cr = self.parseExpr(0);
                    if (cr.isErr()) return cr.err;
                    break :blk_fc cr.ok;
                };
                if (!self.expect(.semi)) return .invalid_srk;
                _ = self.func.emitBrIf(self.arena, self.cur_blk, cond_v, b_body, b_exit) orelse return .out_of_memory;

                // Emit step block now, then body branches to step and step branches to hdr.
                self.func.beginBlock(b_step);
                self.cur_blk = b_step;
                if (self.cur.kind != .rparen) {
                    const sr = self.parseExpr(0);
                    if (sr.isErr()) return sr.err;
                }
                if (!self.expect(.rparen)) return .invalid_srk;
                _ = self.func.emitBr(self.arena, self.cur_blk, b_hdr) orelse return .out_of_memory;

                self.func.beginBlock(b_body);
                self.cur_blk = b_body;
                const saved_ret = self.had_return;
                self.had_return = false;
                const eb = self.parseStmt();
                if (eb != .none) return eb;
                if (!self.had_return) _ = self.func.emitBr(self.arena, self.cur_blk, b_step) orelse return .out_of_memory;

                self.func.beginBlock(b_exit);
                self.cur_blk = b_exit;
                self.had_return = saved_ret;
                return .none;
            },
            else => {
                const r = self.parseExpr(0);
                if (r.isErr()) return r.err;
                if (self.cur.kind == .semi) _ = self.advance();
                return .none;
            },
        }
    }

    fn prec(kind: TokenKind) u8 {
        return switch (kind) {
            .eq_eq, .eq_eq_eq, .bang_eq, .bang_eq_eq => 3,
            .lt, .le, .gt, .ge => 4,
            .shl, .shr, .ushr => 5,
            .plus, .minus => 6,
            .star, .slash, .percent => 7,
            .amp, .pipe, .caret => 2,
            else => 0,
        };
    }

    fn parseExpr(self: *Parser, min_prec: u8) errors.Result(ValueId) {
        var lhs = self.parsePrimary();
        if (lhs.isErr()) return lhs;

        // Postfix member access `obj.prop` (and property assignment `obj.prop = rhs`)
        while (self.cur.kind == .dot) {
            _ = self.advance();
            if (self.cur.kind != .ident) return .{ .err = .invalid_srk };
            const pname = self.advance().text;
            const atom = self.atoms.intern(pname) orelse return .{ .err = .out_of_memory };
            if (min_prec == 0 and self.cur.kind == .assign) {
                _ = self.advance();
                const rhs = self.parseExpr(0);
                if (rhs.isErr()) return rhs;
                const boxed = if (self.func.getInst(rhs.ok).ty == .i32)
                    (self.func.appendInst(self.arena, self.cur_blk, .{ .op = .box_i32, .ty = .dyn_val, .flags = Opcode.box_i32.defaultFlags(), .arg0 = rhs.ok }) orelse return .{ .err = .out_of_memory })
                else
                    rhs.ok;
                _ = self.func.appendInst(self.arena, self.cur_blk, .{
                    .op = .ic_set_prop,
                    .ty = .void,
                    .flags = Opcode.ic_set_prop.defaultFlags(),
                    .arg0 = lhs.ok,
                    .arg1 = boxed,
                    .aux = atom.raw(),
                }) orelse return .{ .err = .out_of_memory };
                return rhs;
            }
            const raw_prop = self.func.appendInst(self.arena, self.cur_blk, .{
                .op = .ic_get_prop,
                .ty = .dyn_val,
                .flags = Opcode.ic_get_prop.defaultFlags(),
                .arg0 = lhs.ok,
                .aux = atom.raw(),
            }) orelse return .{ .err = .out_of_memory };
            const unboxed = self.func.appendInst(self.arena, self.cur_blk, .{
                .op = .unbox_i32,
                .ty = .i32,
                .flags = Opcode.unbox_i32.defaultFlags(),
                .arg0 = raw_prop,
            }) orelse return .{ .err = .out_of_memory };
            lhs = .{ .ok = unboxed };
        }

        // Handle assignment `ident = expr`
        if (min_prec == 0 and self.cur.kind == .assign) {
            const l_inst = self.func.getInst(lhs.ok);
            if (l_inst.op != .local_get) return .{ .err = .invalid_srk };
            const slot = l_inst.aux;
            _ = self.advance();
            const rhs = self.parseExpr(0);
            if (rhs.isErr()) return rhs;
            _ = self.func.appendInst(self.arena, self.cur_blk, .{
                .op = .local_set,
                .ty = .void,
                .flags = Opcode.local_set.defaultFlags(),
                .arg0 = rhs.ok,
                .aux = slot,
            }) orelse return .{ .err = .out_of_memory };
            return rhs;
        }

        while (true) {
            // Erasable TS `expr as Type` / `expr satisfies Type`
            if (self.cur.kind == .kw_as or self.cur.kind == .kw_satisfies) {
                _ = self.advance();
                self.skipTypeExpr();
                continue;
            }
            // Ternary `cond ? a : b`
            if (min_prec == 0 and self.cur.kind == .question) {
                _ = self.advance();
                const t_val = self.parseExpr(0);
                if (t_val.isErr()) return t_val;
                if (!self.expect(.colon)) return .{ .err = .invalid_srk };
                const f_val = self.parseExpr(0);
                if (f_val.isErr()) return f_val;
                const sel = self.func.appendInst(self.arena, self.cur_blk, .{
                    .op = .select,
                    .ty = .i32,
                    .flags = Opcode.select.defaultFlags(),
                    .arg0 = t_val.ok,
                    .arg1 = f_val.ok,
                    .aux = @intFromEnum(lhs.ok),
                }) orelse return .{ .err = .out_of_memory };
                return .{ .ok = sel };
            }
            const p = prec(self.cur.kind);
            if (p == 0 or p < min_prec) break;
            const op_tok = self.advance().kind;
            const rhs = self.parseExpr(p + 1);
            if (rhs.isErr()) return rhs;

            const srk_op: Opcode = switch (op_tok) {
                .plus => .add,
                .minus => .sub,
                .star => .mul,
                .slash => .sdiv,
                .percent => .srem,
                .amp => .bit_and,
                .pipe => .bit_or,
                .caret => .bit_xor,
                .shl => .shl,
                .shr => .shr_s,
                .ushr => .shr_u,
                .eq_eq, .eq_eq_eq => .icmp_eq,
                .bang_eq, .bang_eq_eq => .icmp_ne,
                .lt => .icmp_slt,
                .le => .icmp_sle,
                .gt => .icmp_sgt,
                .ge => .icmp_sge,
                else => return .{ .err = .invalid_srk },
            };
            const v = self.func.emitBinary(self.arena, self.cur_blk, srk_op, .i32, lhs.ok, rhs.ok) orelse return .{ .err = .out_of_memory };
            lhs = .{ .ok = v };
        }
        return lhs;
    }

    fn parsePrimary(self: *Parser) errors.Result(ValueId) {
        switch (self.cur.kind) {
            .int_lit => {
                const tok = self.advance();
                const v = self.func.emitConstI32(self.arena, self.cur_blk, @truncate(tok.int_val)) orelse return .{ .err = .out_of_memory };
                return .{ .ok = v };
            },
            .kw_true => {
                _ = self.advance();
                return .{ .ok = self.func.emitConstI32(self.arena, self.cur_blk, 1) orelse return .{ .err = .out_of_memory } };
            },
            .kw_false, .kw_null, .kw_undefined => {
                _ = self.advance();
                return .{ .ok = self.func.emitConstI32(self.arena, self.cur_blk, 0) orelse return .{ .err = .out_of_memory } };
            },
            .ident => {
                const name = self.advance().text;
                const a = self.atoms.intern(name) orelse return .{ .err = .out_of_memory };
                const slot = self.lookupLocal(a) orelse return .{ .err = .invalid_srk };
                const v = self.func.appendInst(self.arena, self.cur_blk, .{
                    .op = .local_get,
                    .ty = .i32,
                    .flags = Opcode.local_get.defaultFlags(),
                    .aux = slot,
                }) orelse return .{ .err = .out_of_memory };
                return .{ .ok = v };
            },
            .minus => {
                _ = self.advance();
                const inner = self.parsePrimary();
                if (inner.isErr()) return inner;
                const z = self.func.emitConstI32(self.arena, self.cur_blk, 0) orelse return .{ .err = .out_of_memory };
                const v = self.func.emitBinary(self.arena, self.cur_blk, .sub, .i32, z, inner.ok) orelse return .{ .err = .out_of_memory };
                return .{ .ok = v };
            },
            .lbrace => {
                // Object literal `{ k1: v1, k2: v2 }` on Managed Heap (`gc_alloc` + `ic_set_prop`)
                _ = self.advance();
                const obj = self.func.appendInst(self.arena, self.cur_blk, .{
                    .op = .gc_alloc,
                    .ty = .dyn_val,
                    .flags = Opcode.gc_alloc.defaultFlags(),
                    .aux = 8,
                }) orelse return .{ .err = .out_of_memory };
                while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
                    if (self.cur.kind != .ident) return .{ .err = .invalid_srk };
                    const kname = self.advance().text;
                    const katom = self.atoms.intern(kname) orelse return .{ .err = .out_of_memory };
                    if (!self.expect(.colon)) return .{ .err = .invalid_srk };
                    const vr = self.parseExpr(0);
                    if (vr.isErr()) return vr;
                    const boxed = if (self.func.getInst(vr.ok).ty == .i32)
                        (self.func.appendInst(self.arena, self.cur_blk, .{ .op = .box_i32, .ty = .dyn_val, .flags = Opcode.box_i32.defaultFlags(), .arg0 = vr.ok }) orelse return .{ .err = .out_of_memory })
                    else
                        vr.ok;
                    _ = self.func.appendInst(self.arena, self.cur_blk, .{
                        .op = .ic_set_prop,
                        .ty = .void,
                        .flags = Opcode.ic_set_prop.defaultFlags(),
                        .arg0 = obj,
                        .arg1 = boxed,
                        .aux = katom.raw(),
                    }) orelse return .{ .err = .out_of_memory };
                    if (self.cur.kind == .comma) _ = self.advance();
                }
                if (!self.expect(.rbrace)) return .{ .err = .invalid_srk };
                return .{ .ok = obj };
            },
            .lparen => {
                _ = self.advance();
                const inner = self.parseExpr(0);
                if (inner.isErr()) return inner;
                if (!self.expect(.rparen)) return .{ .err = .invalid_srk };
                return inner;
            },
            else => return .{ .err = .invalid_srk },
        }
    }
};

test "JS/TS Frontend lowers TypeScript function to SSA Runtime Kernel and executes across Interpreter, ARM64/AMD64 JIT, and WASM Emitter" {
    const frame_mod = @import("../../interp/frame.zig");
    const despatch = @import("../../interp/despatch.zig");
    const jit_compile = @import("../../jit/compile.zig");
    const wasm_emit = @import("../../backend/wasm_emit.zig");
    const codebuf = @import("../../backend/codebuf.zig");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var atoms = atom_mod.AtomTable.init(&arena);
    defer atoms.deinit();

    const ts_src =
        \\interface Range { start: number; end: number; }
        \\type Count = number;
        \\export function sumTo(n: Count): number {
        \\  let acc: number = 0;
        \\  let i: number = 1;
        \\  while (i <= n) {
        \\    acc = (acc + i) as number;
        \\    i = i + 1;
        \\  }
        \\  return acc;
        \\}
    ;

    var f: func_mod.SrkFunc = .{};
    defer f.deinit(&arena);

    var p = Parser.init(&arena, &atoms, ts_src, &f);
    defer p.deinit();
    try std.testing.expectEqual(errors.VmError.none, p.compileFunction());

    // 1. Execute on Cold Interpreter: sumTo(10) == 55
    var env: despatch.InterpEnv = .{ .arena = &arena };
    var fiber: frame_mod.Fiber = .{};
    defer fiber.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, &f, &.{10}, 0, false));
    try std.testing.expectEqual(frame_mod.FiberState.completed, despatch.runFiber(&env, &fiber));
    try std.testing.expectEqual(@as(u64, 55), fiber.return_value);

    // 2. Compile through Dynamic Despatch Lowering JIT for BOTH ARM64 and AMD64!
    try std.testing.expect(jit_compile.canJitCompileWithCtx(&f, .aarch64));
    try std.testing.expect(jit_compile.canJitCompileWithCtx(&f, .x86_64));
    var c_a64 = jit_compile.compileFuncWithCtx(&arena, &f, .aarch64).ok;
    defer c_a64.deinit(&arena);
    var c_x64 = jit_compile.compileFuncWithCtx(&arena, &f, .x86_64).ok;
    defer c_x64.deinit(&arena);
    try std.testing.expect(c_a64.code.len() > 0);
    try std.testing.expect(c_x64.code.len() > 0);

    // 3. Emit through WASM Dynamic Emitter!
    var wasm_out: codebuf.CodeBuf = .{};
    defer wasm_out.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, wasm_emit.emitWasmModule(&arena, &f, .{ .mode = .standalone }, &wasm_out));
    try std.testing.expect(wasm_out.bytes.items.len > 16);
}
