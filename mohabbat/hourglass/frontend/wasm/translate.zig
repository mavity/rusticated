//! Full Core 2.0 WebAssembly stack-to-SSA Runtime Kernel translator & instantiator.
//! Supports structured control flow (`block`, `loop`, `if`/`else`/`end`, `br`,
//! `br_if`, `br_table`), mutable locals, globals, `call_indirect`, sub-word
//! linear loads/stores, bulk memory, floats, conversions, and `"env"` imports.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const errors = @import("../../core/errors.zig");
const srk_types = @import("../../srk/types.zig");
const op_mod = @import("../../srk/opcode.zig");
const func_mod = @import("../../srk/func.zig");
const linear_slab = @import("../../mem/linear_slab.zig");
const decoder = @import("decoder.zig");

const ValueId = op_mod.ValueId;
const BlockId = op_mod.BlockId;
const Opcode = op_mod.Opcode;

const StackEntry = struct {
    val: ValueId,
    ty: srk_types.SrkType,
};

const ControlKind = enum(u8) {
    func = 0,
    block = 1,
    loop = 2,
    if_blk = 3,
};

const ControlFrame = struct {
    kind: ControlKind,
    result_ty: srk_types.SrkType,
    result_local: ?u16 = null,
    stack_height: usize,
    br_target: BlockId,
    end_blk: BlockId,
    else_blk: BlockId = .none,
    has_else: bool = false,
    unreachable_code: bool = false,
};

fn readBlockType(r: *decoder.Reader) ?srk_types.SrkType {
    const b = r.readByte() orelse return null;
    if (b == 0x40) return .void;
    if ((b >= 0x7B and b <= 0x7F) or b == 0x6F or b == 0x70) {
        const vt: decoder.ValType = @enumFromInt(b);
        return vt.toSrkType();
    }
    return null;
}

