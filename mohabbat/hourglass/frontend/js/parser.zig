//! Single-pass, zero-AST ECMAScript + erasable TypeScript parser lowering
//! directly into the SSA Runtime Kernel (`SrkFunc`).
//!
//! Provides two lowering entrypoints:
//! - `Parser.compileFunction()`: unboxed `i32` fast-path lowering for single
//!   typed TS/JS functions (directly JIT-compilable by DDLJ & `wasm_emit.zig`).
//! - `ProgramCompiler.compileProgram()`: full dynamic `dyn_val` multi-function
//!   JS/TS lowering (top-level script/module, nested & arrow functions, objects,
//!   arrays, strings, floats, classes, control flow, `try`/`catch`/`throw`,
//!   `new`, `typeof`, `instanceof`, `in`, and Node.js host calls).

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const errors = @import("../../core/errors.zig");
const value_mod = @import("../../core/value.zig");
const op_mod = @import("../../srk/opcode.zig");
const func_mod = @import("../../srk/func.zig");
const lex_mod = @import("lexer.zig");
const atom_mod = @import("atom.zig");
const host_ops = @import("host_ops.zig");

const Token = lex_mod.Token;
const TokenKind = lex_mod.TokenKind;
const ValueId = op_mod.ValueId;
const BlockId = op_mod.BlockId;
const Opcode = op_mod.Opcode;
const JsHostOp = host_ops.JsHostOp;

const LocalVar = struct {
    atom: atom_mod.Atom,
    slot: u32,
};

// ============================================================================
// 1. Unboxed i32 Fast-Path Parser (preserved for typed TS numeric functions)
// ============================================================================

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

    pub fn compileFunction(self: *Parser) errors.VmError {
        while (self.cur.kind != .eof) {
            if (self.cur.kind == .kw_export) {
                _ = self.advance();
                continue;
            }
            if (self.cur.kind == .kw_interface) {
                _ = self.advance();
                if (self.cur.kind == .ident) _ = self.advance();
                self.skipBalancedBraces();
                continue;
            }
            if (self.cur.kind == .kw_type) {
                _ = self.advance();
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
        if (self.cur.kind == .ident) _ = self.advance();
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
        self.skipTypeAnnotation();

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
                const rv: ValueId = if (self.cur.kind != .semi and self.cur.kind != .rbrace and self.cur.kind != .eof) blk_r: {
                    const r = self.parseExpr(0);
                    if (r.isErr()) return r.err;
                    break :blk_r r.ok;
                } else (self.func.emitConstI32(self.arena, self.cur_blk, 0) orelse return .out_of_memory);
                _ = self.func.emitRet(self.arena, self.cur_blk, rv) orelse return .out_of_memory;
                self.had_return = true;
                if (self.cur.kind == .semi) _ = self.advance();
                return .none;
            },
            .kw_if => {
                _ = self.advance();
                if (!self.expect(.lparen)) return .invalid_srk;
                const cond = self.parseExpr(0);
                if (cond.isErr()) return cond.err;
                if (!self.expect(.rparen)) return .invalid_srk;

                const b_then = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_else = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_join = self.func.createBlock(self.arena) orelse return .out_of_memory;

                _ = self.func.emitBrIf(self.arena, self.cur_blk, cond.ok, b_then, b_else) orelse return .out_of_memory;

                self.cur_blk = b_then;
                self.func.beginBlock(b_then);
                const saved_ret = self.had_return;
                self.had_return = false;
                const err_t = self.parseStmt();
                if (err_t != .none) return err_t;
                const then_ret = self.had_return;
                if (!then_ret) _ = self.func.emitBr(self.arena, self.cur_blk, b_join) orelse return .out_of_memory;

                self.cur_blk = b_else;
                self.func.beginBlock(b_else);
                self.had_return = false;
                if (self.cur.kind == .kw_else) {
                    _ = self.advance();
                    const err_e = self.parseStmt();
                    if (err_e != .none) return err_e;
                }
                const else_ret = self.had_return;
                if (!else_ret) _ = self.func.emitBr(self.arena, self.cur_blk, b_join) orelse return .out_of_memory;

                self.cur_blk = b_join;
                self.func.beginBlock(b_join);
                self.had_return = saved_ret or (then_ret and else_ret);
                return .none;
            },
            .kw_while => {
                _ = self.advance();
                if (!self.expect(.lparen)) return .invalid_srk;
                const b_cond = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_body = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_exit = self.func.createBlock(self.arena) orelse return .out_of_memory;

                _ = self.func.emitBr(self.arena, self.cur_blk, b_cond) orelse return .out_of_memory;
                self.cur_blk = b_cond;
                self.func.beginBlock(b_cond);
                _ = self.func.emitSafepointPoll(self.arena, self.cur_blk) orelse return .out_of_memory;
                const cond = self.parseExpr(0);
                if (cond.isErr()) return cond.err;
                if (!self.expect(.rparen)) return .invalid_srk;
                _ = self.func.emitBrIf(self.arena, self.cur_blk, cond.ok, b_body, b_exit) orelse return .out_of_memory;

                self.cur_blk = b_body;
                self.func.beginBlock(b_body);
                const saved_ret = self.had_return;
                self.had_return = false;
                const err_b = self.parseStmt();
                if (err_b != .none) return err_b;
                if (!self.had_return) _ = self.func.emitBr(self.arena, self.cur_blk, b_cond) orelse return .out_of_memory;

                self.cur_blk = b_exit;
                self.func.beginBlock(b_exit);
                self.had_return = saved_ret;
                return .none;
            },
            .kw_for => {
                _ = self.advance();
                if (!self.expect(.lparen)) return .invalid_srk;
                if (self.cur.kind != .semi) {
                    const err_i = self.parseStmt();
                    if (err_i != .none) return err_i;
                } else {
                    _ = self.advance();
                }

                const b_cond = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_body = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_step = self.func.createBlock(self.arena) orelse return .out_of_memory;
                const b_exit = self.func.createBlock(self.arena) orelse return .out_of_memory;

                _ = self.func.emitBr(self.arena, self.cur_blk, b_cond) orelse return .out_of_memory;
                self.cur_blk = b_cond;
                self.func.beginBlock(b_cond);
                _ = self.func.emitSafepointPoll(self.arena, self.cur_blk) orelse return .out_of_memory;
                const cond_v: ValueId = if (self.cur.kind != .semi) blk_c: {
                    const c = self.parseExpr(0);
                    if (c.isErr()) return c.err;
                    break :blk_c c.ok;
                } else (self.func.emitConstI32(self.arena, self.cur_blk, 1) orelse return .out_of_memory);
                if (!self.expect(.semi)) return .invalid_srk;
                _ = self.func.emitBrIf(self.arena, self.cur_blk, cond_v, b_body, b_exit) orelse return .out_of_memory;

                // Emit step expression directly into `b_step` before parsing body.
                self.cur_blk = b_step;
                self.func.beginBlock(b_step);
                if (self.cur.kind != .rparen) {
                    const s = self.parseExpr(0);
                    if (s.isErr()) return s.err;
                }
                if (!self.expect(.rparen)) return .invalid_srk;
                _ = self.func.emitBr(self.arena, self.cur_blk, b_cond) orelse return .out_of_memory;

                self.cur_blk = b_body;
                self.func.beginBlock(b_body);
                const saved_ret = self.had_return;
                self.had_return = false;
                const err_b = self.parseStmt();
                if (err_b != .none) return err_b;
                if (!self.had_return) _ = self.func.emitBr(self.arena, self.cur_blk, b_step) orelse return .out_of_memory;

                self.cur_blk = b_exit;
                self.func.beginBlock(b_exit);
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

    fn precedence(k: TokenKind) u8 {
        return switch (k) {
            .pipe_pipe => 2,
            .amp_amp => 3,
            .pipe => 4,
            .caret => 5,
            .amp => 6,
            .eq_eq, .eq_eq_eq, .bang_eq, .bang_eq_eq => 7,
            .lt, .le, .gt, .ge => 8,
            .shl, .shr, .ushr => 9,
            .plus, .minus => 10,
            .star, .slash, .percent => 11,
            else => 0,
        };
    }

    fn parseExpr(self: *Parser, min_prec: u8) errors.Result(ValueId) {
        const lhs_r = self.parseUnary();
        if (lhs_r.isErr()) return lhs_r;
        var lhs = lhs_r.ok;

        // Postfix TS `as Type` / `satisfies Type`
        while (self.cur.kind == .kw_as or self.cur.kind == .kw_satisfies) {
            _ = self.advance();
            self.skipTypeExpr();
        }

        while (true) {
            const p = precedence(self.cur.kind);
            if (p == 0 or p < min_prec) break;
            const op_tok = self.advance().kind;
            const rhs_r = self.parseExpr(p + 1);
            if (rhs_r.isErr()) return rhs_r;
            const rhs = rhs_r.ok;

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
                .amp_amp => .bit_and,
                .pipe_pipe => .bit_or,
                else => return .{ .err = .invalid_srk },
            };
            lhs = self.func.emitBinary(self.arena, self.cur_blk, srk_op, .i32, lhs, rhs) orelse return .{ .err = .out_of_memory };
        }

        // Ternary `cond ? a : b`
        if (min_prec == 0 and self.cur.kind == .question) {
            _ = self.advance();
            const tv = self.parseExpr(0);
            if (tv.isErr()) return tv;
            if (!self.expect(.colon)) return .{ .err = .invalid_srk };
            const fv = self.parseExpr(0);
            if (fv.isErr()) return fv;
            const sel = self.func.appendInst(self.arena, self.cur_blk, .{
                .op = .select,
                .ty = self.func.getInst(tv.ok).ty,
                .flags = Opcode.select.defaultFlags(),
                .arg0 = tv.ok,
                .arg1 = fv.ok,
                .aux = @intFromEnum(lhs),
            }) orelse return .{ .err = .out_of_memory };
            return .{ .ok = sel };
        }

        return .{ .ok = lhs };
    }

    fn parseUnary(self: *Parser) errors.Result(ValueId) {
        if (self.cur.kind == .minus) {
            _ = self.advance();
            const v = self.parseUnary();
            if (v.isErr()) return v;
            const z = self.func.emitConstI32(self.arena, self.cur_blk, 0) orelse return .{ .err = .out_of_memory };
            const res = self.func.emitBinary(self.arena, self.cur_blk, .sub, .i32, z, v.ok) orelse return .{ .err = .out_of_memory };
            return .{ .ok = res };
        }
        if (self.cur.kind == .bang) {
            _ = self.advance();
            const v = self.parseUnary();
            if (v.isErr()) return v;
            const z = self.func.emitConstI32(self.arena, self.cur_blk, 0) orelse return .{ .err = .out_of_memory };
            const res = self.func.emitBinary(self.arena, self.cur_blk, .icmp_eq, .i32, v.ok, z) orelse return .{ .err = .out_of_memory };
            return .{ .ok = res };
        }
        return self.parsePrimary();
    }

    fn parsePrimary(self: *Parser) errors.Result(ValueId) {
        switch (self.cur.kind) {
            .int_lit => {
                const tok = self.advance();
                const c = self.func.emitConstI32(self.arena, self.cur_blk, @truncate(tok.int_val)) orelse return .{ .err = .out_of_memory };
                return .{ .ok = c };
            },
            .kw_true => {
                _ = self.advance();
                return .{ .ok = self.func.emitConstI32(self.arena, self.cur_blk, 1) orelse return .{ .err = .out_of_memory } };
            },
            .kw_false, .kw_null, .kw_undefined => {
                _ = self.advance();
                return .{ .ok = self.func.emitConstI32(self.arena, self.cur_blk, 0) orelse return .{ .err = .out_of_memory } };
            },
            .lparen => {
                _ = self.advance();
                const r = self.parseExpr(0);
                if (r.isErr()) return r;
                if (!self.expect(.rparen)) return .{ .err = .invalid_srk };
                return r;
            },
            .lbrace => {
                // Object literal `{ k: expr, ... }` on Managed Heap.
                _ = self.advance();
                const obj_dyn = self.func.appendInst(self.arena, self.cur_blk, .{
                    .op = .gc_alloc,
                    .ty = .dyn_val,
                    .flags = Opcode.gc_alloc.defaultFlags(),
                    .aux = 10,
                }) orelse return .{ .err = .out_of_memory };
                while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
                    if (self.cur.kind != .ident) return .{ .err = .invalid_srk };
                    const kname = self.advance().text;
                    const atom = self.atoms.intern(kname) orelse return .{ .err = .out_of_memory };
                    if (!self.expect(.colon)) return .{ .err = .invalid_srk };
                    const vr = self.parseExpr(0);
                    if (vr.isErr()) return vr;
                    const boxed = self.func.appendInst(self.arena, self.cur_blk, .{
                        .op = .box_i32,
                        .ty = .dyn_val,
                        .flags = Opcode.box_i32.defaultFlags(),
                        .arg0 = vr.ok,
                    }) orelse return .{ .err = .out_of_memory };
                    _ = self.func.appendInst(self.arena, self.cur_blk, .{
                        .op = .ic_set_prop,
                        .ty = .void,
                        .flags = Opcode.ic_set_prop.defaultFlags(),
                        .arg0 = obj_dyn,
                        .arg1 = boxed,
                        .aux = atom.raw(),
                    }) orelse return .{ .err = .out_of_memory };
                    if (self.cur.kind == .comma) _ = self.advance();
                }
                if (!self.expect(.rbrace)) return .{ .err = .invalid_srk };
                return .{ .ok = obj_dyn };
            },
            .ident => {
                const name = self.advance().text;
                const atom = self.atoms.intern(name) orelse return .{ .err = .out_of_memory };
                const slot = self.lookupLocal(atom) orelse return .{ .err = .invalid_srk };

                // Property access/assignment: `obj.prop` or `obj.prop = rhs`
                if (self.cur.kind == .dot) {
                    _ = self.advance();
                    if (self.cur.kind != .ident) return .{ .err = .invalid_srk };
                    const pname = self.advance().text;
                    const patom = self.atoms.intern(pname) orelse return .{ .err = .out_of_memory };
                    const obj_v = self.func.appendInst(self.arena, self.cur_blk, .{
                        .op = .local_get,
                        .ty = .dyn_val,
                        .flags = Opcode.local_get.defaultFlags(),
                        .aux = slot,
                    }) orelse return .{ .err = .out_of_memory };

                    if (self.cur.kind == .assign) {
                        _ = self.advance();
                        const rhs = self.parseExpr(0);
                        if (rhs.isErr()) return rhs;
                        const boxed = self.func.appendInst(self.arena, self.cur_blk, .{
                            .op = .box_i32,
                            .ty = .dyn_val,
                            .flags = Opcode.box_i32.defaultFlags(),
                            .arg0 = rhs.ok,
                        }) orelse return .{ .err = .out_of_memory };
                        _ = self.func.appendInst(self.arena, self.cur_blk, .{
                            .op = .ic_set_prop,
                            .ty = .void,
                            .flags = Opcode.ic_set_prop.defaultFlags(),
                            .arg0 = obj_v,
                            .arg1 = boxed,
                            .aux = patom.raw(),
                        }) orelse return .{ .err = .out_of_memory };
                        return .{ .ok = rhs.ok };
                    }

                    const got = self.func.appendInst(self.arena, self.cur_blk, .{
                        .op = .ic_get_prop,
                        .ty = .dyn_val,
                        .flags = Opcode.ic_get_prop.defaultFlags(),
                        .arg0 = obj_v,
                        .aux = patom.raw(),
                    }) orelse return .{ .err = .out_of_memory };
                    const unboxed = self.func.appendInst(self.arena, self.cur_blk, .{
                        .op = .unbox_i32,
                        .ty = .i32,
                        .flags = Opcode.unbox_i32.defaultFlags(),
                        .arg0 = got,
                    }) orelse return .{ .err = .out_of_memory };
                    return .{ .ok = unboxed };
                }

                // Local assignment `x = rhs`
                if (self.cur.kind == .assign) {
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
                    return .{ .ok = rhs.ok };
                }

                const got = self.func.appendInst(self.arena, self.cur_blk, .{
                    .op = .local_get,
                    .ty = .i32,
                    .flags = Opcode.local_get.defaultFlags(),
                    .aux = slot,
                }) orelse return .{ .err = .out_of_memory };
                return .{ .ok = got };
            },
            else => return .{ .err = .invalid_srk },
        }
    }
};

// ============================================================================
// 2. Full Dynamic `dyn_val` Multi-Function JS/TS Program Compiler
// ============================================================================

pub const JsProgram = struct {
    funcs: arena_mod.PalVec(*func_mod.SrkFunc) = .{},
    entry_func: u32 = 0,

    pub fn deinit(self: *JsProgram, arena: *arena_mod.PalArena) void {
        for (self.funcs.items) |f| {
            f.deinit(arena);
            arena.destroy(f);
        }
        self.funcs.deinit(arena);
    }
};

const LoopTarget = struct {
    break_blk: BlockId,
    continue_blk: BlockId,
    label: atom_mod.Atom = .none,
};

const FuncScope = struct {
    func: *func_mod.SrkFunc,
    cur_blk: BlockId,
    locals: arena_mod.PalVec(LocalVar) = .{},
    loops: arena_mod.PalVec(LoopTarget) = .{},
    had_return: bool = false,
    this_slot: u32 = 0,
    is_async: bool = false,
    is_generator: bool = false,
};