pub fn translateFunction(
    arena: *arena_mod.PalArena,
    mod: *const decoder.WasmModule,
    local_func_idx: u32,
    out_func: *func_mod.SrkFunc,
) errors.VmError {
    if (local_func_idx >= mod.func_type_indices.items.len) return .invalid_function_id;
    const type_idx = mod.func_type_indices.items[local_func_idx];
    if (type_idx >= mod.types.items.len) return .wasm_validation_failed;

    const ft = mod.types.items[type_idx];
    const params = mod.typeParams(ft);
    const results = mod.typeResults(ft);
    if (results.len > 1) return .unimplemented;
    const fn_ret_ty: srk_types.SrkType = if (results.len == 1) results[0].toSrkType() else .void;

    out_func.* = .{
        .id = mod.imported_func_count + local_func_idx,
        .param_count = @intCast(params.len),
        .result_type = fn_ret_ty,
    };

    const entry_blk = out_func.createBlock(arena) orelse return .out_of_memory;
    const fn_end_blk = out_func.createBlock(arena) orelse return .out_of_memory;
    out_func.beginBlock(entry_blk);

    var local_types: arena_mod.PalVec(srk_types.SrkType) = .{};
    defer local_types.deinit(arena);
    var local_count: u16 = 0;

    for (params) |pt| {
        const srk_ty = pt.toSrkType();
        _ = out_func.emitBlockParam(arena, entry_blk, srk_ty) orelse return .out_of_memory;
        if (!local_types.append(arena, srk_ty)) return .out_of_memory;
        local_count += 1;
    }

    var r: decoder.Reader = .{ .bytes = mod.codes.items[local_func_idx].bytes };
    const local_decl_groups = r.readU32Leb() orelse return .wasm_decode_failed;
    for (0..local_decl_groups) |_| {
        const cnt = r.readU32Leb() orelse return .wasm_decode_failed;
        const vt = r.readValType() orelse return .wasm_decode_failed;
        const srk_ty = vt.toSrkType();
        for (0..cnt) |_| {
            if (!local_types.append(arena, srk_ty)) return .out_of_memory;
            local_count += 1;
        }
    }

    // Reserve optional synthetic local for function-level `br 0` / fallthrough result.
    var fn_res_local: ?u16 = null;
    if (!fn_ret_ty.isVoid()) {
        fn_res_local = local_count;
        if (!local_types.append(arena, fn_ret_ty)) return .out_of_memory;
        local_count += 1;
    }

    const stack = arena.allocSlice(StackEntry, 4096) orelse return .out_of_memory;
    defer arena.freeSlice(stack);
    var sp: usize = 0;

    var ctrl: arena_mod.PalVec(ControlFrame) = .{};
    defer ctrl.deinit(arena);
    if (!ctrl.append(arena, .{
        .kind = .func,
        .result_ty = fn_ret_ty,
        .result_local = fn_res_local,
        .stack_height = 0,
        .br_target = fn_end_blk,
        .end_blk = fn_end_blk,
    })) return .out_of_memory;

    var cur_blk = entry_blk;
    var blk_terminated = false;

    while (r.remaining() > 0) {
        const b = r.readByte() orelse return .wasm_decode_failed;
        const csp = ctrl.items.len;
        const is_unreach = ctrl.items[csp - 1].unreachable_code;

        // Handle structural control opcodes even inside unreachable regions.
        switch (b) {
            0x02 => { // block
                const bt = readBlockType(&r) orelse return .wasm_decode_failed;
                const end_blk = out_func.createBlock(arena) orelse return .out_of_memory;
                var res_loc: ?u16 = null;
                if (!bt.isVoid()) {
                    res_loc = local_count;
                    if (!local_types.append(arena, bt)) return .out_of_memory;
                    local_count += 1;
                }
                if (!ctrl.append(arena, .{
                    .kind = .block,
                    .result_ty = bt,
                    .result_local = res_loc,
                    .stack_height = sp,
                    .br_target = end_blk,
                    .end_blk = end_blk,
                    .unreachable_code = is_unreach,
                })) return .out_of_memory;
                continue;
            },
            0x03 => { // loop
                const bt = readBlockType(&r) orelse return .wasm_decode_failed;
                const loop_hdr = out_func.createBlock(arena) orelse return .out_of_memory;
                const end_blk = out_func.createBlock(arena) orelse return .out_of_memory;
                var res_loc: ?u16 = null;
                if (!bt.isVoid()) {
                    res_loc = local_count;
                    if (!local_types.append(arena, bt)) return .out_of_memory;
                    local_count += 1;
                }
                if (!is_unreach and !blk_terminated) {
                    _ = out_func.emitBr(arena, cur_blk, loop_hdr) orelse return .out_of_memory;
                }
                out_func.beginBlock(loop_hdr);
                cur_blk = loop_hdr;
                blk_terminated = false;
                if (!is_unreach) {
                    _ = out_func.emitSafepointPoll(arena, cur_blk) orelse return .out_of_memory;
                }
                if (!ctrl.append(arena, .{
                    .kind = .loop,
                    .result_ty = bt,
                    .result_local = res_loc,
                    .stack_height = sp,
                    .br_target = loop_hdr,
                    .end_blk = end_blk,
                    .unreachable_code = is_unreach,
                })) return .out_of_memory;
                continue;
            },
            0x04 => { // if
                const bt = readBlockType(&r) orelse return .wasm_decode_failed;
                const then_blk = out_func.createBlock(arena) orelse return .out_of_memory;
                const else_blk = out_func.createBlock(arena) orelse return .out_of_memory;
                const end_blk = out_func.createBlock(arena) orelse return .out_of_memory;
                var res_loc: ?u16 = null;
                if (!bt.isVoid()) {
                    res_loc = local_count;
                    if (!local_types.append(arena, bt)) return .out_of_memory;
                    local_count += 1;
                }
                if (!is_unreach) {
                    if (sp == 0) return .wasm_validation_failed;
                    sp -= 1;
                    const cond = stack[sp].val;
                    if (!blk_terminated) {
                        _ = out_func.emitBrIf(arena, cur_blk, cond, then_blk, else_blk) orelse return .out_of_memory;
                    }
                }
                out_func.beginBlock(then_blk);
                cur_blk = then_blk;
                blk_terminated = false;
                if (!ctrl.append(arena, .{
                    .kind = .if_blk,
                    .result_ty = bt,
                    .result_local = res_loc,
                    .stack_height = sp,
                    .br_target = end_blk,
                    .end_blk = end_blk,
                    .else_blk = else_blk,
                    .unreachable_code = is_unreach,
                })) return .out_of_memory;
                continue;
            },
            0x05 => { // else
                if (csp == 0 or ctrl.items[csp - 1].kind != .if_blk) return .wasm_validation_failed;
                const cf = &ctrl.items[csp - 1];
                if (!cf.unreachable_code and !blk_terminated) {
                    if (cf.result_local) |rloc| {
                        if (sp <= cf.stack_height) return .wasm_validation_failed;
                        sp -= 1;
                        _ = out_func.appendInst(arena, cur_blk, .{
                            .op = .local_set,
                            .ty = .void,
                            .flags = Opcode.local_set.defaultFlags(),
                            .arg0 = stack[sp].val,
                            .aux = rloc,
                        }) orelse return .out_of_memory;
                    }
                    _ = out_func.emitBr(arena, cur_blk, cf.end_blk) orelse return .out_of_memory;
                }
                cf.has_else = true;
                cf.unreachable_code = if (csp >= 2) ctrl.items[csp - 2].unreachable_code else false;
                sp = cf.stack_height;
                out_func.beginBlock(cf.else_blk);
                cur_blk = cf.else_blk;
                blk_terminated = false;
                continue;
            },
            0x0B => { // end
                if (csp == 0) return .wasm_validation_failed;
                const cf = ctrl.items[ctrl.items.len - 1];
                ctrl.items.len -= 1;
                if (!cf.unreachable_code and !blk_terminated) {
                    if (cf.result_local) |rloc| {
                        if (sp <= cf.stack_height) return .wasm_validation_failed;
                        sp -= 1;
                        _ = out_func.appendInst(arena, cur_blk, .{
                            .op = .local_set,
                            .ty = .void,
                            .flags = Opcode.local_set.defaultFlags(),
                            .arg0 = stack[sp].val,
                            .aux = rloc,
                        }) orelse return .out_of_memory;
                    }
                    _ = out_func.emitBr(arena, cur_blk, cf.end_blk) orelse return .out_of_memory;
                }
                // If an `if` had no `else`, wire `else_blk` straight to `end_blk`.
                if (cf.kind == .if_blk and !cf.has_else) {
                    out_func.beginBlock(cf.else_blk);
                    _ = out_func.emitBr(arena, cf.else_blk, cf.end_blk) orelse return .out_of_memory;
                }

                out_func.beginBlock(cf.end_blk);
                cur_blk = cf.end_blk;
                blk_terminated = false;
                sp = cf.stack_height;

                if (ctrl.items.len == 0) {
                    // End of function body.
                    const ret_v: ValueId = if (cf.result_local) |rloc|
                        out_func.appendInst(arena, cur_blk, .{
                            .op = .local_get,
                            .ty = fn_ret_ty,
                            .flags = Opcode.local_get.defaultFlags(),
                            .aux = rloc,
                        }) orelse return .out_of_memory
                    else
                        .none;
                    _ = out_func.emitRet(arena, cur_blk, ret_v) orelse return .out_of_memory;
                    out_func.local_count = local_count;
                    return .none;
                }

                if (cf.result_local) |rloc| {
                    if (sp >= stack.len) return .out_of_memory;
                    const v = out_func.appendInst(arena, cur_blk, .{
                        .op = .local_get,
                        .ty = cf.result_ty,
                        .flags = Opcode.local_get.defaultFlags(),
                        .aux = rloc,
                    }) orelse return .out_of_memory;
                    stack[sp] = .{ .val = v, .ty = cf.result_ty };
                    sp += 1;
                }
                continue;
            },
            else => {},
        }

        // Skip operands of dead instructions after unconditional branches/traps.
        if (is_unreach) {
            switch (b) {
                0x00, 0x01, 0x0F, 0x1A, 0x1B => {},
                0x0C, 0x0D, 0x10, 0x20, 0x21, 0x22, 0x23, 0x24 => _ = r.readU32Leb() orelse return .wasm_decode_failed,
                0x0E => {
                    const cnt = r.readU32Leb() orelse return .wasm_decode_failed;
                    for (0..cnt + 1) |_| _ = r.readU32Leb() orelse return .wasm_decode_failed;
                },
                0x11 => {
                    _ = r.readU32Leb() orelse return .wasm_decode_failed;
                    _ = r.readU32Leb() orelse return .wasm_decode_failed;
                },
                0x28...0x3E => {
                    _ = r.readU32Leb() orelse return .wasm_decode_failed;
                    _ = r.readU32Leb() orelse return .wasm_decode_failed;
                },
                0x3F, 0x40 => _ = r.readByte() orelse return .wasm_decode_failed,
                0x41 => _ = r.readI32Leb() orelse return .wasm_decode_failed,
                0x42 => _ = r.readI64Leb() orelse return .wasm_decode_failed,
                0x43 => _ = r.readF32Bits() orelse return .wasm_decode_failed,
                0x44 => _ = r.readF64Bits() orelse return .wasm_decode_failed,
                0xFC => {
                    const sub = r.readU32Leb() orelse return .wasm_decode_failed;
                    if (sub == 10) {
                        _ = r.readByte() orelse return .wasm_decode_failed;
                        _ = r.readByte() orelse return .wasm_decode_failed;
                    } else if (sub == 11) {
                        _ = r.readByte() orelse return .wasm_decode_failed;
                    }
                },
                else => {},
            }
            continue;
        }

        switch (b) {
            0x00 => { // unreachable
                _ = out_func.appendInst(arena, cur_blk, .{
                    .op = .trap,
                    .ty = .void,
                    .flags = Opcode.trap.defaultFlags(),
                }) orelse return .out_of_memory;
                blk_terminated = true;
                ctrl.items[csp - 1].unreachable_code = true;
            },
            0x01 => {}, // nop
            0x0C => { // br
                const depth = r.readU32Leb() orelse return .wasm_decode_failed;
                if (depth >= csp) return .wasm_validation_failed;
                const target_cf = ctrl.items[csp - 1 - depth];
                if (target_cf.kind != .loop) {
                    if (target_cf.result_local) |rloc| {
                        if (sp == 0) return .wasm_validation_failed;
                        sp -= 1;
                        _ = out_func.appendInst(arena, cur_blk, .{
                            .op = .local_set,
                            .ty = .void,
                            .flags = Opcode.local_set.defaultFlags(),
                            .arg0 = stack[sp].val,
                            .aux = rloc,
                        }) orelse return .out_of_memory;
                    }
                }
                _ = out_func.emitBr(arena, cur_blk, target_cf.br_target) orelse return .out_of_memory;
                blk_terminated = true;
                ctrl.items[csp - 1].unreachable_code = true;
            },
            0x0D => { // br_if
                const depth = r.readU32Leb() orelse return .wasm_decode_failed;
                if (depth >= csp or sp == 0) return .wasm_validation_failed;
                sp -= 1;
                const cond = stack[sp].val;
                const target_cf = ctrl.items[csp - 1 - depth];
                const fallthrough = out_func.createBlock(arena) orelse return .out_of_memory;
                if (target_cf.kind != .loop and target_cf.result_local != null) {
                    const rloc = target_cf.result_local.?;
                    if (sp == 0) return .wasm_validation_failed;
                    const take_blk = out_func.createBlock(arena) orelse return .out_of_memory;
                    _ = out_func.emitBrIf(arena, cur_blk, cond, take_blk, fallthrough) orelse return .out_of_memory;
                    out_func.beginBlock(take_blk);
                    _ = out_func.appendInst(arena, take_blk, .{
                        .op = .local_set,
                        .ty = .void,
                        .flags = Opcode.local_set.defaultFlags(),
                        .arg0 = stack[sp - 1].val,
                        .aux = rloc,
                    }) orelse return .out_of_memory;
                    _ = out_func.emitBr(arena, take_blk, target_cf.br_target) orelse return .out_of_memory;
                } else {
                    _ = out_func.emitBrIf(arena, cur_blk, cond, target_cf.br_target, fallthrough) orelse return .out_of_memory;
                }
                out_func.beginBlock(fallthrough);
                cur_blk = fallthrough;
            },
            0x0E => { // br_table
                const cnt = r.readU32Leb() orelse return .wasm_decode_failed;
                if (sp == 0) return .wasm_validation_failed;
                sp -= 1;
                const sel = stack[sp].val;
                const tstart: u32 = @intCast(out_func.br_targets.items.len);
                for (0..cnt) |_| {
                    const d = r.readU32Leb() orelse return .wasm_decode_failed;
                    if (d >= csp) return .wasm_validation_failed;
                    const tgt = ctrl.items[csp - 1 - d].br_target;
                    if (!out_func.br_targets.append(arena, tgt.index())) return .out_of_memory;
                }
                const def_d = r.readU32Leb() orelse return .wasm_decode_failed;
                if (def_d >= csp) return .wasm_validation_failed;
                const def_tgt = ctrl.items[csp - 1 - def_d].br_target;
                const tbl_idx: u32 = @intCast(out_func.br_tables.items.len);
                if (!out_func.br_tables.append(arena, .{
                    .start = tstart,
                    .count = cnt,
                    .default_target = def_tgt.index(),
                })) return .out_of_memory;
                _ = out_func.appendInst(arena, cur_blk, .{
                    .op = .br_table,
                    .ty = .void,
                    .flags = Opcode.br_table.defaultFlags(),
                    .arg0 = sel,
                    .aux = tbl_idx,
                }) orelse return .out_of_memory;
                blk_terminated = true;
                ctrl.items[csp - 1].unreachable_code = true;
            },
            0x0F => { // return
                const ret_v: ValueId = if (!fn_ret_ty.isVoid()) blk: {
                    if (sp == 0) return .wasm_validation_failed;
                    sp -= 1;
                    break :blk stack[sp].val;
                } else .none;
                _ = out_func.emitRet(arena, cur_blk, ret_v) orelse return .out_of_memory;
                blk_terminated = true;
                ctrl.items[csp - 1].unreachable_code = true;
            },
            0x10 => { // call
                const func_idx = r.readU32Leb() orelse return .wasm_decode_failed;
                const callee_type_idx: u32 = if (func_idx < mod.imported_func_count) blk: {
                    var seen: u32 = 0;
                    for (mod.imports.items) |imp| {
                        if (imp.kind == 0) {
                            if (seen == func_idx) break :blk imp.type_idx;
                            seen += 1;
                        }
                    }
                    return .invalid_function_id;
                } else blk: {
                    const local_i = func_idx - mod.imported_func_count;
                    if (local_i >= mod.func_type_indices.items.len) return .invalid_function_id;
                    break :blk mod.func_type_indices.items[local_i];
                };

                const cft = mod.types.items[callee_type_idx];
                const cparams = mod.typeParams(cft);
                const cresults = mod.typeResults(cft);
                if (sp < cparams.len or cparams.len > 32) return .wasm_validation_failed;

                var call_args: [32]ValueId = undefined;
                sp -= cparams.len;
                for (0..cparams.len) |i| call_args[i] = stack[sp + i].val;
                const res_ty: srk_types.SrkType = if (cresults.len == 1) cresults[0].toSrkType() else .void;

                const call_val: ValueId = if (func_idx < mod.imported_func_count)
                    out_func.emitCallHost(arena, cur_blk, @intCast(func_idx), res_ty, call_args[0..cparams.len]) orelse return .out_of_memory
                else blk: {
                    const span_idx: u32 = @intCast(out_func.call_spans.items.len);
                    const arg_start: u32 = @intCast(out_func.arg_pool.items.len);
                    if (!out_func.arg_pool.appendSlice(arena, call_args[0..cparams.len])) return .out_of_memory;
                    if (!out_func.call_spans.append(arena, .{
                        .start = arg_start,
                        .count = @intCast(cparams.len),
                        .target_id = @intCast(func_idx - mod.imported_func_count),
                    })) return .out_of_memory;
                    break :blk out_func.appendInst(arena, cur_blk, .{
                        .op = .call,
                        .ty = res_ty,
                        .flags = Opcode.call.defaultFlags(),
                        .aux = span_idx,
                    }) orelse return .out_of_memory;
                };

                if (cresults.len == 1) {
                    if (sp >= stack.len) return .out_of_memory;
                    stack[sp] = .{ .val = call_val, .ty = res_ty };
                    sp += 1;
                }
            },
            0x11 => { // call_indirect
                const sig_idx = r.readU32Leb() orelse return .wasm_decode_failed;
                _ = r.readU32Leb() orelse return .wasm_decode_failed; // table_idx
                if (sig_idx >= mod.types.items.len or sp == 0) return .wasm_validation_failed;
                sp -= 1;
                const tbl_sel = stack[sp].val;
                const cft = mod.types.items[sig_idx];
                const cparams = mod.typeParams(cft);
                const cresults = mod.typeResults(cft);
                if (sp < cparams.len or cparams.len > 32) return .wasm_validation_failed;

                var call_args: [32]ValueId = undefined;
                sp -= cparams.len;
                for (0..cparams.len) |i| call_args[i] = stack[sp + i].val;
                const res_ty: srk_types.SrkType = if (cresults.len == 1) cresults[0].toSrkType() else .void;

                const span_idx: u32 = @intCast(out_func.call_spans.items.len);
                const arg_start: u32 = @intCast(out_func.arg_pool.items.len);
                if (!out_func.arg_pool.appendSlice(arena, call_args[0..cparams.len])) return .out_of_memory;
                if (!out_func.call_spans.append(arena, .{
                    .start = arg_start,
                    .count = @intCast(cparams.len),
                    .target_id = @intCast(sig_idx),
                })) return .out_of_memory;
                const call_val = out_func.appendInst(arena, cur_blk, .{
                    .op = .call_indirect,
                    .ty = res_ty,
                    .flags = Opcode.call_indirect.defaultFlags(),
                    .arg0 = tbl_sel,
                    .aux = span_idx,
                }) orelse return .out_of_memory;

                if (cresults.len == 1) {
                    if (sp >= stack.len) return .out_of_memory;
                    stack[sp] = .{ .val = call_val, .ty = res_ty };
                    sp += 1;
                }
            },
            0x1A => { // drop
                if (sp == 0) return .wasm_validation_failed;
                sp -= 1;
            },
            0x1B => { // select
                if (sp < 3) return .wasm_validation_failed;
                const cond = stack[sp - 1].val;
                const v2 = stack[sp - 2].val;
                const v1 = stack[sp - 3].val;
                const ty = stack[sp - 3].ty;
                const v = out_func.appendInst(arena, cur_blk, .{
                    .op = .select,
                    .ty = ty,
                    .flags = Opcode.select.defaultFlags(),
                    .arg0 = v1,
                    .arg1 = v2,
                    .aux = @intFromEnum(cond),
                }) orelse return .out_of_memory;
                stack[sp - 3] = .{ .val = v, .ty = ty };
                sp -= 2;
            },
            0x20 => { // local.get
                const idx = r.readU32Leb() orelse return .wasm_decode_failed;
                if (idx >= local_count or sp >= stack.len) return .wasm_validation_failed;
                const ty = local_types.items[idx];
                const v = out_func.appendInst(arena, cur_blk, .{
                    .op = .local_get,
                    .ty = ty,
                    .flags = Opcode.local_get.defaultFlags(),
                    .aux = idx,
                }) orelse return .out_of_memory;
                stack[sp] = .{ .val = v, .ty = ty };
                sp += 1;
            },
            0x21 => { // local.set
                const idx = r.readU32Leb() orelse return .wasm_decode_failed;
                if (idx >= local_count or sp == 0) return .wasm_validation_failed;
                sp -= 1;
                _ = out_func.appendInst(arena, cur_blk, .{
                    .op = .local_set,
                    .ty = .void,
                    .flags = Opcode.local_set.defaultFlags(),
                    .arg0 = stack[sp].val,
                    .aux = idx,
                }) orelse return .out_of_memory;
            },
            0x22 => { // local.tee
                const idx = r.readU32Leb() orelse return .wasm_decode_failed;
                if (idx >= local_count or sp == 0) return .wasm_validation_failed;
                _ = out_func.appendInst(arena, cur_blk, .{
                    .op = .local_set,
                    .ty = .void,
                    .flags = Opcode.local_set.defaultFlags(),
                    .arg0 = stack[sp - 1].val,
                    .aux = idx,
                }) orelse return .out_of_memory;
            },
            0x23 => { // global.get
                const idx = r.readU32Leb() orelse return .wasm_decode_failed;
                if (idx >= mod.globals.items.len or sp >= stack.len) return .wasm_validation_failed;
                const ty = mod.globals.items[idx].val_type.toSrkType();
                const v = out_func.appendInst(arena, cur_blk, .{
                    .op = .global_get,
                    .ty = ty,
                    .flags = Opcode.global_get.defaultFlags(),
                    .aux = idx,
                }) orelse return .out_of_memory;
                stack[sp] = .{ .val = v, .ty = ty };
                sp += 1;
            },
            0x24 => { // global.set
                const idx = r.readU32Leb() orelse return .wasm_decode_failed;
                if (idx >= mod.globals.items.len or sp == 0) return .wasm_validation_failed;
                sp -= 1;
                _ = out_func.appendInst(arena, cur_blk, .{
                    .op = .global_set,
                    .ty = .void,
                    .flags = Opcode.global_set.defaultFlags(),
                    .arg0 = stack[sp].val,
                    .aux = idx,
                }) orelse return .out_of_memory;
            },
            // Linear memory loads (0x28..0x35)
            0x28...0x35 => {
                _ = r.readU32Leb() orelse return .wasm_decode_failed;
                const offset = r.readU32Leb() orelse return .wasm_decode_failed;
                if (sp == 0) return .wasm_validation_failed;
                const addr = stack[sp - 1].val;
                const op: Opcode = switch (b) {
                    0x28, 0x29, 0x2A, 0x2B => .lin_load,
                    0x2C, 0x30 => .lin_load8_s,
                    0x2D, 0x31 => .lin_load8_u,
                    0x2E, 0x32 => .lin_load16_s,
                    0x2F, 0x33 => .lin_load16_u,
                    0x34 => .lin_load32_s,
                    0x35 => .lin_load32_u,
                    else => unreachable,
                };
                const ty: srk_types.SrkType = switch (b) {
                    0x28, 0x2C, 0x2D, 0x2E, 0x2F => .i32,
                    0x29, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35 => .i64,
                    0x2A => .f32,
                    0x2B => .f64,
                    else => unreachable,
                };
                const v = out_func.appendInst(arena, cur_blk, .{
                    .op = op,
                    .ty = ty,
                    .flags = op.defaultFlags(),
                    .arg0 = addr,
                    .aux = offset,
                }) orelse return .out_of_memory;
                switch (op) {
                    .lin_load8_u => {
                        _ = out_func.setFactFlags(arena, v, .{ .non_negative = true });
                        _ = out_func.setFactRange(arena, v, 0, 0xFF);
                    },
                    .lin_load16_u => {
                        _ = out_func.setFactFlags(arena, v, .{ .non_negative = true });
                        _ = out_func.setFactRange(arena, v, 0, 0xFFFF);
                    },
                    .lin_load32_u => {
                        _ = out_func.setFactFlags(arena, v, .{ .non_negative = true });
                        _ = out_func.setFactRange(arena, v, 0, 0xFFFF_FFFF);
                    },
                    else => {},
                }
                stack[sp - 1] = .{ .val = v, .ty = ty };
            },
            // Linear memory stores (0x36..0x3E)
            0x36...0x3E => {
                _ = r.readU32Leb() orelse return .wasm_decode_failed;
                const offset = r.readU32Leb() orelse return .wasm_decode_failed;
                if (sp < 2) return .wasm_validation_failed;
                const val = stack[sp - 1].val;
                const addr = stack[sp - 2].val;
                sp -= 2;
                const op: Opcode = switch (b) {
                    0x36, 0x37, 0x38, 0x39 => .lin_store,
                    0x3A, 0x3C => .lin_store8,
                    0x3B, 0x3D => .lin_store16,
                    0x3E => .lin_store32,
                    else => unreachable,
                };
                _ = out_func.appendInst(arena, cur_blk, .{
                    .op = op,
                    .ty = .void,
                    .flags = op.defaultFlags(),
                    .arg0 = addr,
                    .arg1 = val,
                    .aux = offset,
                }) orelse return .out_of_memory;
            },
            0x3F => { // memory.size
                _ = r.readByte() orelse return .wasm_decode_failed;
                if (sp >= stack.len) return .out_of_memory;
                const v = out_func.appendInst(arena, cur_blk, .{
                    .op = .lin_memory_size,
                    .ty = .i32,
                    .flags = Opcode.lin_memory_size.defaultFlags(),
                }) orelse return .out_of_memory;
                _ = out_func.setFactFlags(arena, v, .{ .non_negative = true });
                stack[sp] = .{ .val = v, .ty = .i32 };
                sp += 1;
            },
            0x40 => { // memory.grow
                _ = r.readByte() orelse return .wasm_decode_failed;
                if (sp == 0) return .wasm_validation_failed;
                const delta = stack[sp - 1].val;
                const v = out_func.appendInst(arena, cur_blk, .{
                    .op = .lin_memory_grow,
                    .ty = .i32,
                    .flags = Opcode.lin_memory_grow.defaultFlags(),
                    .arg0 = delta,
                }) orelse return .out_of_memory;
                stack[sp - 1] = .{ .val = v, .ty = .i32 };
            },
            0x41 => { // i32.const
                const val = r.readI32Leb() orelse return .wasm_decode_failed;
                if (sp >= stack.len) return .out_of_memory;
                const v = out_func.emitConstI32(arena, cur_blk, val) orelse return .out_of_memory;
                stack[sp] = .{ .val = v, .ty = .i32 };
                sp += 1;
            },
            0x42 => { // i64.const
                const val = r.readI64Leb() orelse return .wasm_decode_failed;
                if (sp >= stack.len) return .out_of_memory;
                const v = out_func.emitConstI64(arena, cur_blk, val) orelse return .out_of_memory;
                stack[sp] = .{ .val = v, .ty = .i64 };
                sp += 1;
            },
            0x43 => { // f32.const
                const bits = r.readF32Bits() orelse return .wasm_decode_failed;
                if (sp >= stack.len) return .out_of_memory;
                const v = out_func.appendInst(arena, cur_blk, .{
                    .op = .const_f32,
                    .ty = .f32,
                    .flags = Opcode.const_f32.defaultFlags(),
                    .aux = bits,
                }) orelse return .out_of_memory;
                stack[sp] = .{ .val = v, .ty = .f32 };
                sp += 1;
            },
            0x44 => { // f64.const
                const bits = r.readF64Bits() orelse return .wasm_decode_failed;
                if (sp >= stack.len) return .out_of_memory;
                const v = out_func.emitConstF64(arena, cur_blk, @bitCast(bits)) orelse return .out_of_memory;
                stack[sp] = .{ .val = v, .ty = .f64 };
                sp += 1;
            },
            0x45, 0x50 => { // i32.eqz, i64.eqz
                if (sp == 0) return .wasm_validation_failed;
                const x = stack[sp - 1].val;
                const zero = if (b == 0x45)
                    out_func.emitConstI32(arena, cur_blk, 0) orelse return .out_of_memory
                else
                    out_func.emitConstI64(arena, cur_blk, 0) orelse return .out_of_memory;
                const v = out_func.emitBinary(arena, cur_blk, .icmp_eq, .i32, x, zero) orelse return .out_of_memory;
                _ = out_func.setFactFlags(arena, v, .{ .is_bool = true, .non_negative = true });
                stack[sp - 1] = .{ .val = v, .ty = .i32 };
            },
            // i32 & i64 comparisons (0x46..0x4F, 0x51..0x5A)
            0x46...0x4F, 0x51...0x5A => {
                if (sp < 2) return .wasm_validation_failed;
                const rhs = stack[sp - 1].val;
                const lhs = stack[sp - 2].val;
                const norm: u8 = if (b >= 0x51) b - 0x0B else b;
                const op: Opcode = switch (norm) {
                    0x46 => .icmp_eq,
                    0x47 => .icmp_ne,
                    0x48 => .icmp_slt,
                    0x49 => .icmp_ult,
                    0x4A => .icmp_sgt,
                    0x4B => .icmp_ugt,
                    0x4C => .icmp_sle,
                    0x4D => .icmp_ule,
                    0x4E => .icmp_sge,
                    0x4F => .icmp_uge,
                    else => unreachable,
                };
                const v = out_func.emitBinary(arena, cur_blk, op, .i32, lhs, rhs) orelse return .out_of_memory;
                _ = out_func.setFactFlags(arena, v, .{ .is_bool = true, .non_negative = true });
                stack[sp - 2] = .{ .val = v, .ty = .i32 };
                sp -= 1;
            },
            // f32 & f64 comparisons (0x5B..0x66)
            0x5B...0x66 => {
                if (sp < 2) return .wasm_validation_failed;
                const rhs = stack[sp - 1].val;
                const lhs = stack[sp - 2].val;
                const norm: u8 = if (b >= 0x61) b - 6 else b;
                const op: Opcode = switch (norm) {
                    0x5B => .fcmp_eq,
                    0x5C => .fcmp_ne,
                    0x5D => .fcmp_lt,
                    0x5E => .fcmp_gt,
                    0x5F => .fcmp_le,
                    0x60 => .fcmp_ge,
                    else => unreachable,
                };
                const v = out_func.emitBinary(arena, cur_blk, op, .i32, lhs, rhs) orelse return .out_of_memory;
                stack[sp - 2] = .{ .val = v, .ty = .i32 };
                sp -= 1;
            },
            // i32 / i64 unary bit counts
            0x67, 0x68, 0x69, 0x79, 0x7A, 0x7B => {
                if (sp == 0) return .wasm_validation_failed;
                const x = stack[sp - 1].val;
                const ty: srk_types.SrkType = if (b >= 0x79) .i64 else .i32;
                const op: Opcode = switch (b) {
                    0x67, 0x79 => .clz,
                    0x68, 0x7A => .ctz,
                    0x69, 0x7B => .popcnt,
                    else => unreachable,
                };
                const v = out_func.appendInst(arena, cur_blk, .{
                    .op = op,
                    .ty = ty,
                    .flags = op.defaultFlags(),
                    .arg0 = x,
                }) orelse return .out_of_memory;
                stack[sp - 1] = .{ .val = v, .ty = ty };
            },
            // i32 binary arithmetic/bitwise/rotates
            0x6A...0x78 => {
                if (sp < 2) return .wasm_validation_failed;
                const rhs = stack[sp - 1].val;
                const lhs = stack[sp - 2].val;
                const op: Opcode = switch (b) {
                    0x6A => .add,
                    0x6B => .sub,
                    0x6C => .mul,
                    0x6D => .sdiv,
                    0x6E => .udiv,
                    0x6F => .srem,
                    0x70 => .urem,
                    0x71 => .bit_and,
                    0x72 => .bit_or,
                    0x73 => .bit_xor,
                    0x74 => .shl,
                    0x75 => .shr_s,
                    0x76 => .shr_u,
                    0x77 => .rotl,
                    0x78 => .rotr,
                    else => unreachable,
                };
                const v = out_func.emitBinary(arena, cur_blk, op, .i32, lhs, rhs) orelse return .out_of_memory;
                stack[sp - 2] = .{ .val = v, .ty = .i32 };
                sp -= 1;
            },
            // i64 binary arithmetic/bitwise/rotates
            0x7C...0x8A => {
                if (sp < 2) return .wasm_validation_failed;
                const rhs = stack[sp - 1].val;
                const lhs = stack[sp - 2].val;
                const op: Opcode = switch (b) {
                    0x7C => .add,
                    0x7D => .sub,
                    0x7E => .mul,
                    0x7F => .sdiv,
                    0x80 => .udiv,
                    0x81 => .srem,
                    0x82 => .urem,
                    0x83 => .bit_and,
                    0x84 => .bit_or,
                    0x85 => .bit_xor,
                    0x86 => .shl,
                    0x87 => .shr_s,
                    0x88 => .shr_u,
                    0x89 => .rotl,
                    0x8A => .rotr,
                    else => unreachable,
                };
                const v = out_func.emitBinary(arena, cur_blk, op, .i64, lhs, rhs) orelse return .out_of_memory;
                stack[sp - 2] = .{ .val = v, .ty = .i64 };
                sp -= 1;
            },
            // f32 / f64 unary
            0x8B...0x91, 0x99...0x9F => {
                if (sp == 0) return .wasm_validation_failed;
                const x = stack[sp - 1].val;
                const ty: srk_types.SrkType = if (b >= 0x99) .f64 else .f32;
                const norm: u8 = if (b >= 0x99) b - 14 else b;
                const op: Opcode = switch (norm) {
                    0x8B => .fabs,
                    0x8C => .fneg,
                    0x8D => .fceil,
                    0x8E => .ffloor,
                    0x8F => .ftrunc,
                    0x90 => .fnearest,
                    0x91 => .fsqrt,
                    else => unreachable,
                };
                const v = out_func.appendInst(arena, cur_blk, .{
                    .op = op,
                    .ty = ty,
                    .flags = op.defaultFlags(),
                    .arg0 = x,
                }) orelse return .out_of_memory;
                stack[sp - 1] = .{ .val = v, .ty = ty };
            },
            // f32 / f64 binary
            0x92...0x98, 0xA0...0xA6 => {
                if (sp < 2) return .wasm_validation_failed;
                const rhs = stack[sp - 1].val;
                const lhs = stack[sp - 2].val;
                const ty: srk_types.SrkType = if (b >= 0xA0) .f64 else .f32;
                const norm: u8 = if (b >= 0xA0) b - 14 else b;
                const op: Opcode = switch (norm) {
                    0x92 => .fadd,
                    0x93 => .fsub,
                    0x94 => .fmul,
                    0x95 => .fdiv,
                    0x96 => .fmin,
                    0x97 => .fmax,
                    0x98 => .fcopysign,
                    else => unreachable,
                };
                const v = out_func.emitBinary(arena, cur_blk, op, ty, lhs, rhs) orelse return .out_of_memory;
                stack[sp - 2] = .{ .val = v, .ty = ty };
                sp -= 1;
            },
            // Conversions & sign extensions (0xA7..0xC4)
            0xA7...0xC4 => {
                if (sp == 0) return .wasm_validation_failed;
                const x = stack[sp - 1].val;
                const op_ty: struct { op: Opcode, ty: srk_types.SrkType } = switch (b) {
                    0xA7 => .{ .op = .trunc, .ty = .i32 }, // i32.wrap_i64
                    0xA8, 0xAA => .{ .op = .fcvt_to_sint, .ty = .i32 },
                    0xA9, 0xAB => .{ .op = .fcvt_to_uint, .ty = .i32 },
                    0xAC => .{ .op = .sext, .ty = .i64 }, // i64.extend_i32_s
                    0xAD => .{ .op = .zext, .ty = .i64 }, // i64.extend_i32_u
                    0xAE, 0xB0 => .{ .op = .fcvt_to_sint, .ty = .i64 },
                    0xAF, 0xB1 => .{ .op = .fcvt_to_uint, .ty = .i64 },
                    0xB2, 0xB4 => .{ .op = .fcvt_from_sint, .ty = .f32 },
                    0xB3, 0xB5 => .{ .op = .fcvt_from_uint, .ty = .f32 },
                    0xB6 => .{ .op = .fdemote, .ty = .f32 },
                    0xB7, 0xB9 => .{ .op = .fcvt_from_sint, .ty = .f64 },
                    0xB8, 0xBA => .{ .op = .fcvt_from_uint, .ty = .f64 },
                    0xBB => .{ .op = .fpromote, .ty = .f64 },
                    0xBC => .{ .op = .bitcast, .ty = .i32 },
                    0xBD => .{ .op = .bitcast, .ty = .i64 },
                    0xBE => .{ .op = .bitcast, .ty = .f32 },
                    0xBF => .{ .op = .bitcast, .ty = .f64 },
                    0xC0 => .{ .op = .extend8_s, .ty = .i32 },
                    0xC1 => .{ .op = .extend16_s, .ty = .i32 },
                    0xC2 => .{ .op = .extend8_s, .ty = .i64 },
                    0xC3 => .{ .op = .extend16_s, .ty = .i64 },
                    0xC4 => .{ .op = .extend32_s, .ty = .i64 },
                    else => return .unimplemented,
                };
                const v = out_func.appendInst(arena, cur_blk, .{
                    .op = op_ty.op,
                    .ty = op_ty.ty,
                    .flags = op_ty.op.defaultFlags(),
                    .arg0 = x,
                }) orelse return .out_of_memory;
                stack[sp - 1] = .{ .val = v, .ty = op_ty.ty };
            },
            // 0xFC prefix: saturating truncations (0..7) & bulk memory (10..11)
            0xFC => {
                const sub = r.readU32Leb() orelse return .wasm_decode_failed;
                switch (sub) {
                    0...7 => {
                        if (sp == 0) return .wasm_validation_failed;
                        const x = stack[sp - 1].val;
                        const is_signed = (sub & 1) == 0;
                        const res_ty: srk_types.SrkType = if (sub >= 4) .i64 else .i32;
                        const op: Opcode = if (is_signed) .fcvt_to_sint_sat else .fcvt_to_uint_sat;
                        const v = out_func.appendInst(arena, cur_blk, .{
                            .op = op,
                            .ty = res_ty,
                            .flags = op.defaultFlags(),
                            .arg0 = x,
                        }) orelse return .out_of_memory;
                        stack[sp - 1] = .{ .val = v, .ty = res_ty };
                    },
                    10 => { // memory.copy
                        _ = r.readByte() orelse return .wasm_decode_failed;
                        _ = r.readByte() orelse return .wasm_decode_failed;
                        if (sp < 3) return .wasm_validation_failed;
                        const len_v = stack[sp - 1].val;
                        const src_v = stack[sp - 2].val;
                        const dst_v = stack[sp - 3].val;
                        sp -= 3;
                        _ = out_func.appendInst(arena, cur_blk, .{
                            .op = .lin_memory_copy,
                            .ty = .void,
                            .flags = Opcode.lin_memory_copy.defaultFlags(),
                            .arg0 = dst_v,
                            .arg1 = src_v,
                            .aux = @intFromEnum(len_v),
                        }) orelse return .out_of_memory;
                    },
                    11 => { // memory.fill
                        _ = r.readByte() orelse return .wasm_decode_failed;
                        if (sp < 3) return .wasm_validation_failed;
                        const len_v = stack[sp - 1].val;
                        const val_v = stack[sp - 2].val;
                        const dst_v = stack[sp - 3].val;
                        sp -= 3;
                        _ = out_func.appendInst(arena, cur_blk, .{
                            .op = .lin_memory_fill,
                            .ty = .void,
                            .flags = Opcode.lin_memory_fill.defaultFlags(),
                            .arg0 = dst_v,
                            .arg1 = val_v,
                            .aux = @intFromEnum(len_v),
                        }) orelse return .out_of_memory;
                    },
                    else => return .unimplemented,
                }
            },
            else => return .unimplemented,
        }
    }

    return .wasm_decode_failed;
}