const ParamSpec = struct {
    name: []const u8,
    is_rest: bool = false,
    has_default: bool = false,
    default_src: []const u8 = "",
    destruct_src: []const u8 = "",
};

fn isIdentLike(k: TokenKind) bool {
    return switch (k) {
        .ident, .kw_type, .kw_as, .kw_satisfies, .kw_of, .kw_from, .kw_async, .kw_interface, .kw_yield => true,
        else => false,
    };
}

fn isPropNameToken(k: TokenKind) bool {
    return k == .ident or k == .string_lit or k == .int_lit or @intFromEnum(k) >= @intFromEnum(TokenKind.kw_function);
}

/// Compiles arbitrary JS/TS scripts & modules into a `JsProgram` of `SrkFunc`s
/// whose values are uniform `dyn_val`s (64-bit NaN-boxed) executing over SRK's
/// Cold Interpreter, `GcHeap`, `call_host` safepoints, and DDLJ WASM/native JIT.
pub const ProgramCompiler = struct {
    arena: *arena_mod.PalArena,
    atoms: *atom_mod.AtomTable,
    lex: lex_mod.Lexer,
    cur: Token,
    prog: *JsProgram,
    scopes: arena_mod.PalVec(FuncScope) = .{},
    base_func_id: u32 = 0,
    pending_label: atom_mod.Atom = .none,

    pub fn init(arena: *arena_mod.PalArena, atoms: *atom_mod.AtomTable, src: []const u8, out_prog: *JsProgram, base_func_id: u32) ProgramCompiler {
        var l = lex_mod.Lexer.init(src);
        const first = l.next();
        return .{
            .arena = arena,
            .atoms = atoms,
            .lex = l,
            .cur = first,
            .prog = out_prog,
            .base_func_id = base_func_id,
        };
    }

    pub fn deinit(self: *ProgramCompiler) void {
        for (self.scopes.items) |*sc| {
            sc.locals.deinit(self.arena);
            sc.loops.deinit(self.arena);
        }
        self.scopes.deinit(self.arena);
    }

    inline fn scope(self: *ProgramCompiler) *FuncScope {
        return &self.scopes.items[self.scopes.items.len - 1];
    }

    fn advance(self: *ProgramCompiler) Token {
        const prev = self.cur;
        self.cur = self.lex.next();
        return prev;
    }

    fn expect(self: *ProgramCompiler, kind: TokenKind) bool {
        if (self.cur.kind != kind) return false;
        _ = self.advance();
        return true;
    }

    fn emitConstDyn(self: *ProgramCompiler, dv: value_mod.DynVal) ?ValueId {
        const sc = self.scope();
        const cidx: u32 = @intCast(sc.func.const_u64.items.len);
        if (!sc.func.const_u64.append(self.arena, dv.bits)) return null;
        return sc.func.appendInst(self.arena, sc.cur_blk, .{
            .op = .const_dyn,
            .ty = .dyn_val,
            .flags = Opcode.const_dyn.defaultFlags(),
            .aux = cidx,
        });
    }

    fn emitHost(self: *ProgramCompiler, op: JsHostOp, args: []const ValueId) ?ValueId {
        const sc = self.scope();
        return sc.func.emitCallHost(self.arena, sc.cur_blk, @intFromEnum(op), .dyn_val, args);
    }

    fn emitLocalGet(self: *ProgramCompiler, slot: u32) ?ValueId {
        const sc = self.scope();
        return sc.func.appendInst(self.arena, sc.cur_blk, .{
            .op = .local_get,
            .ty = .dyn_val,
            .flags = Opcode.local_get.defaultFlags(),
            .aux = slot,
        });
    }

    fn emitLocalSet(self: *ProgramCompiler, slot: u32, val: ValueId) bool {
        const sc = self.scope();
        return sc.func.appendInst(self.arena, sc.cur_blk, .{
            .op = .local_set,
            .ty = .void,
            .flags = Opcode.local_set.defaultFlags(),
            .arg0 = val,
            .aux = slot,
        }) != null;
    }

    fn emitToBoolI32(self: *ProgramCompiler, val: ValueId) ?ValueId {
        const sc = self.scope();
        const b_dyn = self.emitHost(.to_bool, &.{val}) orelse return null;
        return sc.func.appendInst(self.arena, sc.cur_blk, .{
            .op = .unbox_i32,
            .ty = .i32,
            .flags = Opcode.unbox_i32.defaultFlags(),
            .arg0 = b_dyn,
        });
    }

    fn lookupLocal(self: *const ProgramCompiler, a: atom_mod.Atom) ?u32 {
        const sc = &self.scopes.items[self.scopes.items.len - 1];
        var i = sc.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (sc.locals.items[i].atom == a) return sc.locals.items[i].slot;
        }
        return null;
    }

    fn declareLocal(self: *ProgramCompiler, name: []const u8) ?u32 {
        const a = self.atoms.intern(name) orelse return null;
        if (self.lookupLocal(a)) |existing| return existing;
        const sc = self.scope();
        const slot = sc.func.local_count;
        sc.func.local_count += 1;
        if (!sc.locals.append(self.arena, .{ .atom = a, .slot = slot })) return null;
        return slot;
    }

    fn pushNewFunc(self: *ProgramCompiler, params: []const ParamSpec, is_async: bool, is_gen: bool) ?u32 {
        const f = self.arena.create(func_mod.SrkFunc) orelse return null;
        const fid: u32 = self.base_func_id + @as(u32, @intCast(self.prog.funcs.items.len));
        // Count non-rest formal params; rest param is populated via `get_args_array`.
        var formal_cnt: usize = 0;
        for (params) |p| {
            if (!p.is_rest) formal_cnt += 1;
        }
        const p_len = @min(formal_cnt, 32);
        // Slot 0 is always `this`; params follow at slots `1 .. 1 + p_len`.
        f.* = .{
            .id = fid,
            .param_count = @intCast(1 + p_len),
            .local_count = @intCast(1 + p_len),
            .result_type = .dyn_val,
        };
        const b0 = f.createBlock(self.arena) orelse return null;
        const this_bp = f.emitBlockParam(self.arena, b0, .dyn_val) orelse return null;
        var param_vals: [32]ValueId = undefined;
        for (0..p_len) |idx| {
            param_vals[idx] = f.emitBlockParam(self.arena, b0, .dyn_val) orelse return null;
        }
        if (!self.prog.funcs.append(self.arena, f)) return null;

        const sc: FuncScope = .{
            .func = f,
            .cur_blk = b0,
            .this_slot = 0,
            .is_async = is_async,
            .is_generator = is_gen,
        };
        if (!self.scopes.append(self.arena, sc)) return null;
        // Bind `this` into local slot 0.
        if (!self.emitLocalSet(0, this_bp)) return null;

        // Bind formal & rest parameters + evaluate default initializers if `=== undefined`.
        var fidx: usize = 0;
        for (params) |p| {
            if (p.is_rest) {
                const cidx = self.emitConstDyn(value_mod.DynVal.fromInt32(@intCast(fidx))) orelse return null;
                const rest_arr = self.emitHost(.get_args_array, &.{cidx}) orelse return null;
                const a = self.atoms.intern(p.name) orelse return null;
                const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(a.raw())) orelse return null;
                _ = self.emitHost(.env_def, &.{ ca, rest_arr }) orelse return null;
                continue;
            }
            if (fidx >= p_len) break;
            var pval = param_vals[fidx];
            fidx += 1;

            if (p.has_default and p.default_src.len > 0) {
                const undef_v = self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return null;
                const is_u = self.emitHost(.cmp_strict_eq, &.{ pval, undef_v }) orelse return null;
                const cond_i32 = self.emitToBoolI32(is_u) orelse return null;
                const tmp_slot = self.scope().func.local_count;
                self.scope().func.local_count += 1;
                if (!self.emitLocalSet(tmp_slot, pval)) return null;
                const b_def = self.scope().func.createBlock(self.arena) orelse return null;
                const b_done = self.scope().func.createBlock(self.arena) orelse return null;
                _ = self.scope().func.emitBrIf(self.arena, self.scope().cur_blk, cond_i32, b_def, b_done) orelse return null;

                self.scope().cur_blk = b_def;
                self.scope().func.beginBlock(b_def);
                const saved_l = self.lex;
                const saved_c = self.cur;
                self.lex = lex_mod.Lexer.init(p.default_src);
                self.cur = self.lex.next();
                const dr = self.parseAssignExpr();
                self.lex = saved_l;
                self.cur = saved_c;
                if (dr.isErr()) return null;
                if (!self.emitLocalSet(tmp_slot, dr.ok)) return null;
                _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_done) orelse return null;

                self.scope().cur_blk = b_done;
                self.scope().func.beginBlock(b_done);
                pval = self.emitLocalGet(tmp_slot) orelse return null;
            }

            if (p.destruct_src.len > 0) {
                const saved_l = self.lex;
                const saved_c = self.cur;
                self.lex = lex_mod.Lexer.init(p.destruct_src);
                self.cur = self.lex.next();
                const derr = self.emitDestructureBinding(pval, false);
                self.lex = saved_l;
                self.cur = saved_c;
                if (derr != .none) return null;
            } else {
                const a = self.atoms.intern(p.name) orelse return null;
                const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(a.raw())) orelse return null;
                _ = self.emitHost(.env_def, &.{ ca, pval }) orelse return null;
            }
        }
        return fid;
    }

    fn popFunc(self: *ProgramCompiler, fallback_ret: ?ValueId) errors.VmError {
        const sc = self.scope();
        if (!sc.had_return) {
            var rv = fallback_ret orelse (self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return .out_of_memory);
            if (sc.is_async) {
                rv = self.emitHost(.wrap_async_ret, &.{rv}) orelse return .out_of_memory;
            }
            _ = sc.func.emitRet(self.arena, sc.cur_blk, rv) orelse return .out_of_memory;
        }
        sc.locals.deinit(self.arena);
        sc.loops.deinit(self.arena);
        self.scopes.items.len -= 1;
        return .none;
    }

    fn skipTypeAnnotation(self: *ProgramCompiler) void {
        if (self.cur.kind != .colon) return;
        _ = self.advance();
        self.skipTypeExpr();
    }

    fn skipTypeExpr(self: *ProgramCompiler) void {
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

    fn skipBalancedBraces(self: *ProgramCompiler) void {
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

    /// Compiles a complete JS/TS program (top-level statements + functions + classes).
    /// Returns the value of the last expression statement (like `eval` / `-p`).
    pub fn compileProgram(self: *ProgramCompiler) errors.VmError {
        const entry_id = self.pushNewFunc(&.{}, false, false) orelse return .out_of_memory;
        self.prog.entry_func = entry_id;

        var last_val: ?ValueId = null;
        while (self.cur.kind != .eof) {
            const r = self.parseStmtWithVal();
            if (r.isErr()) return r.err;
            if (r.ok) |v| last_val = v;
        }
        return self.popFunc(last_val);
    }

    fn emitDestructureBinding(self: *ProgramCompiler, val: ValueId, is_top: bool) errors.VmError {
        const def_op: JsHostOp = if (is_top) .set_global else .env_def;
        if (self.cur.kind == .lbrace) {
            _ = self.advance();
            while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
                if (self.cur.kind == .ellipsis) {
                    _ = self.advance();
                    if (!isIdentLike(self.cur.kind)) return .invalid_srk;
                    const rname = self.advance().text;
                    const ra = self.atoms.intern(rname) orelse return .out_of_memory;
                    const cra = self.emitConstDyn(value_mod.DynVal.fromSymbol(ra.raw())) orelse return .out_of_memory;
                    const copy_o = self.emitHost(.new_object, &.{}) orelse return .out_of_memory;
                    _ = self.emitHost(.obj_spread, &.{ copy_o, val }) orelse return .out_of_memory;
                    _ = self.emitHost(def_op, &.{ cra, copy_o }) orelse return .out_of_memory;
                    if (self.cur.kind == .comma) _ = self.advance();
                    continue;
                }
                const k = self.advance().text;
                const ka = self.atoms.intern(k) orelse return .out_of_memory;
                const cka = self.emitConstDyn(value_mod.DynVal.fromSymbol(ka.raw())) orelse return .out_of_memory;
                var pv = self.emitHost(.get_prop, &.{ val, cka }) orelse return .out_of_memory;
                var bname = k;
                var nested = false;
                if (self.cur.kind == .colon) {
                    _ = self.advance();
                    if (self.cur.kind == .lbrace or self.cur.kind == .lbracket) {
                        nested = true;
                        const err = self.emitDestructureBinding(pv, is_top);
                        if (err != .none) return err;
                    } else {
                        bname = self.advance().text;
                    }
                }
                if (!nested) {
                    if (self.cur.kind == .assign) {
                        _ = self.advance();
                        pv = self.emitDefaultIfUndefined(pv) orelse return .invalid_srk;
                    }
                    const ba = self.atoms.intern(bname) orelse return .out_of_memory;
                    const cba = self.emitConstDyn(value_mod.DynVal.fromSymbol(ba.raw())) orelse return .out_of_memory;
                    _ = self.emitHost(def_op, &.{ cba, pv }) orelse return .out_of_memory;
                }
                if (self.cur.kind == .comma) _ = self.advance();
            }
            if (!self.expect(.rbrace)) return .invalid_srk;
            return .none;
        }
        if (self.cur.kind == .lbracket) {
            _ = self.advance();
            var idx: i32 = 0;
            while (self.cur.kind != .rbracket and self.cur.kind != .eof) {
                if (self.cur.kind == .comma) {
                    idx += 1;
                    _ = self.advance();
                    continue;
                }
                if (self.cur.kind == .ellipsis) {
                    _ = self.advance();
                    const rname = self.advance().text;
                    const ra = self.atoms.intern(rname) orelse return .out_of_memory;
                    const cra = self.emitConstDyn(value_mod.DynVal.fromSymbol(ra.raw())) orelse return .out_of_memory;
                    const sl_a = self.atoms.intern("slice") orelse return .out_of_memory;
                    const csl = self.emitConstDyn(value_mod.DynVal.fromSymbol(sl_a.raw())) orelse return .out_of_memory;
                    const cidx = self.emitConstDyn(value_mod.DynVal.fromInt32(idx)) orelse return .out_of_memory;
                    const rest_v = self.emitHost(.call_method, &.{ val, csl, cidx }) orelse return .out_of_memory;
                    _ = self.emitHost(def_op, &.{ cra, rest_v }) orelse return .out_of_memory;
                    if (self.cur.kind == .comma) _ = self.advance();
                    continue;
                }
                const cidx = self.emitConstDyn(value_mod.DynVal.fromInt32(idx)) orelse return .out_of_memory;
                var ev = self.emitHost(.get_elem, &.{ val, cidx }) orelse return .out_of_memory;
                if (self.cur.kind == .lbrace or self.cur.kind == .lbracket) {
                    const err = self.emitDestructureBinding(ev, is_top);
                    if (err != .none) return err;
                } else {
                    const bname = self.advance().text;
                    if (self.cur.kind == .assign) {
                        _ = self.advance();
                        ev = self.emitDefaultIfUndefined(ev) orelse return .invalid_srk;
                    }
                    const ba = self.atoms.intern(bname) orelse return .out_of_memory;
                    const cba = self.emitConstDyn(value_mod.DynVal.fromSymbol(ba.raw())) orelse return .out_of_memory;
                    _ = self.emitHost(def_op, &.{ cba, ev }) orelse return .out_of_memory;
                }
                idx += 1;
                if (self.cur.kind == .comma) _ = self.advance();
            }
            if (!self.expect(.rbracket)) return .invalid_srk;
            return .none;
        }
        return .invalid_srk;
    }

    fn emitDefaultIfUndefined(self: *ProgramCompiler, val: ValueId) ?ValueId {
        const undef_v = self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return null;
        const is_u = self.emitHost(.cmp_strict_eq, &.{ val, undef_v }) orelse return null;
        const cond_i32 = self.emitToBoolI32(is_u) orelse return null;
        const tmp_slot = self.scope().func.local_count;
        self.scope().func.local_count += 1;
        if (!self.emitLocalSet(tmp_slot, val)) return null;
        const b_def = self.scope().func.createBlock(self.arena) orelse return null;
        const b_done = self.scope().func.createBlock(self.arena) orelse return null;
        _ = self.scope().func.emitBrIf(self.arena, self.scope().cur_blk, cond_i32, b_def, b_done) orelse return null;

        self.scope().cur_blk = b_def;
        self.scope().func.beginBlock(b_def);
        const dr = self.parseAssignExpr();
        if (dr.isErr()) return null;
        if (!self.emitLocalSet(tmp_slot, dr.ok)) return null;
        _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_done) orelse return null;

        self.scope().cur_blk = b_done;
        self.scope().func.beginBlock(b_done);
        return self.emitLocalGet(tmp_slot);
    }

    fn parseStmtWithVal(self: *ProgramCompiler) errors.Result(?ValueId) {
        switch (self.cur.kind) {
            .semi => {
                _ = self.advance();
                return .{ .ok = null };
            },
            .kw_import => {
                _ = self.advance();
                // Dynamic `import(spec)` or `import.meta` as statement expression
                if (self.cur.kind == .lparen or self.cur.kind == .dot) {
                    const saved_l = self.lex;
                    const saved_c = self.cur;
                    _ = saved_l;
                    _ = saved_c;
                    if (self.cur.kind == .lparen) {
                        const imp_a = self.atoms.intern("__mohabbatDynamicImport") orelse return .{ .err = .out_of_memory };
                        const cimp = self.emitConstDyn(value_mod.DynVal.fromSymbol(imp_a.raw())) orelse return .{ .err = .out_of_memory };
                        const imp_fn = self.emitHost(.env_get, &.{cimp}) orelse return .{ .err = .out_of_memory };
                        const undef_t = self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return .{ .err = .out_of_memory };
                        const cr = self.parseCallArgsAndEmit(.call_val, .call_val_spread, imp_fn, undef_t);
                        if (cr.isErr()) return .{ .err = cr.err };
                        if (self.cur.kind == .semi) _ = self.advance();
                        return .{ .ok = cr.ok };
                    }
                    return .{ .ok = null };
                }
                // Static ESM `import`:
                // `import 'mod'`, `import def from 'mod'`, `import * as ns from 'mod'`, `import { a, b as c } from 'mod'`
                var def_name: ?[]const u8 = null;
                var ns_name: ?[]const u8 = null;
                var named_src: [16][]const u8 = undefined;
                var named_dst: [16][]const u8 = undefined;
                var named_cnt: usize = 0;

                if (self.cur.kind == .string_lit) {
                    // side-effect import `import 'mod'`
                } else {
                    if (isIdentLike(self.cur.kind)) {
                        def_name = self.advance().text;
                        if (self.cur.kind == .comma) _ = self.advance();
                    }
                    if (self.cur.kind == .star) {
                        _ = self.advance();
                        if (self.cur.kind == .kw_as) _ = self.advance();
                        if (isIdentLike(self.cur.kind)) ns_name = self.advance().text;
                    } else if (self.cur.kind == .lbrace) {
                        _ = self.advance();
                        while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
                            const orig = self.advance().text;
                            var local_n = orig;
                            if (self.cur.kind == .kw_as) {
                                _ = self.advance();
                                local_n = self.advance().text;
                            }
                            if (named_cnt < named_src.len) {
                                named_src[named_cnt] = orig;
                                named_dst[named_cnt] = local_n;
                                named_cnt += 1;
                            }
                            if (self.cur.kind == .comma) _ = self.advance();
                        }
                        _ = self.expect(.rbrace);
                    }
                    // contextual `from`
                    if (isIdentLike(self.cur.kind) and std.mem.eql(u8, self.cur.text, "from")) {
                        _ = self.advance();
                    }
                }
                if (self.cur.kind != .string_lit) return .{ .err = .invalid_srk };
                const spec_tok = self.advance();
                if (self.cur.kind == .semi) _ = self.advance();

                const imp_a = self.atoms.intern("__mohabbatImportSync") orelse return .{ .err = .out_of_memory };
                const cimp = self.emitConstDyn(value_mod.DynVal.fromSymbol(imp_a.raw())) orelse return .{ .err = .out_of_memory };
                const imp_fn = self.emitHost(.env_get, &.{cimp}) orelse return .{ .err = .out_of_memory };
                const sa = self.atoms.intern(spec_tok.text) orelse return .{ .err = .out_of_memory };
                const csa = self.emitConstDyn(value_mod.DynVal.fromSymbol(sa.raw())) orelse return .{ .err = .out_of_memory };
                const spec_s = self.emitHost(.new_string, &.{csa}) orelse return .{ .err = .out_of_memory };
                const undef_t = self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return .{ .err = .out_of_memory };
                const mod_ns = self.emitHost(.call_val, &.{ imp_fn, undef_t, spec_s }) orelse return .{ .err = .out_of_memory };
                const def_op: JsHostOp = if (self.scopes.items.len == 1) .set_global else .env_def;

                if (ns_name) |nn| {
                    const na = self.atoms.intern(nn) orelse return .{ .err = .out_of_memory };
                    const cna = self.emitConstDyn(value_mod.DynVal.fromSymbol(na.raw())) orelse return .{ .err = .out_of_memory };
                    _ = self.emitHost(def_op, &.{ cna, mod_ns }) orelse return .{ .err = .out_of_memory };
                }
                if (def_name) |dn| {
                    const da = self.atoms.intern("default") orelse return .{ .err = .out_of_memory };
                    const cda = self.emitConstDyn(value_mod.DynVal.fromSymbol(da.raw())) orelse return .{ .err = .out_of_memory };
                    const dv = self.emitHost(.get_prop, &.{ mod_ns, cda }) orelse return .{ .err = .out_of_memory };
                    const bna = self.atoms.intern(dn) orelse return .{ .err = .out_of_memory };
                    const cbna = self.emitConstDyn(value_mod.DynVal.fromSymbol(bna.raw())) orelse return .{ .err = .out_of_memory };
                    _ = self.emitHost(def_op, &.{ cbna, dv }) orelse return .{ .err = .out_of_memory };
                }
                for (0..named_cnt) |ni| {
                    const ka = self.atoms.intern(named_src[ni]) orelse return .{ .err = .out_of_memory };
                    const cka = self.emitConstDyn(value_mod.DynVal.fromSymbol(ka.raw())) orelse return .{ .err = .out_of_memory };
                    const pv = self.emitHost(.get_prop, &.{ mod_ns, cka }) orelse return .{ .err = .out_of_memory };
                    const ba = self.atoms.intern(named_dst[ni]) orelse return .{ .err = .out_of_memory };
                    const cba = self.emitConstDyn(value_mod.DynVal.fromSymbol(ba.raw())) orelse return .{ .err = .out_of_memory };
                    _ = self.emitHost(def_op, &.{ cba, pv }) orelse return .{ .err = .out_of_memory };
                }
                return .{ .ok = null };
            },
            .kw_export => {
                _ = self.advance();
                const exp_a = self.atoms.intern("__esmExports") orelse return .{ .err = .out_of_memory };
                const cexp = self.emitConstDyn(value_mod.DynVal.fromSymbol(exp_a.raw())) orelse return .{ .err = .out_of_memory };
                if (self.cur.kind == .kw_default) {
                    _ = self.advance();
                    const vr = self.parseAssignExpr();
                    if (vr.isErr()) return .{ .err = vr.err };
                    const exp_obj = self.emitHost(.env_get, &.{cexp}) orelse return .{ .err = .out_of_memory };
                    const da = self.atoms.intern("default") orelse return .{ .err = .out_of_memory };
                    const cda = self.emitConstDyn(value_mod.DynVal.fromSymbol(da.raw())) orelse return .{ .err = .out_of_memory };
                    _ = self.emitHost(.set_prop, &.{ exp_obj, cda, vr.ok }) orelse return .{ .err = .out_of_memory };
                    if (self.cur.kind == .semi) _ = self.advance();
                    return .{ .ok = null };
                }
                if (self.cur.kind == .lbrace) {
                    _ = self.advance();
                    const exp_obj = self.emitHost(.env_get, &.{cexp}) orelse return .{ .err = .out_of_memory };
                    while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
                        const local_n = self.advance().text;
                        var out_n = local_n;
                        if (self.cur.kind == .kw_as) {
                            _ = self.advance();
                            out_n = self.advance().text;
                        }
                        const la = self.atoms.intern(local_n) orelse return .{ .err = .out_of_memory };
                        const cla = self.emitConstDyn(value_mod.DynVal.fromSymbol(la.raw())) orelse return .{ .err = .out_of_memory };
                        const lv = self.emitHost(.env_get, &.{cla}) orelse return .{ .err = .out_of_memory };
                        const oa = self.atoms.intern(out_n) orelse return .{ .err = .out_of_memory };
                        const coa = self.emitConstDyn(value_mod.DynVal.fromSymbol(oa.raw())) orelse return .{ .err = .out_of_memory };
                        _ = self.emitHost(.set_prop, &.{ exp_obj, coa, lv }) orelse return .{ .err = .out_of_memory };
                        if (self.cur.kind == .comma) _ = self.advance();
                    }
                    _ = self.expect(.rbrace);
                    if (self.cur.kind == .semi) _ = self.advance();
                    return .{ .ok = null };
                }
                // `export const/let/var/function/class name ...`
                const saved_l = self.lex;
                const saved_c = self.cur;
                var decl_name: ?[]const u8 = null;
                if (self.cur.kind == .kw_const or self.cur.kind == .kw_let or self.cur.kind == .kw_var or self.cur.kind == .kw_function or self.cur.kind == .kw_class) {
                    _ = self.advance();
                    if (isIdentLike(self.cur.kind)) decl_name = self.cur.text;
                } else if (self.cur.kind == .kw_async) {
                    _ = self.advance();
                    if (self.cur.kind == .kw_function) {
                        _ = self.advance();
                        if (isIdentLike(self.cur.kind)) decl_name = self.cur.text;
                    }
                }
                self.lex = saved_l;
                self.cur = saved_c;
                const sr = self.parseStmtWithVal();
                if (sr.isErr()) return sr;
                if (decl_name) |dn| {
                    const exp_obj = self.emitHost(.env_get, &.{cexp}) orelse return .{ .err = .out_of_memory };
                    const da = self.atoms.intern(dn) orelse return .{ .err = .out_of_memory };
                    const cda = self.emitConstDyn(value_mod.DynVal.fromSymbol(da.raw())) orelse return .{ .err = .out_of_memory };
                    const dv = self.emitHost(.env_get, &.{cda}) orelse return .{ .err = .out_of_memory };
                    _ = self.emitHost(.set_prop, &.{ exp_obj, cda, dv }) orelse return .{ .err = .out_of_memory };
                }
                return .{ .ok = null };
            },
            .kw_interface => {
                _ = self.advance();
                if (self.cur.kind == .ident) _ = self.advance();
                self.skipBalancedBraces();
                return .{ .ok = null };
            },
            .kw_type => {
                _ = self.advance();
                while (self.cur.kind != .eof and self.cur.kind != .semi and !self.cur.had_newline_before) {
                    _ = self.advance();
                }
                if (self.cur.kind == .semi) _ = self.advance();
                return .{ .ok = null };
            },
            .lbrace => {
                _ = self.advance();
                var last: ?ValueId = null;
                while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
                    const r = self.parseStmtWithVal();
                    if (r.isErr()) return r;
                    if (r.ok) |v| last = v;
                }
                if (!self.expect(.rbrace)) return .{ .err = .invalid_srk };
                return .{ .ok = last };
            },
            .kw_function, .kw_async => {
                // `async` could be a variable name or `async () => ...` expression!
                if (self.cur.kind == .kw_async) {
                    const saved_l = self.lex;
                    const saved_c = self.cur;
                    _ = self.advance();
                    if (self.cur.kind == .kw_function) {
                        const r = self.parseFunctionExprOrDecl(true, true);
                        if (r.isErr()) return .{ .err = r.err };
                        return .{ .ok = null };
                    }
                    self.lex = saved_l;
                    self.cur = saved_c;
                    const er = self.parseExpr();
                    if (er.isErr()) return .{ .err = er.err };
                    if (self.cur.kind == .semi) _ = self.advance();
                    return .{ .ok = er.ok };
                }
                const r = self.parseFunctionExprOrDecl(true, false);
                if (r.isErr()) return .{ .err = r.err };
                return .{ .ok = null };
            },
            .kw_class => {
                const err = self.parseClassDecl();
                if (err != .none) return .{ .err = err };
                return .{ .ok = null };
            },
            .kw_let, .kw_const, .kw_var => {
                const is_top = (self.scopes.items.len == 1);
                _ = self.advance();
                while (true) {
                    if (self.cur.kind == .lbrace or self.cur.kind == .lbracket) {
                        // Scan balanced destructuring pattern, evaluate RHS, then emit bindings.
                        const pat_start = self.cur.start;
                        var depth: u32 = 0;
                        const open_k = self.cur.kind;
                        const close_k: TokenKind = if (open_k == .lbrace) .rbrace else .rbracket;
                        while (self.cur.kind != .eof) {
                            if (self.cur.kind == open_k) depth += 1 else if (self.cur.kind == close_k) {
                                depth -= 1;
                                _ = self.advance();
                                if (depth == 0) break;
                                continue;
                            }
                            _ = self.advance();
                        }
                        const pat_end = self.cur.start;
                        const pat_src = self.lex.src[pat_start..pat_end];
                        if (!self.expect(.assign)) return .{ .err = .invalid_srk };
                        const er = self.parseAssignExpr();
                        if (er.isErr()) return .{ .err = er.err };
                        const saved_l = self.lex;
                        const saved_c = self.cur;
                        self.lex = lex_mod.Lexer.init(pat_src);
                        self.cur = self.lex.next();
                        const derr = self.emitDestructureBinding(er.ok, is_top);
                        self.lex = saved_l;
                        self.cur = saved_c;
                        if (derr != .none) return .{ .err = derr };
                    } else {
                        if (!isIdentLike(self.cur.kind)) return .{ .err = .invalid_srk };
                        const vname = self.advance().text;
                        self.skipTypeAnnotation();
                        const init_v: ValueId = if (self.cur.kind == .assign) blk_i: {
                            _ = self.advance();
                            const er = self.parseAssignExpr();
                            if (er.isErr()) return .{ .err = er.err };
                            break :blk_i er.ok;
                        } else (self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return .{ .err = .out_of_memory });

                        const a = self.atoms.intern(vname) orelse return .{ .err = .out_of_memory };
                        const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(a.raw())) orelse return .{ .err = .out_of_memory };
                        _ = self.emitHost(if (is_top) .set_global else .env_def, &.{ ca, init_v }) orelse return .{ .err = .out_of_memory };
                    }
                    if (self.cur.kind == .comma) {
                        _ = self.advance();
                        continue;
                    }
                    break;
                }
                if (self.cur.kind == .semi) _ = self.advance();
                return .{ .ok = null };
            },
            .kw_return => {
                _ = self.advance();
                var rv: ValueId = if (self.cur.kind != .semi and self.cur.kind != .rbrace and self.cur.kind != .eof and !self.cur.had_newline_before) blk_r: {
                    const er = self.parseExpr();
                    if (er.isErr()) return .{ .err = er.err };
                    break :blk_r er.ok;
                } else (self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return .{ .err = .out_of_memory });
                const sc = self.scope();
                if (sc.is_async) {
                    rv = self.emitHost(.wrap_async_ret, &.{rv}) orelse return .{ .err = .out_of_memory };
                }
                _ = sc.func.emitRet(self.arena, sc.cur_blk, rv) orelse return .{ .err = .out_of_memory };
                sc.had_return = true;
                if (self.cur.kind == .semi) _ = self.advance();
                return .{ .ok = null };
            },
            .kw_throw => {
                _ = self.advance();
                const er = self.parseExpr();
                if (er.isErr()) return .{ .err = er.err };
                _ = self.emitHost(.throw_val, &.{er.ok}) orelse return .{ .err = .out_of_memory };
                if (self.cur.kind == .semi) _ = self.advance();
                return .{ .ok = null };
            },
            .kw_try => {
                _ = self.advance();
                const sc = self.scope();
                const b_catch = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                const b_done = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                const c_blk_id = self.emitConstDyn(value_mod.DynVal.fromInt32(@intCast(b_catch.index()))) orelse return .{ .err = .out_of_memory };
                _ = self.emitHost(.try_push, &.{c_blk_id}) orelse return .{ .err = .out_of_memory };

                const saved_ret = self.scope().had_return;
                self.scope().had_return = false;
                const tr = self.parseStmtWithVal();
                if (tr.isErr()) return tr;
                if (!self.scope().had_return) {
                    _ = self.emitHost(.try_pop, &.{}) orelse return .{ .err = .out_of_memory };
                    _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_done) orelse return .{ .err = .out_of_memory };
                }

                // Catch block
                self.scope().cur_blk = b_catch;
                self.scope().func.beginBlock(b_catch);
                self.scope().had_return = false;
                const thrown_v = self.emitHost(.catch_take, &.{}) orelse return .{ .err = .out_of_memory };
                if (self.cur.kind == .kw_catch) {
                    _ = self.advance();
                    if (self.cur.kind == .lparen) {
                        _ = self.advance();
                        if (self.cur.kind == .ident) {
                            const ename = self.advance().text;
                            const ea = self.atoms.intern(ename) orelse return .{ .err = .out_of_memory };
                            const cea = self.emitConstDyn(value_mod.DynVal.fromSymbol(ea.raw())) orelse return .{ .err = .out_of_memory };
                            _ = self.emitHost(.env_def, &.{ cea, thrown_v }) orelse return .{ .err = .out_of_memory };
                        }
                        _ = self.expect(.rparen);
                    }
                    const cr = self.parseStmtWithVal();
                    if (cr.isErr()) return cr;
                }
                if (!self.scope().had_return) {
                    _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_done) orelse return .{ .err = .out_of_memory };
                }

                self.scope().cur_blk = b_done;
                self.scope().func.beginBlock(b_done);
                self.scope().had_return = saved_ret;
                if (self.cur.kind == .kw_finally) {
                    _ = self.advance();
                    const fr = self.parseStmtWithVal();
                    if (fr.isErr()) return fr;
                }
                return .{ .ok = null };
            },
            .kw_switch => {
                _ = self.advance();
                if (!self.expect(.lparen)) return .{ .err = .invalid_srk };
                const disc = self.parseExpr();
                if (disc.isErr()) return .{ .err = disc.err };
                if (!self.expect(.rparen)) return .{ .err = .invalid_srk };
                if (!self.expect(.lbrace)) return .{ .err = .invalid_srk };

                const sc = self.scope();
                const lbl = self.pending_label;
                self.pending_label = .none;
                const disc_slot = sc.func.local_count;
                sc.func.local_count += 1;
                const matched_slot = sc.func.local_count;
                sc.func.local_count += 1;
                if (!self.emitLocalSet(disc_slot, disc.ok)) return .{ .err = .out_of_memory };
                const c0 = self.emitConstDyn(value_mod.DynVal.fromInt32(0)) orelse return .{ .err = .out_of_memory };
                if (!self.emitLocalSet(matched_slot, c0)) return .{ .err = .out_of_memory };
                const b_exit = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                if (!sc.loops.append(self.arena, .{ .break_blk = b_exit, .continue_blk = b_exit, .label = lbl })) return .{ .err = .out_of_memory };

                while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
                    if (self.cur.kind == .kw_case) {
                        _ = self.advance();
                        const cv = self.parseExpr();
                        if (cv.isErr()) return .{ .err = cv.err };
                        if (!self.expect(.colon)) return .{ .err = .invalid_srk };
                        const m_cur = self.emitLocalGet(matched_slot) orelse return .{ .err = .out_of_memory };
                        const m_i32 = self.emitToBoolI32(m_cur) orelse return .{ .err = .out_of_memory };
                        const b_cmp = self.scope().func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                        const b_body = self.scope().func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                        const b_next = self.scope().func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                        _ = self.scope().func.emitBrIf(self.arena, self.scope().cur_blk, m_i32, b_body, b_cmp) orelse return .{ .err = .out_of_memory };

                        self.scope().cur_blk = b_cmp;
                        self.scope().func.beginBlock(b_cmp);
                        const dv = self.emitLocalGet(disc_slot) orelse return .{ .err = .out_of_memory };
                        const eq = self.emitHost(.cmp_strict_eq, &.{ dv, cv.ok }) orelse return .{ .err = .out_of_memory };
                        const eq_i32 = self.emitToBoolI32(eq) orelse return .{ .err = .out_of_memory };
                        _ = self.scope().func.emitBrIf(self.arena, self.scope().cur_blk, eq_i32, b_body, b_next) orelse return .{ .err = .out_of_memory };

                        self.scope().cur_blk = b_body;
                        self.scope().func.beginBlock(b_body);
                        const c1 = self.emitConstDyn(value_mod.DynVal.fromInt32(1)) orelse return .{ .err = .out_of_memory };
                        if (!self.emitLocalSet(matched_slot, c1)) return .{ .err = .out_of_memory };
                        self.scope().had_return = false;
                        while (self.cur.kind != .kw_case and self.cur.kind != .kw_default and self.cur.kind != .rbrace and self.cur.kind != .eof) {
                            const sr = self.parseStmtWithVal();
                            if (sr.isErr()) return sr;
                        }
                        if (!self.scope().had_return) {
                            _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_next) orelse return .{ .err = .out_of_memory };
                        }
                        self.scope().cur_blk = b_next;
                        self.scope().func.beginBlock(b_next);
                        self.scope().had_return = false;
                    } else if (self.cur.kind == .kw_default) {
                        _ = self.advance();
                        if (!self.expect(.colon)) return .{ .err = .invalid_srk };
                        const c1 = self.emitConstDyn(value_mod.DynVal.fromInt32(1)) orelse return .{ .err = .out_of_memory };
                        if (!self.emitLocalSet(matched_slot, c1)) return .{ .err = .out_of_memory };
                        while (self.cur.kind != .kw_case and self.cur.kind != .rbrace and self.cur.kind != .eof) {
                            const sr = self.parseStmtWithVal();
                            if (sr.isErr()) return sr;
                        }
                    } else {
                        _ = self.advance();
                    }
                }
                if (!self.expect(.rbrace)) return .{ .err = .invalid_srk };
                if (!self.scope().had_return) {
                    _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_exit) orelse return .{ .err = .out_of_memory };
                }
                self.scope().loops.items.len -= 1;
                self.scope().cur_blk = b_exit;
                self.scope().func.beginBlock(b_exit);
                self.scope().had_return = false;
                return .{ .ok = null };
            },
            .kw_break => {
                _ = self.advance();
                var want_lbl: atom_mod.Atom = .none;
                if (!self.cur.had_newline_before and isIdentLike(self.cur.kind)) {
                    want_lbl = self.atoms.intern(self.advance().text) orelse return .{ .err = .out_of_memory };
                }
                const sc = self.scope();
                if (sc.loops.items.len == 0) return .{ .err = .invalid_srk };
                var target = sc.loops.items[sc.loops.items.len - 1].break_blk;
                if (want_lbl != .none) {
                    var li = sc.loops.items.len;
                    while (li > 0) {
                        li -= 1;
                        if (sc.loops.items[li].label == want_lbl) {
                            target = sc.loops.items[li].break_blk;
                            break;
                        }
                    }
                }
                _ = sc.func.emitBr(self.arena, sc.cur_blk, target) orelse return .{ .err = .out_of_memory };
                sc.had_return = true;
                if (self.cur.kind == .semi) _ = self.advance();
                return .{ .ok = null };
            },
            .kw_continue => {
                _ = self.advance();
                var want_lbl: atom_mod.Atom = .none;
                if (!self.cur.had_newline_before and isIdentLike(self.cur.kind)) {
                    want_lbl = self.atoms.intern(self.advance().text) orelse return .{ .err = .out_of_memory };
                }
                const sc = self.scope();
                if (sc.loops.items.len == 0) return .{ .err = .invalid_srk };
                var target = sc.loops.items[sc.loops.items.len - 1].continue_blk;
                if (want_lbl != .none) {
                    var li = sc.loops.items.len;
                    while (li > 0) {
                        li -= 1;
                        if (sc.loops.items[li].label == want_lbl) {
                            target = sc.loops.items[li].continue_blk;
                            break;
                        }
                    }
                }
                _ = sc.func.emitBr(self.arena, sc.cur_blk, target) orelse return .{ .err = .out_of_memory };
                sc.had_return = true;
                if (self.cur.kind == .semi) _ = self.advance();
                return .{ .ok = null };
            },
            .kw_if => {
                _ = self.advance();
                if (!self.expect(.lparen)) return .{ .err = .invalid_srk };
                const cond = self.parseExpr();
                if (cond.isErr()) return .{ .err = cond.err };
                if (!self.expect(.rparen)) return .{ .err = .invalid_srk };
                const cond_i32 = self.emitToBoolI32(cond.ok) orelse return .{ .err = .out_of_memory };

                const sc = self.scope();
                const b_then = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                const b_else = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                const b_join = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                _ = sc.func.emitBrIf(self.arena, sc.cur_blk, cond_i32, b_then, b_else) orelse return .{ .err = .out_of_memory };

                sc.cur_blk = b_then;
                sc.func.beginBlock(b_then);
                const saved_ret = sc.had_return;
                sc.had_return = false;
                const rt = self.parseStmtWithVal();
                if (rt.isErr()) return rt;
                const then_ret = self.scope().had_return;
                if (!then_ret) _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_join) orelse return .{ .err = .out_of_memory };

                self.scope().cur_blk = b_else;
                self.scope().func.beginBlock(b_else);
                self.scope().had_return = false;
                if (self.cur.kind == .kw_else) {
                    _ = self.advance();
                    const re = self.parseStmtWithVal();
                    if (re.isErr()) return re;
                }
                const else_ret = self.scope().had_return;
                if (!else_ret) _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_join) orelse return .{ .err = .out_of_memory };

                self.scope().cur_blk = b_join;
                self.scope().func.beginBlock(b_join);
                self.scope().had_return = saved_ret or (then_ret and else_ret);
                return .{ .ok = null };
            },
            .kw_while => {
                _ = self.advance();
                if (!self.expect(.lparen)) return .{ .err = .invalid_srk };
                const sc = self.scope();
                const b_cond = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                const b_body = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                const b_exit = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };

                _ = sc.func.emitBr(self.arena, sc.cur_blk, b_cond) orelse return .{ .err = .out_of_memory };
                sc.cur_blk = b_cond;
                sc.func.beginBlock(b_cond);
                _ = sc.func.emitSafepointPoll(self.arena, sc.cur_blk) orelse return .{ .err = .out_of_memory };
                const cond = self.parseExpr();
                if (cond.isErr()) return .{ .err = cond.err };
                if (!self.expect(.rparen)) return .{ .err = .invalid_srk };
                const cond_i32 = self.emitToBoolI32(cond.ok) orelse return .{ .err = .out_of_memory };
                _ = self.scope().func.emitBrIf(self.arena, self.scope().cur_blk, cond_i32, b_body, b_exit) orelse return .{ .err = .out_of_memory };

                const lbl = self.pending_label;
                self.pending_label = .none;
                if (!self.scope().loops.append(self.arena, .{ .break_blk = b_exit, .continue_blk = b_cond, .label = lbl })) return .{ .err = .out_of_memory };
                self.scope().cur_blk = b_body;
                self.scope().func.beginBlock(b_body);
                const saved_ret = self.scope().had_return;
                self.scope().had_return = false;
                const rb = self.parseStmtWithVal();
                if (rb.isErr()) return rb;
                if (!self.scope().had_return) _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_cond) orelse return .{ .err = .out_of_memory };
                self.scope().loops.items.len -= 1;

                self.scope().cur_blk = b_exit;
                self.scope().func.beginBlock(b_exit);
                self.scope().had_return = saved_ret;
                return .{ .ok = null };
            },
            .kw_do => {
                _ = self.advance();
                const sc = self.scope();
                const b_body = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                const b_cond = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                const b_exit = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };

                _ = sc.func.emitBr(self.arena, sc.cur_blk, b_body) orelse return .{ .err = .out_of_memory };
                const lbl = self.pending_label;
                self.pending_label = .none;
                if (!sc.loops.append(self.arena, .{ .break_blk = b_exit, .continue_blk = b_cond, .label = lbl })) return .{ .err = .out_of_memory };
                sc.cur_blk = b_body;
                sc.func.beginBlock(b_body);
                const saved_ret = sc.had_return;
                sc.had_return = false;
                const rb = self.parseStmtWithVal();
                if (rb.isErr()) return rb;
                if (!self.scope().had_return) _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_cond) orelse return .{ .err = .out_of_memory };
                self.scope().loops.items.len -= 1;

                self.scope().cur_blk = b_cond;
                self.scope().func.beginBlock(b_cond);
                _ = self.scope().func.emitSafepointPoll(self.arena, self.scope().cur_blk) orelse return .{ .err = .out_of_memory };
                if (!self.expect(.kw_while)) return .{ .err = .invalid_srk };
                if (!self.expect(.lparen)) return .{ .err = .invalid_srk };
                const cond = self.parseExpr();
                if (cond.isErr()) return .{ .err = cond.err };
                if (!self.expect(.rparen)) return .{ .err = .invalid_srk };
                if (self.cur.kind == .semi) _ = self.advance();
                const cond_i32 = self.emitToBoolI32(cond.ok) orelse return .{ .err = .out_of_memory };
                _ = self.scope().func.emitBrIf(self.arena, self.scope().cur_blk, cond_i32, b_body, b_exit) orelse return .{ .err = .out_of_memory };

                self.scope().cur_blk = b_exit;
                self.scope().func.beginBlock(b_exit);
                self.scope().had_return = saved_ret;
                return .{ .ok = null };
            },
            .kw_for => {
                const lbl = self.pending_label;
                self.pending_label = .none;
                _ = self.advance();
                var is_for_await = false;
                if (self.cur.kind == .kw_await) {
                    is_for_await = true;
                    _ = self.advance();
                }
                if (!self.expect(.lparen)) return .{ .err = .invalid_srk };

                // Check for `for ([const|let|var] <ident | destruct> of|in expr)`
                const saved_lex = self.lex;
                const saved_cur = self.cur;
                var is_for_of_in = false;
                var is_for_in = false;
                var loop_var: []const u8 = "";
                var loop_destruct: []const u8 = "";
                if (self.cur.kind == .kw_let or self.cur.kind == .kw_const or self.cur.kind == .kw_var) {
                    _ = self.advance();
                }
                if (self.cur.kind == .lbracket or self.cur.kind == .lbrace) {
                    const p_start = self.cur.start;
                    const open_k = self.cur.kind;
                    const close_k: TokenKind = if (open_k == .lbrace) .rbrace else .rbracket;
                    var d: u32 = 0;
                    while (self.cur.kind != .eof) {
                        if (self.cur.kind == open_k) d += 1 else if (self.cur.kind == close_k) {
                            d -= 1;
                            _ = self.advance();
                            if (d == 0) break;
                            continue;
                        }
                        _ = self.advance();
                    }
                    const p_end = self.cur.start;
                    if (self.cur.kind == .kw_of or self.cur.kind == .kw_in) {
                        is_for_of_in = true;
                        is_for_in = (self.cur.kind == .kw_in);
                        loop_destruct = self.lex.src[p_start..p_end];
                        _ = self.advance();
                    }
                } else if (isIdentLike(self.cur.kind)) {
                    loop_var = self.advance().text;
                    if (self.cur.kind == .kw_of or self.cur.kind == .kw_in) {
                        is_for_of_in = true;
                        is_for_in = (self.cur.kind == .kw_in);
                        _ = self.advance();
                    }
                }
                if (is_for_of_in) {
                    const iter_expr = self.parseExpr();
                    if (iter_expr.isErr()) return .{ .err = iter_expr.err };
                    if (!self.expect(.rparen)) return .{ .err = .invalid_srk };
                    if (is_for_await) {
                        // `for await (const x of iterable)` using `[Symbol.asyncIterator]()` + `await it.next()`
                        const it_v = self.emitHost(.get_async_iter, &.{iter_expr.ok}) orelse return .{ .err = .out_of_memory };
                        const sc = self.scope();
                        const it_slot = sc.func.local_count;
                        sc.func.local_count += 1;
                        if (!self.emitLocalSet(it_slot, it_v)) return .{ .err = .out_of_memory };

                        const b_cond = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                        const b_body = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                        const b_exit = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };

                        _ = sc.func.emitBr(self.arena, sc.cur_blk, b_cond) orelse return .{ .err = .out_of_memory };
                        sc.cur_blk = b_cond;
                        sc.func.beginBlock(b_cond);
                        _ = sc.func.emitSafepointPoll(self.arena, sc.cur_blk) orelse return .{ .err = .out_of_memory };
                        const cur_it = self.emitLocalGet(it_slot) orelse return .{ .err = .out_of_memory };
                        const next_a = self.atoms.intern("next") orelse return .{ .err = .out_of_memory };
                        const cnext = self.emitConstDyn(value_mod.DynVal.fromSymbol(next_a.raw())) orelse return .{ .err = .out_of_memory };
                        const step_p = self.emitHost(.call_method, &.{ cur_it, cnext }) orelse return .{ .err = .out_of_memory };
                        const step_r = self.emitHost(.await_val, &.{step_p}) orelse return .{ .err = .out_of_memory };
                        const done_a = self.atoms.intern("done") orelse return .{ .err = .out_of_memory };
                        const cdone = self.emitConstDyn(value_mod.DynVal.fromSymbol(done_a.raw())) orelse return .{ .err = .out_of_memory };
                        const done_v = self.emitHost(.get_prop, &.{ step_r, cdone }) orelse return .{ .err = .out_of_memory };
                        const done_i32 = self.emitToBoolI32(done_v) orelse return .{ .err = .out_of_memory };
                        const val_slot = self.scope().func.local_count;
                        self.scope().func.local_count += 1;
                        const val_a = self.atoms.intern("value") orelse return .{ .err = .out_of_memory };
                        const cval = self.emitConstDyn(value_mod.DynVal.fromSymbol(val_a.raw())) orelse return .{ .err = .out_of_memory };
                        const elem_v = self.emitHost(.get_prop, &.{ step_r, cval }) orelse return .{ .err = .out_of_memory };
                        if (!self.emitLocalSet(val_slot, elem_v)) return .{ .err = .out_of_memory };
                        _ = self.scope().func.emitBrIf(self.arena, self.scope().cur_blk, done_i32, b_exit, b_body) orelse return .{ .err = .out_of_memory };

                        if (!self.scope().loops.append(self.arena, .{ .break_blk = b_exit, .continue_blk = b_cond, .label = lbl })) return .{ .err = .out_of_memory };
                        self.scope().cur_blk = b_body;
                        self.scope().func.beginBlock(b_body);
                        const ev_got = self.emitLocalGet(val_slot) orelse return .{ .err = .out_of_memory };
                        if (loop_destruct.len > 0) {
                            const sl = self.lex;
                            const sc_tok = self.cur;
                            self.lex = lex_mod.Lexer.init(loop_destruct);
                            self.cur = self.lex.next();
                            const derr = self.emitDestructureBinding(ev_got, self.scopes.items.len == 1);
                            self.lex = sl;
                            self.cur = sc_tok;
                            if (derr != .none) return .{ .err = derr };
                        } else {
                            const va = self.atoms.intern(loop_var) orelse return .{ .err = .out_of_memory };
                            const cva = self.emitConstDyn(value_mod.DynVal.fromSymbol(va.raw())) orelse return .{ .err = .out_of_memory };
                            _ = self.emitHost(if (self.scopes.items.len == 1) .set_global else .env_def, &.{ cva, ev_got }) orelse return .{ .err = .out_of_memory };
                        }
                        const saved_ret = self.scope().had_return;
                        self.scope().had_return = false;
                        const rb = self.parseStmtWithVal();
                        if (rb.isErr()) return rb;
                        if (!self.scope().had_return) _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_cond) orelse return .{ .err = .out_of_memory };
                        self.scope().loops.items.len -= 1;

                        self.scope().cur_blk = b_exit;
                        self.scope().func.beginBlock(b_exit);
                        self.scope().had_return = saved_ret;
                        return .{ .ok = null };
                    }
                    const arr_v = self.emitHost(if (is_for_in) .iter_keys else .iter_values, &.{iter_expr.ok}) orelse return .{ .err = .out_of_memory };
                    const len_a = self.atoms.intern("length") orelse return .{ .err = .out_of_memory };
                    const clen_a = self.emitConstDyn(value_mod.DynVal.fromSymbol(len_a.raw())) orelse return .{ .err = .out_of_memory };
                    const len_v = self.emitHost(.get_prop, &.{ arr_v, clen_a }) orelse return .{ .err = .out_of_memory };

                    const sc = self.scope();
                    const arr_slot = sc.func.local_count;
                    sc.func.local_count += 1;
                    const idx_slot = sc.func.local_count;
                    sc.func.local_count += 1;
                    const len_slot = sc.func.local_count;
                    sc.func.local_count += 1;
                    if (!self.emitLocalSet(arr_slot, arr_v)) return .{ .err = .out_of_memory };
                    if (!self.emitLocalSet(len_slot, len_v)) return .{ .err = .out_of_memory };
                    const c0 = self.emitConstDyn(value_mod.DynVal.fromInt32(0)) orelse return .{ .err = .out_of_memory };
                    if (!self.emitLocalSet(idx_slot, c0)) return .{ .err = .out_of_memory };

                    const b_cond = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                    const b_body = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                    const b_step = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                    const b_exit = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };

                    _ = sc.func.emitBr(self.arena, sc.cur_blk, b_cond) orelse return .{ .err = .out_of_memory };
                    sc.cur_blk = b_cond;
                    sc.func.beginBlock(b_cond);
                    _ = sc.func.emitSafepointPoll(self.arena, sc.cur_blk) orelse return .{ .err = .out_of_memory };
                    const cur_i = self.emitLocalGet(idx_slot) orelse return .{ .err = .out_of_memory };
                    const cur_l = self.emitLocalGet(len_slot) orelse return .{ .err = .out_of_memory };
                    const lt_v = self.emitHost(.cmp_lt, &.{ cur_i, cur_l }) orelse return .{ .err = .out_of_memory };
                    const cond_i32 = self.emitToBoolI32(lt_v) orelse return .{ .err = .out_of_memory };
                    _ = self.scope().func.emitBrIf(self.arena, self.scope().cur_blk, cond_i32, b_body, b_exit) orelse return .{ .err = .out_of_memory };

                    self.scope().cur_blk = b_step;
                    self.scope().func.beginBlock(b_step);
                    const si = self.emitLocalGet(idx_slot) orelse return .{ .err = .out_of_memory };
                    const c1 = self.emitConstDyn(value_mod.DynVal.fromInt32(1)) orelse return .{ .err = .out_of_memory };
                    const ni = self.emitHost(.bin_add, &.{ si, c1 }) orelse return .{ .err = .out_of_memory };
                    if (!self.emitLocalSet(idx_slot, ni)) return .{ .err = .out_of_memory };
                    _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_cond) orelse return .{ .err = .out_of_memory };

                    if (!self.scope().loops.append(self.arena, .{ .break_blk = b_exit, .continue_blk = b_step, .label = lbl })) return .{ .err = .out_of_memory };
                    self.scope().cur_blk = b_body;
                    self.scope().func.beginBlock(b_body);
                    const ba = self.emitLocalGet(arr_slot) orelse return .{ .err = .out_of_memory };
                    const bi = self.emitLocalGet(idx_slot) orelse return .{ .err = .out_of_memory };
                    const elem_v = self.emitHost(.get_elem, &.{ ba, bi }) orelse return .{ .err = .out_of_memory };
                    if (loop_destruct.len > 0) {
                        const sl = self.lex;
                        const sc_tok = self.cur;
                        self.lex = lex_mod.Lexer.init(loop_destruct);
                        self.cur = self.lex.next();
                        const derr = self.emitDestructureBinding(elem_v, self.scopes.items.len == 1);
                        self.lex = sl;
                        self.cur = sc_tok;
                        if (derr != .none) return .{ .err = derr };
                    } else {
                        const va = self.atoms.intern(loop_var) orelse return .{ .err = .out_of_memory };
                        const cva = self.emitConstDyn(value_mod.DynVal.fromSymbol(va.raw())) orelse return .{ .err = .out_of_memory };
                        _ = self.emitHost(if (self.scopes.items.len == 1) .set_global else .env_def, &.{ cva, elem_v }) orelse return .{ .err = .out_of_memory };
                    }

                    const saved_ret = self.scope().had_return;
                    self.scope().had_return = false;
                    const rb = self.parseStmtWithVal();
                    if (rb.isErr()) return rb;
                    if (!self.scope().had_return) _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_step) orelse return .{ .err = .out_of_memory };
                    self.scope().loops.items.len -= 1;

                    self.scope().cur_blk = b_exit;
                    self.scope().func.beginBlock(b_exit);
                    self.scope().had_return = saved_ret;
                    return .{ .ok = null };
                }
                self.lex = saved_lex;
                self.cur = saved_cur;
                if (self.cur.kind != .semi) {
                    const ri = self.parseStmtWithVal();
                    if (ri.isErr()) return ri;
                } else {
                    _ = self.advance();
                }

                const sc = self.scope();
                const b_cond = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                const b_body = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                const b_step = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                const b_exit = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };

                _ = sc.func.emitBr(self.arena, sc.cur_blk, b_cond) orelse return .{ .err = .out_of_memory };
                sc.cur_blk = b_cond;
                sc.func.beginBlock(b_cond);
                _ = sc.func.emitSafepointPoll(self.arena, sc.cur_blk) orelse return .{ .err = .out_of_memory };
                const cond_i32: ValueId = if (self.cur.kind != .semi) blk_c: {
                    const c = self.parseExpr();
                    if (c.isErr()) return .{ .err = c.err };
                    break :blk_c self.emitToBoolI32(c.ok) orelse return .{ .err = .out_of_memory };
                } else (self.scope().func.emitConstI32(self.arena, self.scope().cur_blk, 1) orelse return .{ .err = .out_of_memory });
                if (!self.expect(.semi)) return .{ .err = .invalid_srk };
                _ = self.scope().func.emitBrIf(self.arena, self.scope().cur_blk, cond_i32, b_body, b_exit) orelse return .{ .err = .out_of_memory };

                self.scope().cur_blk = b_step;
                self.scope().func.beginBlock(b_step);
                if (self.cur.kind != .rparen) {
                    const rs = self.parseExpr();
                    if (rs.isErr()) return .{ .err = rs.err };
                }
                if (!self.expect(.rparen)) return .{ .err = .invalid_srk };
                _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_cond) orelse return .{ .err = .out_of_memory };

                if (!self.scope().loops.append(self.arena, .{ .break_blk = b_exit, .continue_blk = b_step, .label = lbl })) return .{ .err = .out_of_memory };
                self.scope().cur_blk = b_body;
                self.scope().func.beginBlock(b_body);
                const saved_ret = self.scope().had_return;
                self.scope().had_return = false;
                const rb = self.parseStmtWithVal();
                if (rb.isErr()) return rb;
                if (!self.scope().had_return) _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_step) orelse return .{ .err = .out_of_memory };
                self.scope().loops.items.len -= 1;

                self.scope().cur_blk = b_exit;
                self.scope().func.beginBlock(b_exit);
                self.scope().had_return = saved_ret;
                return .{ .ok = null };
            },
            else => {
                // Check for labeled statement `label: stmt`
                if (isIdentLike(self.cur.kind)) {
                    const saved_l = self.lex;
                    const saved_c = self.cur;
                    const lname = self.advance().text;
                    if (self.cur.kind == .colon) {
                        _ = self.advance();
                        self.pending_label = self.atoms.intern(lname) orelse return .{ .err = .out_of_memory };
                        return self.parseStmtWithVal();
                    }
                    self.lex = saved_l;
                    self.cur = saved_c;
                }
                const er = self.parseExpr();
                if (er.isErr()) return .{ .err = er.err };
                if (self.cur.kind == .semi) _ = self.advance();
                return .{ .ok = er.ok };
            },
        }
    }

    fn parseClassDecl(self: *ProgramCompiler) errors.VmError {
        const r = self.parseClassExprOrDecl(true);
        return if (r.isErr()) r.err else .none;
    }

    fn parseClassExprOrDecl(self: *ProgramCompiler, is_decl: bool) errors.Result(ValueId) {
        _ = self.advance(); // class
        var cname: ?[]const u8 = null;
        if (isIdentLike(self.cur.kind)) cname = self.advance().text;
        var has_super = false;
        var super_val: ValueId = self.emitConstDyn(value_mod.DynVal.null_val) orelse return .{ .err = .out_of_memory };
        if (self.cur.kind == .kw_extends) {
            has_super = true;
            _ = self.advance();
            const sr = self.parsePostfix();
            if (sr.isErr()) return sr;
            super_val = sr.ok;
        }
        if (!self.expect(.lbrace)) return .{ .err = .invalid_srk };

        var ctor_val: ?ValueId = null;
        const proto_obj = self.emitHost(.new_object, &.{}) orelse return .{ .err = .out_of_memory };
        const statics_obj = self.emitHost(.new_object, &.{}) orelse return .{ .err = .out_of_memory };

        while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
            if (self.cur.kind == .semi) {
                _ = self.advance();
                continue;
            }
            var is_static = false;
            var is_async = false;
            var is_gen = false;
            var is_get = false;
            var is_set = false;

            if (self.cur.kind == .ident and std.mem.eql(u8, self.cur.text, "static")) {
                const sl = self.lex;
                const sc = self.cur;
                _ = self.advance();
                if (self.cur.kind != .lparen and self.cur.kind != .assign and self.cur.kind != .semi) {
                    is_static = true;
                } else {
                    self.lex = sl;
                    self.cur = sc;
                }
            }
            if (self.cur.kind == .kw_async) {
                const sl = self.lex;
                const sc = self.cur;
                _ = self.advance();
                if (self.cur.kind != .lparen) {
                    is_async = true;
                } else {
                    self.lex = sl;
                    self.cur = sc;
                }
            }
            if (self.cur.kind == .star) {
                is_gen = true;
                _ = self.advance();
            }
            if (!is_async and !is_gen and self.cur.kind == .ident and (std.mem.eql(u8, self.cur.text, "get") or std.mem.eql(u8, self.cur.text, "set"))) {
                const sl = self.lex;
                const sc = self.cur;
                const gs = self.advance().text;
                if (self.cur.kind != .lparen) {
                    if (gs[0] == 'g') is_get = true else is_set = true;
                } else {
                    self.lex = sl;
                    self.cur = sc;
                }
            }

            const target_obj = if (is_static) statics_obj else proto_obj;
            if (self.cur.kind == .lbracket) {
                _ = self.advance();
                const key_r = self.parseAssignExpr();
                if (key_r.isErr()) return key_r;
                if (!self.expect(.rbracket)) return .{ .err = .invalid_srk };
                const mfn = self.parseMethodBody(is_async, is_gen);
                if (mfn.isErr()) return mfn;
                if (is_get or is_set) {
                    const kind_v = self.emitConstDyn(value_mod.DynVal.fromInt32(if (is_get) 1 else 2)) orelse return .{ .err = .out_of_memory };
                    _ = self.emitHost(.define_accessor, &.{ target_obj, key_r.ok, kind_v, mfn.ok }) orelse return .{ .err = .out_of_memory };
                } else {
                    _ = self.emitHost(.set_elem, &.{ target_obj, key_r.ok, mfn.ok }) orelse return .{ .err = .out_of_memory };
                }
                continue;
            }

            if (!isPropNameToken(self.cur.kind)) {
                _ = self.advance();
                continue;
            }
            const mname = self.advance().text;
            const mfn = self.parseMethodBody(is_async, is_gen);
            if (mfn.isErr()) return mfn;
            if (!is_static and !is_get and !is_set and std.mem.eql(u8, mname, "constructor")) {
                ctor_val = mfn.ok;
            } else if (is_get or is_set) {
                const ma = self.atoms.intern(mname) orelse return .{ .err = .out_of_memory };
                const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(ma.raw())) orelse return .{ .err = .out_of_memory };
                const kind_v = self.emitConstDyn(value_mod.DynVal.fromInt32(if (is_get) 1 else 2)) orelse return .{ .err = .out_of_memory };
                _ = self.emitHost(.define_accessor, &.{ target_obj, ca, kind_v, mfn.ok }) orelse return .{ .err = .out_of_memory };
            } else {
                const ma = self.atoms.intern(mname) orelse return .{ .err = .out_of_memory };
                const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(ma.raw())) orelse return .{ .err = .out_of_memory };
                _ = self.emitHost(.set_prop, &.{ target_obj, ca, mfn.ok }) orelse return .{ .err = .out_of_memory };
            }
        }
        if (!self.expect(.rbrace)) return .{ .err = .invalid_srk };

        const final_ctor = ctor_val orelse blk_def: {
            if (has_super) {
                const cfid = self.emitConstDyn(value_mod.DynVal.fromInt32(0x7FFF_FFFF)) orelse return .{ .err = .out_of_memory };
                break :blk_def self.emitHost(.new_closure, &.{cfid}) orelse return .{ .err = .out_of_memory };
            }
            const fid = self.pushNewFunc(&.{}, false, false) orelse return .{ .err = .out_of_memory };
            const err = self.popFunc(null);
            if (err != .none) return .{ .err = err };
            const cfid = self.emitConstDyn(value_mod.DynVal.fromInt32(@intCast(fid))) orelse return .{ .err = .out_of_memory };
            break :blk_def self.emitHost(.new_closure, &.{cfid}) orelse return .{ .err = .out_of_memory };
        };
        const cls_val = if (cname) |n| blk_cn: {
            const na = self.atoms.intern(n) orelse return .{ .err = .out_of_memory };
            const cna = self.emitConstDyn(value_mod.DynVal.fromSymbol(na.raw())) orelse return .{ .err = .out_of_memory };
            const nstr = self.emitHost(.new_string, &.{cna}) orelse return .{ .err = .out_of_memory };
            break :blk_cn self.emitHost(.define_class, &.{ final_ctor, proto_obj, super_val, statics_obj, nstr }) orelse return .{ .err = .out_of_memory };
        } else self.emitHost(.define_class, &.{ final_ctor, proto_obj, super_val, statics_obj }) orelse return .{ .err = .out_of_memory };
        if (is_decl) {
            if (cname) |n| {
                const a = self.atoms.intern(n) orelse return .{ .err = .out_of_memory };
                const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(a.raw())) orelse return .{ .err = .out_of_memory };
                _ = self.emitHost(if (self.scopes.items.len == 1) .set_global else .env_def, &.{ ca, cls_val }) orelse return .{ .err = .out_of_memory };
            }
        }
        return .{ .ok = cls_val };
    }

    fn parseParamList(self: *ProgramCompiler, out_params: *[32]ParamSpec) errors.Result(usize) {
        if (!self.expect(.lparen)) return .{ .err = .invalid_srk };
        var pcount: usize = 0;
        while (self.cur.kind != .rparen and self.cur.kind != .eof) {
            var spec: ParamSpec = .{ .name = "" };
            if (self.cur.kind == .ellipsis) {
                spec.is_rest = true;
                _ = self.advance();
            }
            if (self.cur.kind == .lbrace or self.cur.kind == .lbracket) {
                const p_start = self.cur.start;
                const open_k = self.cur.kind;
                const close_k: TokenKind = if (open_k == .lbrace) .rbrace else .rbracket;
                var d: u32 = 0;
                while (self.cur.kind != .eof) {
                    if (self.cur.kind == open_k) d += 1 else if (self.cur.kind == close_k) {
                        d -= 1;
                        _ = self.advance();
                        if (d == 0) break;
                        continue;
                    }
                    _ = self.advance();
                }
                spec.destruct_src = self.lex.src[p_start..self.cur.start];
            } else {
                if (!isIdentLike(self.cur.kind)) return .{ .err = .invalid_srk };
                spec.name = self.advance().text;
            }
            self.skipTypeAnnotation();
            if (self.cur.kind == .assign) {
                _ = self.advance();
                const d_start = self.cur.start;
                var depth: u32 = 0;
                while (self.cur.kind != .eof) {
                    if (self.cur.kind == .lparen or self.cur.kind == .lbrace or self.cur.kind == .lbracket) {
                        depth += 1;
                    } else if (self.cur.kind == .rparen or self.cur.kind == .rbrace or self.cur.kind == .rbracket) {
                        if (depth == 0) break;
                        depth -= 1;
                    } else if (self.cur.kind == .comma and depth == 0) {
                        break;
                    }
                    _ = self.advance();
                }
                spec.has_default = true;
                spec.default_src = self.lex.src[d_start..self.cur.start];
            }
            if (pcount < out_params.len) {
                out_params[pcount] = spec;
                pcount += 1;
            }
            if (self.cur.kind == .comma) _ = self.advance();
        }
        if (!self.expect(.rparen)) return .{ .err = .invalid_srk };
        return .{ .ok = pcount };
    }

    fn parseMethodBody(self: *ProgramCompiler, is_async: bool, is_gen: bool) errors.Result(ValueId) {
        var params: [32]ParamSpec = undefined;
        const pc_r = self.parseParamList(&params);
        if (pc_r.isErr()) return .{ .err = pc_r.err };
        self.skipTypeAnnotation();
        if (!self.expect(.lbrace)) return .{ .err = .invalid_srk };

        const fid = self.pushNewFunc(params[0..pc_r.ok], is_async, is_gen) orelse return .{ .err = .out_of_memory };
        while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
            const r = self.parseStmtWithVal();
            if (r.isErr()) return .{ .err = r.err };
        }
        if (!self.expect(.rbrace)) return .{ .err = .invalid_srk };
        const perr = self.popFunc(null);
        if (perr != .none) return .{ .err = perr };

        const cfid = self.emitConstDyn(value_mod.DynVal.fromInt32(@intCast(fid))) orelse return .{ .err = .out_of_memory };
        if (is_gen or is_async) {
            const cflg = self.emitConstDyn(value_mod.DynVal.fromInt32((if (is_async) @as(i32, 1) else 0) | (if (is_gen) @as(i32, 2) else 0))) orelse return .{ .err = .out_of_memory };
            const cls = self.emitHost(.new_closure, &.{ cfid, cflg }) orelse return .{ .err = .out_of_memory };
            return .{ .ok = cls };
        }
        const cls = self.emitHost(.new_closure, &.{cfid}) orelse return .{ .err = .out_of_memory };
        return .{ .ok = cls };
    }

    fn parseFunctionExprOrDecl(self: *ProgramCompiler, is_decl: bool, is_async: bool) errors.Result(ValueId) {
        if (!self.expect(.kw_function)) return .{ .err = .invalid_srk };
        var is_gen = false;
        if (self.cur.kind == .star) {
            is_gen = true;
            _ = self.advance();
        }
        var fname: ?[]const u8 = null;
        if (isIdentLike(self.cur.kind)) fname = self.advance().text;

        const cls_r = self.parseMethodBody(is_async, is_gen);
        if (cls_r.isErr()) return cls_r;

        if (is_decl) {
            if (fname) |n| {
                const a = self.atoms.intern(n) orelse return .{ .err = .out_of_memory };
                const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(a.raw())) orelse return .{ .err = .out_of_memory };
                _ = self.emitHost(if (self.scopes.items.len == 1) .set_global else .env_def, &.{ ca, cls_r.ok }) orelse return .{ .err = .out_of_memory };
            }
        }
        return cls_r;
    }

    fn parseExpr(self: *ProgramCompiler) errors.Result(ValueId) {
        const first = self.parseAssignExpr();
        if (first.isErr()) return first;
        var res = first.ok;
        while (self.cur.kind == .comma) {
            _ = self.advance();
            const nxt = self.parseAssignExpr();
            if (nxt.isErr()) return nxt;
            res = nxt.ok;
        }
        return .{ .ok = res };
    }

    fn parseAssignExpr(self: *ProgramCompiler) errors.Result(ValueId) {
        // Simple identifier assignment or compound assignment lookahead handled via LValue.
        return self.parseTernary();
    }

    fn parseTernary(self: *ProgramCompiler) errors.Result(ValueId) {
        const cond = self.parseBinary(1);
        if (cond.isErr()) return cond;
        if (self.cur.kind != .question) return cond;
        _ = self.advance();

        const cond_i32 = self.emitToBoolI32(cond.ok) orelse return .{ .err = .out_of_memory };
        const sc = self.scope();
        const tmp_slot = sc.func.local_count;
        sc.func.local_count += 1;
        const b_then = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
        const b_else = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
        const b_join = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
        _ = sc.func.emitBrIf(self.arena, sc.cur_blk, cond_i32, b_then, b_else) orelse return .{ .err = .out_of_memory };

        sc.cur_blk = b_then;
        sc.func.beginBlock(b_then);
        const tv = self.parseAssignExpr();
        if (tv.isErr()) return tv;
        if (!self.emitLocalSet(tmp_slot, tv.ok)) return .{ .err = .out_of_memory };
        _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_join) orelse return .{ .err = .out_of_memory };

        if (!self.expect(.colon)) return .{ .err = .invalid_srk };
        self.scope().cur_blk = b_else;
        self.scope().func.beginBlock(b_else);
        const fv = self.parseAssignExpr();
        if (fv.isErr()) return fv;
        if (!self.emitLocalSet(tmp_slot, fv.ok)) return .{ .err = .out_of_memory };
        _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_join) orelse return .{ .err = .out_of_memory };

        self.scope().cur_blk = b_join;
        self.scope().func.beginBlock(b_join);
        return .{ .ok = self.emitLocalGet(tmp_slot) orelse return .{ .err = .out_of_memory } };
    }

    fn binPrec(k: TokenKind) u8 {
        return switch (k) {
            .question_question => 1,
            .pipe_pipe => 2,
            .amp_amp => 3,
            .pipe => 4,
            .caret => 5,
            .amp => 6,
            .eq_eq, .eq_eq_eq, .bang_eq, .bang_eq_eq => 7,
            .lt, .le, .gt, .ge, .kw_in, .kw_instanceof => 8,
            .shl, .shr, .ushr => 9,
            .plus, .minus => 10,
            .star, .slash, .percent => 11,
            .star_star => 12,
            else => 0,
        };
    }

    fn parseBinary(self: *ProgramCompiler, min_prec: u8) errors.Result(ValueId) {
        const lhs_r = self.parseUnary();
        if (lhs_r.isErr()) return lhs_r;
        var lhs = lhs_r.ok;

        while (self.cur.kind == .kw_as or self.cur.kind == .kw_satisfies) {
            _ = self.advance();
            self.skipTypeExpr();
        }

        while (true) {
            const p = binPrec(self.cur.kind);
            if (p == 0 or p < min_prec) break;
            const op_tok = self.advance().kind;

            // Short-circuit `&&`, `||`, `??`
            if (op_tok == .amp_amp or op_tok == .pipe_pipe or op_tok == .question_question) {
                const sc = self.scope();
                const tmp_slot = sc.func.local_count;
                sc.func.local_count += 1;
                if (!self.emitLocalSet(tmp_slot, lhs)) return .{ .err = .out_of_memory };
                const cond_i32: ValueId = if (op_tok == .question_question) blk_q: {
                    const cn = self.emitConstDyn(value_mod.DynVal.null_val) orelse return .{ .err = .out_of_memory };
                    const is_n = self.emitHost(.cmp_eq, &.{ lhs, cn }) orelse return .{ .err = .out_of_memory };
                    break :blk_q self.emitToBoolI32(is_n) orelse return .{ .err = .out_of_memory };
                } else (self.emitToBoolI32(lhs) orelse return .{ .err = .out_of_memory });

                const b_rhs = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                const b_done = sc.func.createBlock(self.arena) orelse return .{ .err = .out_of_memory };
                if (op_tok == .amp_amp or op_tok == .question_question) {
                    _ = sc.func.emitBrIf(self.arena, sc.cur_blk, cond_i32, b_rhs, b_done) orelse return .{ .err = .out_of_memory };
                } else {
                    _ = sc.func.emitBrIf(self.arena, sc.cur_blk, cond_i32, b_done, b_rhs) orelse return .{ .err = .out_of_memory };
                }

                sc.cur_blk = b_rhs;
                sc.func.beginBlock(b_rhs);
                const rhs_r = self.parseBinary(p + 1);
                if (rhs_r.isErr()) return rhs_r;
                if (!self.emitLocalSet(tmp_slot, rhs_r.ok)) return .{ .err = .out_of_memory };
                _ = self.scope().func.emitBr(self.arena, self.scope().cur_blk, b_done) orelse return .{ .err = .out_of_memory };

                self.scope().cur_blk = b_done;
                self.scope().func.beginBlock(b_done);
                lhs = self.emitLocalGet(tmp_slot) orelse return .{ .err = .out_of_memory };
                continue;
            }

            const rhs_r = self.parseBinary(p + 1);
            if (rhs_r.isErr()) return rhs_r;
            const hop: JsHostOp = switch (op_tok) {
                .plus => .bin_add,
                .minus => .bin_sub,
                .star => .bin_mul,
                .slash => .bin_div,
                .percent => .bin_mod,
                .star_star => .bin_pow,
                .amp => .bin_bit_and,
                .pipe => .bin_bit_or,
                .caret => .bin_bit_xor,
                .shl => .bin_shl,
                .shr => .bin_shr,
                .ushr => .bin_ushr,
                .eq_eq => .cmp_eq,
                .bang_eq => .cmp_ne,
                .eq_eq_eq => .cmp_strict_eq,
                .bang_eq_eq => .cmp_strict_ne,
                .lt => .cmp_lt,
                .le => .cmp_le,
                .gt => .cmp_gt,
                .ge => .cmp_ge,
                .kw_in => .op_in,
                .kw_instanceof => .op_instanceof,
                else => return .{ .err = .invalid_srk },
            };
            lhs = self.emitHost(hop, &.{ lhs, rhs_r.ok }) orelse return .{ .err = .out_of_memory };
        }
        return .{ .ok = lhs };
    }

    fn parseUnary(self: *ProgramCompiler) errors.Result(ValueId) {
        switch (self.cur.kind) {
            .minus => {
                _ = self.advance();
                const v = self.parseUnary();
                if (v.isErr()) return v;
                return .{ .ok = self.emitHost(.un_neg, &.{v.ok}) orelse return .{ .err = .out_of_memory } };
            },
            .plus => {
                _ = self.advance();
                const v = self.parseUnary();
                if (v.isErr()) return v;
                return .{ .ok = self.emitHost(.un_pos, &.{v.ok}) orelse return .{ .err = .out_of_memory } };
            },
            .bang => {
                _ = self.advance();
                const v = self.parseUnary();
                if (v.isErr()) return v;
                return .{ .ok = self.emitHost(.un_not, &.{v.ok}) orelse return .{ .err = .out_of_memory } };
            },
            .tilde => {
                _ = self.advance();
                const v = self.parseUnary();
                if (v.isErr()) return v;
                return .{ .ok = self.emitHost(.un_bitnot, &.{v.ok}) orelse return .{ .err = .out_of_memory } };
            },
            .kw_typeof => {
                _ = self.advance();
                const v = self.parseUnary();
                if (v.isErr()) return v;
                return .{ .ok = self.emitHost(.un_typeof, &.{v.ok}) orelse return .{ .err = .out_of_memory } };
            },
            .kw_void => {
                _ = self.advance();
                const v = self.parseUnary();
                if (v.isErr()) return v;
                return .{ .ok = self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return .{ .err = .out_of_memory } };
            },
            .kw_await => {
                _ = self.advance();
                const v = self.parseUnary();
                if (v.isErr()) return v;
                return .{ .ok = self.emitHost(.await_val, &.{v.ok}) orelse return .{ .err = .out_of_memory } };
            },
            .kw_yield => {
                _ = self.advance();
                if (self.cur.kind == .star) _ = self.advance();
                const yv: ValueId = if (self.cur.kind == .semi or self.cur.kind == .rbrace or self.cur.kind == .rparen or self.cur.kind == .eof)
                    (self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return .{ .err = .out_of_memory })
                else blk_y: {
                    const yr = self.parseAssignExpr();
                    if (yr.isErr()) return yr;
                    break :blk_y yr.ok;
                };
                return .{ .ok = self.emitHost(.yield_val, &.{yv}) orelse return .{ .err = .out_of_memory } };
            },
            .plus_plus, .minus_minus => {
                const is_inc = (self.cur.kind == .plus_plus);
                _ = self.advance();
                const op: JsHostOp = if (is_inc) .bin_add else .bin_sub;
                const c1 = self.emitConstDyn(value_mod.DynVal.fromInt32(1)) orelse return .{ .err = .out_of_memory };
                // Check if simple identifier vs member expression (`++obj.prop` / `++arr[i]`)
                if (isIdentLike(self.cur.kind)) {
                    const sl = self.lex;
                    const sc = self.cur;
                    const name = self.advance().text;
                    if (self.cur.kind != .dot and self.cur.kind != .lbracket) {
                        const a = self.atoms.intern(name) orelse return .{ .err = .out_of_memory };
                        const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(a.raw())) orelse return .{ .err = .out_of_memory };
                        const cur_v = self.emitHost(.env_get, &.{ca}) orelse return .{ .err = .out_of_memory };
                        const nv = self.emitHost(op, &.{ cur_v, c1 }) orelse return .{ .err = .out_of_memory };
                        _ = self.emitHost(.env_set, &.{ ca, nv }) orelse return .{ .err = .out_of_memory };
                        return .{ .ok = nv };
                    }
                    self.lex = sl;
                    self.cur = sc;
                }
                const base_r = self.parsePrimary();
                if (base_r.isErr()) return base_r;
                var cur_val = base_r.ok;
                while (self.cur.kind == .dot or self.cur.kind == .lbracket) {
                    if (self.cur.kind == .dot) {
                        _ = self.advance();
                        const pname = self.advance().text;
                        const patom = self.atoms.intern(pname) orelse return .{ .err = .out_of_memory };
                        const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(patom.raw())) orelse return .{ .err = .out_of_memory };
                        if (self.cur.kind != .dot and self.cur.kind != .lbracket) {
                            const old = self.emitHost(.get_prop, &.{ cur_val, ca }) orelse return .{ .err = .out_of_memory };
                            const nv = self.emitHost(op, &.{ old, c1 }) orelse return .{ .err = .out_of_memory };
                            _ = self.emitHost(.set_prop, &.{ cur_val, ca, nv }) orelse return .{ .err = .out_of_memory };
                            return .{ .ok = nv };
                        }
                        cur_val = self.emitHost(.get_prop, &.{ cur_val, ca }) orelse return .{ .err = .out_of_memory };
                    } else {
                        _ = self.advance();
                        const idx_r = self.parseExpr();
                        if (idx_r.isErr()) return idx_r;
                        if (!self.expect(.rbracket)) return .{ .err = .invalid_srk };
                        if (self.cur.kind != .dot and self.cur.kind != .lbracket) {
                            const old = self.emitHost(.get_elem, &.{ cur_val, idx_r.ok }) orelse return .{ .err = .out_of_memory };
                            const nv = self.emitHost(op, &.{ old, c1 }) orelse return .{ .err = .out_of_memory };
                            _ = self.emitHost(.set_elem, &.{ cur_val, idx_r.ok, nv }) orelse return .{ .err = .out_of_memory };
                            return .{ .ok = nv };
                        }
                        cur_val = self.emitHost(.get_elem, &.{ cur_val, idx_r.ok }) orelse return .{ .err = .out_of_memory };
                    }
                }
                return .{ .ok = cur_val };
            },
            .kw_delete => {
                _ = self.advance();
                return self.parseDeleteTarget();
            },
            else => return self.parsePostfix(),
        }
    }

    fn parseDeleteTarget(self: *ProgramCompiler) errors.Result(ValueId) {
        const base_r = self.parsePrimary();
        if (base_r.isErr()) return base_r;
        var cur_val = base_r.ok;
        while (self.cur.kind == .dot or self.cur.kind == .lbracket) {
            if (self.cur.kind == .dot) {
                _ = self.advance();
                const pname = self.advance().text;
                const patom = self.atoms.intern(pname) orelse return .{ .err = .out_of_memory };
                const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(patom.raw())) orelse return .{ .err = .out_of_memory };
                if (self.cur.kind != .dot and self.cur.kind != .lbracket) {
                    return .{ .ok = self.emitHost(.delete_prop, &.{ cur_val, ca }) orelse return .{ .err = .out_of_memory } };
                }
                cur_val = self.emitHost(.get_prop, &.{ cur_val, ca }) orelse return .{ .err = .out_of_memory };
            } else {
                _ = self.advance();
                const idx_r = self.parseExpr();
                if (idx_r.isErr()) return idx_r;
                if (!self.expect(.rbracket)) return .{ .err = .invalid_srk };
                if (self.cur.kind != .dot and self.cur.kind != .lbracket) {
                    return .{ .ok = self.emitHost(.delete_elem, &.{ cur_val, idx_r.ok }) orelse return .{ .err = .out_of_memory } };
                }
                cur_val = self.emitHost(.get_elem, &.{ cur_val, idx_r.ok }) orelse return .{ .err = .out_of_memory };
            }
        }
        return .{ .ok = self.emitConstDyn(value_mod.DynVal.true_val) orelse return .{ .err = .out_of_memory } };
    }

    fn parseCallArgsAndEmit(
        self: *ProgramCompiler,
        normal_op: JsHostOp,
        spread_op: JsHostOp,
        arg0: ValueId,
        arg1: ?ValueId,
    ) errors.Result(ValueId) {
        if (!self.expect(.lparen)) return .{ .err = .invalid_srk };
        // Scan whether any argument uses `...` spread; if so, pack into a JsArray.
        const saved_l = self.lex;
        const saved_c = self.cur;
        var has_spread = false;
        var scan_depth: u32 = 0;
        var arg_est: usize = 0;
        while (self.cur.kind != .eof) {
            if (self.cur.kind == .lparen or self.cur.kind == .lbracket or self.cur.kind == .lbrace) {
                scan_depth += 1;
            } else if (self.cur.kind == .rparen or self.cur.kind == .rbracket or self.cur.kind == .rbrace) {
                if (scan_depth == 0) break;
                scan_depth -= 1;
            } else if (scan_depth == 0 and self.cur.kind == .ellipsis) {
                has_spread = true;
                break;
            } else if (scan_depth == 0 and self.cur.kind == .comma) {
                arg_est += 1;
            }
            _ = self.advance();
        }
        self.lex = saved_l;
        self.cur = saved_c;

        if (has_spread or arg_est >= 12) {
            const arr = self.emitHost(.new_array, &.{}) orelse return .{ .err = .out_of_memory };
            while (self.cur.kind != .rparen and self.cur.kind != .eof) {
                if (self.cur.kind == .ellipsis) {
                    _ = self.advance();
                    const a = self.parseAssignExpr();
                    if (a.isErr()) return a;
                    _ = self.emitHost(.array_spread, &.{ arr, a.ok }) orelse return .{ .err = .out_of_memory };
                } else {
                    const a = self.parseAssignExpr();
                    if (a.isErr()) return a;
                    _ = self.emitHost(.array_push, &.{ arr, a.ok }) orelse return .{ .err = .out_of_memory };
                }
                if (self.cur.kind == .comma) _ = self.advance();
            }
            if (!self.expect(.rparen)) return .{ .err = .invalid_srk };
            if (arg1) |a1| {
                return .{ .ok = self.emitHost(spread_op, &.{ arg0, a1, arr }) orelse return .{ .err = .out_of_memory } };
            }
            return .{ .ok = self.emitHost(spread_op, &.{ arg0, arr }) orelse return .{ .err = .out_of_memory } };
        }

        var args: [16]ValueId = undefined;
        args[0] = arg0;
        var argc: usize = 1;
        if (arg1) |a1| {
            args[1] = a1;
            argc = 2;
        }
        while (self.cur.kind != .rparen and self.cur.kind != .eof) {
            const a = self.parseAssignExpr();
            if (a.isErr()) return a;
            if (argc < args.len) {
                args[argc] = a.ok;
                argc += 1;
            }
            if (self.cur.kind == .comma) _ = self.advance();
        }
        if (!self.expect(.rparen)) return .{ .err = .invalid_srk };
        return .{ .ok = self.emitHost(normal_op, args[0..argc]) orelse return .{ .err = .out_of_memory } };
    }

    fn isCompoundAssign(k: TokenKind) u16 {
        return switch (k) {
            .plus_assign => @intFromEnum(JsHostOp.bin_add),
            .minus_assign => @intFromEnum(JsHostOp.bin_sub),
            .star_assign => @intFromEnum(JsHostOp.bin_mul),
            .star_star_assign => @intFromEnum(JsHostOp.bin_pow),
            .slash_assign => @intFromEnum(JsHostOp.bin_div),
            .percent_assign => @intFromEnum(JsHostOp.bin_mod),
            .amp_assign => @intFromEnum(JsHostOp.bin_bit_and),
            .pipe_assign => @intFromEnum(JsHostOp.bin_bit_or),
            .caret_assign => @intFromEnum(JsHostOp.bin_bit_xor),
            .shl_assign => @intFromEnum(JsHostOp.bin_shl),
            .shr_assign => @intFromEnum(JsHostOp.bin_shr),
            .ushr_assign => @intFromEnum(JsHostOp.bin_ushr),
            else => 0,
        };
    }

    fn parsePostfix(self: *ProgramCompiler) errors.Result(ValueId) {
        // Handle `super(...)` and `super.method(...)` directly.
        if (self.cur.kind == .kw_super) {
            _ = self.advance();
            const this_v = self.emitLocalGet(self.scope().this_slot) orelse return .{ .err = .out_of_memory };
            if (self.cur.kind == .lparen) {
                return self.parseCallArgsAndEmit(.super_call, .super_call, this_v, null);
            }
            if (self.cur.kind == .dot) {
                _ = self.advance();
                const mname = self.advance().text;
                const ma = self.atoms.intern(mname) orelse return .{ .err = .out_of_memory };
                const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(ma.raw())) orelse return .{ .err = .out_of_memory };
                if (self.cur.kind == .lparen) {
                    const call_r = self.parseCallArgsAndEmit(.super_method, .super_method, this_v, ca);
                    if (call_r.isErr()) return call_r;
                    return call_r;
                }
                return .{ .ok = self.emitHost(.get_prop, &.{ this_v, ca }) orelse return .{ .err = .out_of_memory } };
            }
            return .{ .ok = this_v };
        }

        // Track whether the expression is a simple identifier or member so we can handle
        // `=`, `+=`, `++`, `--`, and method calls `obj.m(...)` with exact `this` binding!
        var base_ident_slot: ?u32 = null;
        var base_global_atom: ?atom_mod.Atom = null;
        if (isIdentLike(self.cur.kind)) {
            const name = self.cur.text;
            const a = self.atoms.intern(name) orelse return .{ .err = .out_of_memory };
            if (self.lookupLocal(a)) |sl| {
                base_ident_slot = sl;
            } else {
                base_global_atom = a;
            }
        }

        const prim_r = self.parsePrimary();
        if (prim_r.isErr()) return prim_r;
        var cur_val = prim_r.ok;

        // Direct identifier assignment: `x = rhs`, `x += rhs`, `x++`, `x--`
        if (self.cur.kind == .assign or isCompoundAssign(self.cur.kind) != 0 or self.cur.kind == .plus_plus or self.cur.kind == .minus_minus) {
            if (base_ident_slot != null or base_global_atom != null) {
                const tok = self.advance().kind;
                const new_val: ValueId = if (tok == .plus_plus or tok == .minus_minus) blk_inc: {
                    const c1 = self.emitConstDyn(value_mod.DynVal.fromInt32(1)) orelse return .{ .err = .out_of_memory };
                    const op: JsHostOp = if (tok == .plus_plus) .bin_add else .bin_sub;
                    break :blk_inc self.emitHost(op, &.{ cur_val, c1 }) orelse return .{ .err = .out_of_memory };
                } else blk_as: {
                    const rhs = self.parseAssignExpr();
                    if (rhs.isErr()) return rhs;
                    const cop_raw = isCompoundAssign(tok);
                    if (cop_raw != 0) {
                        break :blk_as self.emitHost(@enumFromInt(cop_raw), &.{ cur_val, rhs.ok }) orelse return .{ .err = .out_of_memory };
                    }
                    break :blk_as rhs.ok;
                };
                if (base_ident_slot) |sl| {
                    if (!self.emitLocalSet(sl, new_val)) return .{ .err = .out_of_memory };
                } else if (base_global_atom) |ga| {
                    const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(ga.raw())) orelse return .{ .err = .out_of_memory };
                    _ = self.emitHost(.env_set, &.{ ca, new_val }) orelse return .{ .err = .out_of_memory };
                }
                return .{ .ok = if (tok == .plus_plus or tok == .minus_minus) cur_val else new_val };
            }
        }

        // Chained postfix: `.prop`, `?.prop`, `[idx]`, `(args...)`
        while (true) {
            if (self.cur.kind == .dot or self.cur.kind == .question_dot) {
                _ = self.advance();
                const pname = self.advance().text;
                const patom = self.atoms.intern(pname) orelse return .{ .err = .out_of_memory };
                const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(patom.raw())) orelse return .{ .err = .out_of_memory };

                // Method call: `obj.method(a, b)` or `obj.method(...args)`
                if (self.cur.kind == .lparen) {
                    const cr = self.parseCallArgsAndEmit(.call_method, .call_method_spread, cur_val, ca);
                    if (cr.isErr()) return cr;
                    cur_val = cr.ok;
                    continue;
                }

                // Postfix `obj.prop++` / `obj.prop--`
                if (self.cur.kind == .plus_plus or self.cur.kind == .minus_minus) {
                    const is_inc = (self.cur.kind == .plus_plus);
                    _ = self.advance();
                    const old = self.emitHost(.get_prop, &.{ cur_val, ca }) orelse return .{ .err = .out_of_memory };
                    const c1 = self.emitConstDyn(value_mod.DynVal.fromInt32(1)) orelse return .{ .err = .out_of_memory };
                    const nv = self.emitHost(if (is_inc) .bin_add else .bin_sub, &.{ old, c1 }) orelse return .{ .err = .out_of_memory };
                    _ = self.emitHost(.set_prop, &.{ cur_val, ca, nv }) orelse return .{ .err = .out_of_memory };
                    return .{ .ok = old };
                }

                // Property assignment: `obj.prop = rhs` / `obj.prop += rhs`
                if (self.cur.kind == .assign or isCompoundAssign(self.cur.kind) != 0) {
                    const tok = self.advance().kind;
                    const rhs = self.parseAssignExpr();
                    if (rhs.isErr()) return rhs;
                    const cop_raw = isCompoundAssign(tok);
                    const nv: ValueId = if (cop_raw != 0) blk_c: {
                        const old = self.emitHost(.get_prop, &.{ cur_val, ca }) orelse return .{ .err = .out_of_memory };
                        break :blk_c self.emitHost(@enumFromInt(cop_raw), &.{ old, rhs.ok }) orelse return .{ .err = .out_of_memory };
                    } else rhs.ok;
                    _ = self.emitHost(.set_prop, &.{ cur_val, ca, nv }) orelse return .{ .err = .out_of_memory };
                    return .{ .ok = nv };
                }

                cur_val = self.emitHost(.get_prop, &.{ cur_val, ca }) orelse return .{ .err = .out_of_memory };
                continue;
            }

            if (self.cur.kind == .lbracket) {
                _ = self.advance();
                const idx_r = self.parseExpr();
                if (idx_r.isErr()) return idx_r;
                if (!self.expect(.rbracket)) return .{ .err = .invalid_srk };

                // Postfix `arr[i]++` / `arr[i]--`
                if (self.cur.kind == .plus_plus or self.cur.kind == .minus_minus) {
                    const is_inc = (self.cur.kind == .plus_plus);
                    _ = self.advance();
                    const old = self.emitHost(.get_elem, &.{ cur_val, idx_r.ok }) orelse return .{ .err = .out_of_memory };
                    const c1 = self.emitConstDyn(value_mod.DynVal.fromInt32(1)) orelse return .{ .err = .out_of_memory };
                    const nv = self.emitHost(if (is_inc) .bin_add else .bin_sub, &.{ old, c1 }) orelse return .{ .err = .out_of_memory };
                    _ = self.emitHost(.set_elem, &.{ cur_val, idx_r.ok, nv }) orelse return .{ .err = .out_of_memory };
                    return .{ .ok = old };
                }

                if (self.cur.kind == .assign or isCompoundAssign(self.cur.kind) != 0) {
                    const tok = self.advance().kind;
                    const rhs = self.parseAssignExpr();
                    if (rhs.isErr()) return rhs;
                    const cop_raw = isCompoundAssign(tok);
                    const nv: ValueId = if (cop_raw != 0) blk_c: {
                        const old = self.emitHost(.get_elem, &.{ cur_val, idx_r.ok }) orelse return .{ .err = .out_of_memory };
                        break :blk_c self.emitHost(@enumFromInt(cop_raw), &.{ old, rhs.ok }) orelse return .{ .err = .out_of_memory };
                    } else rhs.ok;
                    _ = self.emitHost(.set_elem, &.{ cur_val, idx_r.ok, nv }) orelse return .{ .err = .out_of_memory };
                    return .{ .ok = nv };
                }

                cur_val = self.emitHost(.get_elem, &.{ cur_val, idx_r.ok }) orelse return .{ .err = .out_of_memory };
                continue;
            }

            if (self.cur.kind == .lparen) {
                const undef_this = self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return .{ .err = .out_of_memory };
                const cr = self.parseCallArgsAndEmit(.call_val, .call_val_spread, cur_val, undef_this);
                if (cr.isErr()) return cr;
                cur_val = cr.ok;
                continue;
            }

            break;
        }
        return .{ .ok = cur_val };
    }

    fn parsePrimary(self: *ProgramCompiler) errors.Result(ValueId) {
        switch (self.cur.kind) {
            .int_lit => {
                const tok = self.advance();
                if (tok.int_val >= std.math.minInt(i32) and tok.int_val <= std.math.maxInt(i32)) {
                    return .{ .ok = self.emitConstDyn(value_mod.DynVal.fromInt32(@intCast(tok.int_val))) orelse return .{ .err = .out_of_memory } };
                }
                return .{ .ok = self.emitConstDyn(value_mod.DynVal.fromFloat(@floatFromInt(tok.int_val))) orelse return .{ .err = .out_of_memory } };
            },
            .float_lit => {
                const tok = self.advance();
                return .{ .ok = self.emitConstDyn(value_mod.DynVal.fromFloat(tok.float_val)) orelse return .{ .err = .out_of_memory } };
            },
            .bigint_lit => {
                const tok = self.advance();
                const lo: i32 = @bitCast(@as(u32, @truncate(@as(u64, @bitCast(tok.int_val)))));
                const hi: i32 = @bitCast(@as(u32, @truncate(@as(u64, @bitCast(tok.int_val)) >> 32)));
                const clo = self.emitConstDyn(value_mod.DynVal.fromInt32(lo)) orelse return .{ .err = .out_of_memory };
                const chi = self.emitConstDyn(value_mod.DynVal.fromInt32(hi)) orelse return .{ .err = .out_of_memory };
                return .{ .ok = self.emitHost(.new_bigint, &.{ clo, chi }) orelse return .{ .err = .out_of_memory } };
            },
            .slash, .slash_assign => {
                const rtok = self.lex.rescanAsRegExp(self.cur.start, self.cur.had_newline_before);
                self.cur = self.lex.next();
                const txt = rtok.text;
                var pat: []const u8 = "";
                var flg: []const u8 = "";
                if (txt.len >= 2 and txt[0] == '/') {
                    if (std.mem.lastIndexOfScalar(u8, txt[1..], '/')) |last_sl| {
                        pat = txt[1 .. 1 + last_sl];
                        flg = txt[2 + last_sl ..];
                    }
                }
                const pa = self.atoms.intern(pat) orelse return .{ .err = .out_of_memory };
                const fa = self.atoms.intern(flg) orelse return .{ .err = .out_of_memory };
                const cpa = self.emitConstDyn(value_mod.DynVal.fromSymbol(pa.raw())) orelse return .{ .err = .out_of_memory };
                const cfa = self.emitConstDyn(value_mod.DynVal.fromSymbol(fa.raw())) orelse return .{ .err = .out_of_memory };
                return .{ .ok = self.emitHost(.new_regexp, &.{ cpa, cfa }) orelse return .{ .err = .out_of_memory } };
            },
            .string_lit => {
                const tok = self.advance();
                var unesc: arena_mod.PalVec(u8) = .{};
                defer unesc.deinit(self.arena);
                if (!lex_mod.unescapeString(self.arena, tok.text, &unesc)) return .{ .err = .out_of_memory };
                const a = self.atoms.intern(unesc.items) orelse return .{ .err = .out_of_memory };
                const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(a.raw())) orelse return .{ .err = .out_of_memory };
                return .{ .ok = self.emitHost(.new_string, &.{ca}) orelse return .{ .err = .out_of_memory } };
            },
            .template_lit => {
                const tok = self.advance();
                const raw = tok.text;
                var acc: ?ValueId = null;
                var pos: usize = 0;
                while (pos < raw.len) {
                    const expr_start = std.mem.indexOfPos(u8, raw, pos, "${");
                    const chunk_end = expr_start orelse raw.len;
                    if (chunk_end > pos) {
                        var unesc: arena_mod.PalVec(u8) = .{};
                        defer unesc.deinit(self.arena);
                        if (!lex_mod.unescapeString(self.arena, raw[pos..chunk_end], &unesc)) return .{ .err = .out_of_memory };
                        const a = self.atoms.intern(unesc.items) orelse return .{ .err = .out_of_memory };
                        const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(a.raw())) orelse return .{ .err = .out_of_memory };
                        const sv = self.emitHost(.new_string, &.{ca}) orelse return .{ .err = .out_of_memory };
                        acc = if (acc) |prev| (self.emitHost(.bin_add, &.{ prev, sv }) orelse return .{ .err = .out_of_memory }) else sv;
                    }
                    if (expr_start) |es| {
                        var scan = es + 2;
                        var depth: u32 = 1;
                        while (scan < raw.len and depth > 0) : (scan += 1) {
                            if (raw[scan] == '{') depth += 1 else if (raw[scan] == '}') depth -= 1;
                        }
                        const inner_src = raw[es + 2 .. if (scan > 0) scan - 1 else scan];
                        const saved_l = self.lex;
                        const saved_c = self.cur;
                        self.lex = lex_mod.Lexer.init(inner_src);
                        self.cur = self.lex.next();
                        const er = self.parseExpr();
                        self.lex = saved_l;
                        self.cur = saved_c;
                        if (er.isErr()) return er;
                        const empty_a = self.atoms.intern("") orelse return .{ .err = .out_of_memory };
                        const ce = self.emitConstDyn(value_mod.DynVal.fromSymbol(empty_a.raw())) orelse return .{ .err = .out_of_memory };
                        const empty_s = self.emitHost(.new_string, &.{ce}) orelse return .{ .err = .out_of_memory };
                        const as_str = self.emitHost(.bin_add, &.{ empty_s, er.ok }) orelse return .{ .err = .out_of_memory };
                        acc = if (acc) |prev| (self.emitHost(.bin_add, &.{ prev, as_str }) orelse return .{ .err = .out_of_memory }) else as_str;
                        pos = scan;
                    } else {
                        break;
                    }
                }
                if (acc) |v| return .{ .ok = v };
                const empty_a = self.atoms.intern("") orelse return .{ .err = .out_of_memory };
                const ce = self.emitConstDyn(value_mod.DynVal.fromSymbol(empty_a.raw())) orelse return .{ .err = .out_of_memory };
                return .{ .ok = self.emitHost(.new_string, &.{ce}) orelse return .{ .err = .out_of_memory } };
            },
            .kw_true => {
                _ = self.advance();
                return .{ .ok = self.emitConstDyn(value_mod.DynVal.true_val) orelse return .{ .err = .out_of_memory } };
            },
            .kw_false => {
                _ = self.advance();
                return .{ .ok = self.emitConstDyn(value_mod.DynVal.false_val) orelse return .{ .err = .out_of_memory } };
            },
            .kw_null => {
                _ = self.advance();
                return .{ .ok = self.emitConstDyn(value_mod.DynVal.null_val) orelse return .{ .err = .out_of_memory } };
            },
            .kw_undefined => {
                _ = self.advance();
                return .{ .ok = self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return .{ .err = .out_of_memory } };
            },
            .kw_this => {
                _ = self.advance();
                return .{ .ok = self.emitLocalGet(self.scope().this_slot) orelse return .{ .err = .out_of_memory } };
            },
            .kw_import => {
                _ = self.advance();
                if (self.cur.kind == .dot) {
                    _ = self.advance();
                    _ = self.advance(); // `meta`
                    const ma = self.atoms.intern("__importMeta") orelse return .{ .err = .out_of_memory };
                    const cma = self.emitConstDyn(value_mod.DynVal.fromSymbol(ma.raw())) orelse return .{ .err = .out_of_memory };
                    return .{ .ok = self.emitHost(.env_get, &.{cma}) orelse return .{ .err = .out_of_memory } };
                }
                if (self.cur.kind == .lparen) {
                    const imp_a = self.atoms.intern("__mohabbatDynamicImport") orelse return .{ .err = .out_of_memory };
                    const cimp = self.emitConstDyn(value_mod.DynVal.fromSymbol(imp_a.raw())) orelse return .{ .err = .out_of_memory };
                    const imp_fn = self.emitHost(.env_get, &.{cimp}) orelse return .{ .err = .out_of_memory };
                    const undef_t = self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return .{ .err = .out_of_memory };
                    return self.parseCallArgsAndEmit(.call_val, .call_val_spread, imp_fn, undef_t);
                }
                return .{ .ok = self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return .{ .err = .out_of_memory } };
            },
            .kw_function => return self.parseFunctionExprOrDecl(false, false),
            .kw_class => return self.parseClassExprOrDecl(false),
            .kw_new => {
                _ = self.advance();
                const ctor_r = self.parsePrimary();
                if (ctor_r.isErr()) return ctor_r;
                var ctor = ctor_r.ok;
                while (self.cur.kind == .dot or self.cur.kind == .lbracket) {
                    if (self.cur.kind == .dot) {
                        _ = self.advance();
                        const pname = self.advance().text;
                        const patom = self.atoms.intern(pname) orelse return .{ .err = .out_of_memory };
                        const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(patom.raw())) orelse return .{ .err = .out_of_memory };
                        ctor = self.emitHost(.get_prop, &.{ ctor, ca }) orelse return .{ .err = .out_of_memory };
                    } else {
                        _ = self.advance();
                        const ir = self.parseExpr();
                        if (ir.isErr()) return ir;
                        if (!self.expect(.rbracket)) return .{ .err = .invalid_srk };
                        ctor = self.emitHost(.get_elem, &.{ ctor, ir.ok }) orelse return .{ .err = .out_of_memory };
                    }
                }
                if (self.cur.kind == .lparen) {
                    return self.parseCallArgsAndEmit(.new_val, .new_val_spread, ctor, null);
                }
                return .{ .ok = self.emitHost(.new_val, &.{ctor}) orelse return .{ .err = .out_of_memory } };
            },
            .kw_async => {
                const sl = self.lex;
                const sc = self.cur;
                _ = self.advance();
                if (self.cur.kind == .kw_function) {
                    return self.parseFunctionExprOrDecl(false, true);
                }
                if (self.cur.kind == .lparen) {
                    if (self.tryParseArrow(true)) |ar| return ar;
                }
                if (isIdentLike(self.cur.kind)) {
                    const pname = self.advance().text;
                    if (self.cur.kind == .arrow) {
                        _ = self.advance();
                        const p1 = [_]ParamSpec{.{ .name = pname }};
                        return self.parseArrowBody(&p1, true);
                    }
                }
                self.lex = sl;
                self.cur = sc;
                const name = self.advance().text;
                const a = self.atoms.intern(name) orelse return .{ .err = .out_of_memory };
                const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(a.raw())) orelse return .{ .err = .out_of_memory };
                return .{ .ok = self.emitHost(.env_get, &.{ca}) orelse return .{ .err = .out_of_memory } };
            },
            .lparen => {
                // Could be parenthesized expression `(expr)` or arrow function `(a, b) => ...`
                const saved_lex = self.lex;
                const saved_cur = self.cur;
                if (self.tryParseArrow(false)) |arrow_res| return arrow_res;
                self.lex = saved_lex;
                self.cur = saved_cur;
                _ = self.advance();
                const r = self.parseExpr();
                if (r.isErr()) return r;
                if (!self.expect(.rparen)) return .{ .err = .invalid_srk };
                return r;
            },
            .lbracket => {
                _ = self.advance();
                const arr = self.emitHost(.new_array, &.{}) orelse return .{ .err = .out_of_memory };
                while (self.cur.kind != .rbracket and self.cur.kind != .eof) {
                    if (self.cur.kind == .comma) {
                        const undef_v = self.emitConstDyn(value_mod.DynVal.undefined_val) orelse return .{ .err = .out_of_memory };
                        _ = self.emitHost(.array_push, &.{ arr, undef_v }) orelse return .{ .err = .out_of_memory };
                        _ = self.advance();
                        continue;
                    }
                    if (self.cur.kind == .ellipsis) {
                        _ = self.advance();
                        const sp = self.parseAssignExpr();
                        if (sp.isErr()) return sp;
                        _ = self.emitHost(.array_spread, &.{ arr, sp.ok }) orelse return .{ .err = .out_of_memory };
                    } else {
                        const elem = self.parseAssignExpr();
                        if (elem.isErr()) return elem;
                        _ = self.emitHost(.array_push, &.{ arr, elem.ok }) orelse return .{ .err = .out_of_memory };
                    }
                    if (self.cur.kind == .comma) _ = self.advance();
                }
                if (!self.expect(.rbracket)) return .{ .err = .invalid_srk };
                return .{ .ok = arr };
            },
            .lbrace => {
                _ = self.advance();
                const obj = self.emitHost(.new_object, &.{}) orelse return .{ .err = .out_of_memory };
                while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
                    if (self.cur.kind == .ellipsis) {
                        _ = self.advance();
                        const sp = self.parseAssignExpr();
                        if (sp.isErr()) return sp;
                        _ = self.emitHost(.obj_spread, &.{ obj, sp.ok }) orelse return .{ .err = .out_of_memory };
                        if (self.cur.kind == .comma) _ = self.advance();
                        continue;
                    }
                    var is_async_m = false;
                    var is_gen_m = false;
                    var is_get = false;
                    var is_set = false;
                    if (self.cur.kind == .kw_async) {
                        const sl = self.lex;
                        const sc = self.cur;
                        _ = self.advance();
                        if (self.cur.kind != .colon and self.cur.kind != .comma and self.cur.kind != .rbrace and self.cur.kind != .lparen) {
                            is_async_m = true;
                        } else {
                            self.lex = sl;
                            self.cur = sc;
                        }
                    }
                    if (self.cur.kind == .star) {
                        is_gen_m = true;
                        _ = self.advance();
                    }
                    if (!is_async_m and !is_gen_m and self.cur.kind == .ident and (std.mem.eql(u8, self.cur.text, "get") or std.mem.eql(u8, self.cur.text, "set"))) {
                        const sl = self.lex;
                        const sc = self.cur;
                        const gs = self.advance().text;
                        if (self.cur.kind != .colon and self.cur.kind != .comma and self.cur.kind != .rbrace and self.cur.kind != .lparen) {
                            if (gs[0] == 'g') is_get = true else is_set = true;
                        } else {
                            self.lex = sl;
                            self.cur = sc;
                        }
                    }

                    if (self.cur.kind == .lbracket) {
                        _ = self.advance();
                        const key_r = self.parseAssignExpr();
                        if (key_r.isErr()) return key_r;
                        if (!self.expect(.rbracket)) return .{ .err = .invalid_srk };
                        if (self.cur.kind == .colon) {
                            _ = self.advance();
                            const vr = self.parseAssignExpr();
                            if (vr.isErr()) return vr;
                            _ = self.emitHost(.set_elem, &.{ obj, key_r.ok, vr.ok }) orelse return .{ .err = .out_of_memory };
                        } else {
                            const mr = self.parseMethodBody(is_async_m, is_gen_m);
                            if (mr.isErr()) return mr;
                            if (is_get or is_set) {
                                const kv = self.emitConstDyn(value_mod.DynVal.fromInt32(if (is_get) 1 else 2)) orelse return .{ .err = .out_of_memory };
                                _ = self.emitHost(.define_accessor, &.{ obj, key_r.ok, kv, mr.ok }) orelse return .{ .err = .out_of_memory };
                            } else {
                                _ = self.emitHost(.set_elem, &.{ obj, key_r.ok, mr.ok }) orelse return .{ .err = .out_of_memory };
                            }
                        }
                        if (self.cur.kind == .comma) _ = self.advance();
                        continue;
                    }

                    if (!isPropNameToken(self.cur.kind)) {
                        return .{ .err = .invalid_srk };
                    }
                    const ktok = self.advance();
                    const ka = self.atoms.intern(ktok.text) orelse return .{ .err = .out_of_memory };
                    const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(ka.raw())) orelse return .{ .err = .out_of_memory };
                    if (self.cur.kind == .colon) {
                        _ = self.advance();
                        const vr = self.parseAssignExpr();
                        if (vr.isErr()) return vr;
                        _ = self.emitHost(.set_prop, &.{ obj, ca, vr.ok }) orelse return .{ .err = .out_of_memory };
                    } else if (self.cur.kind == .lparen) {
                        const mr = self.parseMethodBody(is_async_m, is_gen_m);
                        if (mr.isErr()) return mr;
                        if (is_get or is_set) {
                            const kv = self.emitConstDyn(value_mod.DynVal.fromInt32(if (is_get) 1 else 2)) orelse return .{ .err = .out_of_memory };
                            _ = self.emitHost(.define_accessor, &.{ obj, ca, kv, mr.ok }) orelse return .{ .err = .out_of_memory };
                        } else {
                            _ = self.emitHost(.set_prop, &.{ obj, ca, mr.ok }) orelse return .{ .err = .out_of_memory };
                        }
                    } else {
                        // Shorthand `{ x }`
                        const val: ValueId = if (self.lookupLocal(ka)) |sl|
                            (self.emitLocalGet(sl) orelse return .{ .err = .out_of_memory })
                        else
                            (self.emitHost(.env_get, &.{ca}) orelse return .{ .err = .out_of_memory });
                        _ = self.emitHost(.set_prop, &.{ obj, ca, val }) orelse return .{ .err = .out_of_memory };
                    }
                    if (self.cur.kind == .comma) _ = self.advance();
                }
                if (!self.expect(.rbrace)) return .{ .err = .invalid_srk };
                return .{ .ok = obj };
            },
            else => {
                if (!isIdentLike(self.cur.kind)) return .{ .err = .invalid_srk };
                // Single-param arrow function `x => expr`
                const saved_lex = self.lex;
                const saved_cur = self.cur;
                const name = self.advance().text;
                if (self.cur.kind == .arrow) {
                    _ = self.advance();
                    const p1 = [_]ParamSpec{.{ .name = name }};
                    return self.parseArrowBody(&p1, false);
                }
                self.lex = saved_lex;
                self.cur = saved_cur;
                _ = self.advance();

                const a = self.atoms.intern(name) orelse return .{ .err = .out_of_memory };
                if (self.lookupLocal(a)) |sl| {
                    return .{ .ok = self.emitLocalGet(sl) orelse return .{ .err = .out_of_memory } };
                }
                const ca = self.emitConstDyn(value_mod.DynVal.fromSymbol(a.raw())) orelse return .{ .err = .out_of_memory };
                return .{ .ok = self.emitHost(.env_get, &.{ca}) orelse return .{ .err = .out_of_memory } };
            },
        }
    }

    fn tryParseArrow(self: *ProgramCompiler, is_async: bool) ?errors.Result(ValueId) {
        if (self.cur.kind != .lparen) return null;
        var params: [32]ParamSpec = undefined;
        const pc_r = self.parseParamList(&params);
        if (pc_r.isErr()) return null;
        self.skipTypeAnnotation();
        if (self.cur.kind != .arrow) return null;
        _ = self.advance();
        return self.parseArrowBody(params[0..pc_r.ok], is_async);
    }

    fn parseArrowBody(self: *ProgramCompiler, params: []const ParamSpec, is_async: bool) errors.Result(ValueId) {
        const fid = self.pushNewFunc(params, is_async, false) orelse return .{ .err = .out_of_memory };
        if (self.cur.kind == .lbrace) {
            _ = self.advance();
            while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
                const r = self.parseStmtWithVal();
                if (r.isErr()) return .{ .err = r.err };
            }
            if (!self.expect(.rbrace)) return .{ .err = .invalid_srk };
            const perr = self.popFunc(null);
            if (perr != .none) return .{ .err = perr };
        } else {
            const er = self.parseAssignExpr();
            if (er.isErr()) return er;
            var rv = er.ok;
            const sc = self.scope();
            if (sc.is_async) {
                rv = self.emitHost(.wrap_async_ret, &.{rv}) orelse return .{ .err = .out_of_memory };
            }
            _ = sc.func.emitRet(self.arena, sc.cur_blk, rv) orelse return .{ .err = .out_of_memory };
            sc.had_return = true;
            const perr = self.popFunc(null);
            if (perr != .none) return .{ .err = perr };
        }
        const cfid = self.emitConstDyn(value_mod.DynVal.fromInt32(@intCast(fid))) orelse return .{ .err = .out_of_memory };
        const cflg = self.emitConstDyn(value_mod.DynVal.fromInt32(@as(i32, 4) | (if (is_async) @as(i32, 1) else 0))) orelse return .{ .err = .out_of_memory };
        return .{ .ok = self.emitHost(.new_closure, &.{ cfid, cflg }) orelse return .{ .err = .out_of_memory } };
    }
};

test "ProgramCompiler compiles real self_hosted.js, node_stdlib.js, and npm_cli.js verbatim" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();
    var atoms = atom_mod.AtomTable.init(&arena);
    defer atoms.deinit();

    const files = [_]struct { name: []const u8, src: []const u8 }{
        .{ .name = "self_hosted.js", .src = @embedFile("node_self_hosted_js") },
        .{ .name = "node_stdlib.js", .src = @embedFile("node_stdlib_js") },
        .{ .name = "npm_cli.js", .src = @embedFile("npm_cli_js") },
    };
    for (files) |f| {
        var prog: JsProgram = .{};
        defer prog.deinit(&arena);
        var comp = ProgramCompiler.init(&arena, &atoms, f.src, &prog, 0);
        defer comp.deinit();
        const err = comp.compileProgram();
        if (err != .none) {
            const pos = comp.cur.start;
            var line: usize = 1;
            var col: usize = 1;
            for (f.src[0..@min(pos, f.src.len)]) |ch| {
                if (ch == '\n') {
                    line += 1;
                    col = 1;
                } else {
                    col += 1;
                }
            }
            const ctx_end = @min(pos + 60, f.src.len);
            const ctx_start = if (pos > 20) pos - 20 else 0;
            std.debug.print("PARSE FAIL in {s} at {d}:{d} tok={s} ({s}) near: {s}\n", .{
                f.name,
                line,
                col,
                @tagName(comp.cur.kind),
                comp.cur.text,
                f.src[ctx_start..ctx_end],
            });
            try std.testing.expectEqual(errors.VmError.none, err);
        }
    }
}