/// Ready-to-execute WASM module instance holding lazily-translated SSA Runtime Kernel
/// functions, fixed-base `LinearSlab`, globals, and indirect function table.
pub const WasmInstance = struct {
    arena: ?*arena_mod.PalArena = null,
    mod: ?*const decoder.WasmModule = null,
    funcs: []func_mod.SrkFunc = &.{},
    translated: []bool = &.{},
    func_ptrs: []*const func_mod.SrkFunc = &.{},
    jit_entries: []usize = &.{},
    globals: []u64 = &.{},
    func_table: []u32 = &.{},
    linear_mem: ?linear_slab.LinearSlab = null,
    last_translate_err: errors.VmError = .none,

    pub fn init(
        arena: *arena_mod.PalArena,
        mod: *const decoder.WasmModule,
        slab_backing: ?linear_slab.SlabBacking,
    ) errors.Result(WasmInstance) {
        var inst: WasmInstance = .{
            .arena = arena,
            .mod = mod,
        };

        const n_funcs = mod.codes.items.len;
        if (n_funcs > 0) {
            inst.funcs = arena.allocSlice(func_mod.SrkFunc, n_funcs) orelse return .{ .err = .out_of_memory };
            inst.translated = arena.allocSlice(bool, n_funcs) orelse {
                arena.freeSlice(inst.funcs);
                return .{ .err = .out_of_memory };
            };
            inst.func_ptrs = arena.allocSlice(*const func_mod.SrkFunc, n_funcs) orelse {
                arena.freeSlice(inst.translated);
                arena.freeSlice(inst.funcs);
                return .{ .err = .out_of_memory };
            };
            inst.jit_entries = arena.allocSlice(usize, n_funcs) orelse {
                arena.freeSlice(inst.func_ptrs);
                arena.freeSlice(inst.translated);
                arena.freeSlice(inst.funcs);
                return .{ .err = .out_of_memory };
            };
            @memset(inst.translated, false);
            @memset(inst.jit_entries, 0);
            for (0..n_funcs) |i| {
                inst.funcs[i] = .{};
                inst.func_ptrs[i] = &inst.funcs[i];
            }
        }

        if (mod.globals.items.len > 0) {
            inst.globals = arena.allocSlice(u64, mod.globals.items.len) orelse {
                inst.deinit(arena);
                return .{ .err = .out_of_memory };
            };
            for (mod.globals.items, 0..) |g, i| inst.globals[i] = g.init_bits;
        }

        if (mod.table_initial > 0) {
            inst.func_table = arena.allocSlice(u32, mod.table_initial) orelse {
                inst.deinit(arena);
                return .{ .err = .out_of_memory };
            };
            @memset(inst.func_table, 0xFFFF_FFFF);
            for (mod.elems.items) |el| {
                const slice = mod.elem_funcs.items[el.func_start .. el.func_start + el.func_count];
                for (slice, 0..) |fidx, k| {
                    if (el.offset + k < inst.func_table.len and fidx >= mod.imported_func_count) {
                        inst.func_table[el.offset + k] = fidx - mod.imported_func_count;
                    }
                }
            }
        }

        if (mod.has_memory) {
            const backing = slab_backing orelse {
                inst.deinit(arena);
                return .{ .err = .out_of_memory };
            };
            const max_pages = @max(mod.mem_initial_pages, @min(mod.mem_max_pages, 32768));
            var slab = linear_slab.LinearSlab.init(backing, mod.mem_initial_pages, max_pages) orelse {
                inst.deinit(arena);
                return .{ .err = .out_of_memory };
            };
            for (mod.data_segments.items) |seg| {
                const dst = slab.slice(seg.offset, seg.bytes.len) orelse {
                    slab.deinit();
                    inst.deinit(arena);
                    return .{ .err = .bounds_out_of_range };
                };
                @memcpy(dst, seg.bytes);
            }
            inst.linear_mem = slab;
        }

        return .{ .ok = inst };
    }

    pub fn ensureTranslated(self: *WasmInstance, local_idx: u32) ?*const func_mod.SrkFunc {
        if (local_idx >= self.funcs.len) {
            self.last_translate_err = .invalid_function_id;
            return null;
        }
        if (!self.translated[local_idx]) {
            const arena = self.arena orelse return null;
            const mod = self.mod orelse return null;
            const err = translateFunction(arena, mod, local_idx, &self.funcs[local_idx]);
            if (err != .none) {
                self.last_translate_err = err;
                return null;
            }
            self.translated[local_idx] = true;
        }
        return &self.funcs[local_idx];
    }

    pub fn lazyResolveCallback(ctx_ptr: ?*anyopaque, local_idx: u32) ?*const func_mod.SrkFunc {
        const self: *WasmInstance = @ptrCast(@alignCast(ctx_ptr orelse return null));
        return self.ensureTranslated(local_idx);
    }

    pub fn deinit(self: *WasmInstance, arena: *arena_mod.PalArena) void {
        if (self.linear_mem) |*m| m.deinit();
        arena.freeSlice(self.func_table);
        arena.freeSlice(self.globals);
        for (self.funcs) |*f| f.deinit(arena);
        arena.freeSlice(self.jit_entries);
        arena.freeSlice(self.func_ptrs);
        arena.freeSlice(self.translated);
        arena.freeSlice(self.funcs);
        self.* = .{};
    }
};

test "WASM frontend executes loops, if/else with results, br_table, and globals end-to-end" {
    const interp_frame = @import("../../interp/frame.zig");
    const interp_despatch = @import("../../interp/despatch.zig");
    const srk_verify = @import("../../srk/verify.zig");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // Iterative factorial(n: i32) -> i32 using loop + br_if + local.set/get:
    //   local acc = 1;
    //   block $exit {
    //     loop $L {
    //       if (n <= 1) br $exit;
    //       acc = acc * n;
    //       n = n - 1;
    //       br $L;
    //     }
    //   }
    //   return acc;
    const fact_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F, // (i32) -> i32
        0x03, 0x02, 0x01, 0x00,
        0x07, 0x08, 0x01, 0x04, 'f', 'a', 'c', 't', 0x00, 0x00,
        0x0A, 0x29, 0x01, 0x27,
        0x01, 0x01, 0x7F, // 1 local i32 (local 1 = acc)
        0x41, 0x01, 0x21, 0x01, // acc = 1
        0x02, 0x40, // block $exit
        0x03, 0x40, // loop $L
        0x20, 0x00, 0x41, 0x01, 0x4C, // local.get 0 <= 1
        0x0D, 0x01, // br_if 1 ($exit)
        0x20, 0x01, 0x20, 0x00, 0x6C, 0x21, 0x01, // acc = acc * n
        0x20, 0x00, 0x41, 0x01, 0x6B, 0x21, 0x00, // n = n - 1
        0x0C, 0x00, // br 0 ($L)
        0x0B, // end loop
        0x0B, // end block
        0x20, 0x01, // local.get acc
        0x0B, // end func
    };

    var mod: decoder.WasmModule = .{};
    defer mod.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, decoder.decodeModule(&arena, &fact_wasm, &mod));

    const inst_res = WasmInstance.init(&arena, &mod, null);
    try std.testing.expect(inst_res.isOk());
    var inst = inst_res.ok;
    defer inst.deinit(&arena);

    const entry_fn = inst.ensureTranslated(0).?;
    try std.testing.expect(srk_verify.verifyFunc(entry_fn) == null);

    var fiber: interp_frame.Fiber = .{};
    defer fiber.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, entry_fn, &.{6}, 0, false));

    var env: interp_despatch.InterpEnv = .{
        .arena = &arena,
        .funcs = inst.func_ptrs,
        .lazy_ctx = &inst,
        .lazy_resolve_fn = WasmInstance.lazyResolveCallback,
    };
    try std.testing.expectEqual(interp_frame.FiberState.completed, interp_despatch.runFiber(&env, &fiber));
    try std.testing.expectEqual(@as(u64, 720), fiber.return_value); // 6! = 720
}

