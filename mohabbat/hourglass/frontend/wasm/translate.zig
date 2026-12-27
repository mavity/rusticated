//! Single-pass WebAssembly stack-to-SSA Waist IR translator.
//! Translates decoded WASM function bodies into flat `IrFunc` SSA blocks with
//! `"env"` imports lowered to `call_host` safepoints.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const errors = @import("../../core/errors.zig");
const ir_types = @import("../../ir/types.zig");
const op_mod = @import("../../ir/opcode.zig");
const func_mod = @import("../../ir/func.zig");
const decoder = @import("decoder.zig");

const ValueId = op_mod.ValueId;
const Opcode = op_mod.Opcode;

const StackEntry = struct {
    val: ValueId,
    ty: ir_types.IrType,
};

pub fn translateFunction(
    arena: *arena_mod.PalArena,
    mod: *const decoder.WasmModule,
    local_func_idx: u32,
    out_func: *func_mod.IrFunc,
) errors.VmError {
    if (local_func_idx >= mod.func_type_indices.items.len) return .invalid_function_id;
    const type_idx = mod.func_type_indices.items[local_func_idx];
    if (type_idx >= mod.types.items.len) return .wasm_validation_failed;

    const ft = mod.types.items[type_idx];
    const params = mod.typeParams(ft);
    const results = mod.typeResults(ft);
    if (results.len > 1) return .unimplemented;

    out_func.* = .{
        .id = mod.imported_func_count + local_func_idx,
        .param_count = @intCast(params.len),
        .result_type = if (results.len == 1) results[0].toIrType() else .void,
    };

    const entry_blk = out_func.createBlock(arena) orelse return .out_of_memory;

    var locals: [256]StackEntry = undefined;
    var local_count: usize = 0;

    for (params) |pt| {
        if (local_count >= locals.len) return .out_of_memory;
        const ir_ty = pt.toIrType();
        const v = out_func.emitBlockParam(arena, entry_blk, ir_ty) orelse return .out_of_memory;
        locals[local_count] = .{ .val = v, .ty = ir_ty };
        local_count += 1;
    }

    var r: decoder.Reader = .{ .bytes = mod.codes.items[local_func_idx].bytes };
    const local_decl_groups = r.readU32Leb() orelse return .wasm_decode_failed;
    for (0..local_decl_groups) |_| {
        const cnt = r.readU32Leb() orelse return .wasm_decode_failed;
        const vt = r.readValType() orelse return .wasm_decode_failed;
        const ir_ty = vt.toIrType();
        for (0..cnt) |_| {
            if (local_count >= locals.len) return .out_of_memory;
            const z = switch (ir_ty) {
                .i32 => out_func.emitConstI32(arena, entry_blk, 0) orelse return .out_of_memory,
                .i64 => out_func.emitConstI64(arena, entry_blk, 0) orelse return .out_of_memory,
                .f64 => out_func.emitConstF64(arena, entry_blk, 0.0) orelse return .out_of_memory,
                .f32 => out_func.appendInst(arena, entry_blk, .{
                    .op = .const_f32,
                    .ty = .f32,
                    .flags = Opcode.const_f32.defaultFlags(),
                    .aux = 0,
                }) orelse return .out_of_memory,
                else => return .unimplemented,
            };
            locals[local_count] = .{ .val = z, .ty = ir_ty };
            local_count += 1;
        }
    }

    var stack: [256]StackEntry = undefined;
    var sp: usize = 0;

    while (r.remaining() > 0) {
        const b = r.readByte() orelse return .wasm_decode_failed;
        switch (b) {
            0x00 => { // unreachable
                _ = out_func.appendInst(arena, entry_blk, .{
                    .op = .trap,
                    .ty = .void,
                    .flags = Opcode.trap.defaultFlags(),
                }) orelse return .out_of_memory;
                return .none;
            },
            0x01 => {}, // nop
            0x0B => { // end
                const ret_v: ValueId = if (results.len == 1) blk: {
                    if (sp == 0) return .wasm_validation_failed;
                    sp -= 1;
                    break :blk stack[sp].val;
                } else .none;
                _ = out_func.emitRet(arena, entry_blk, ret_v) orelse return .out_of_memory;
                return .none;
            },
            0x0F => { // return
                const ret_v: ValueId = if (results.len == 1) blk: {
                    if (sp == 0) return .wasm_validation_failed;
                    sp -= 1;
                    break :blk stack[sp].val;
                } else .none;
                _ = out_func.emitRet(arena, entry_blk, ret_v) orelse return .out_of_memory;
                return .none;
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
                for (0..cparams.len) |i| {
                    call_args[i] = stack[sp + i].val;
                }
                const res_ty: ir_types.IrType = if (cresults.len == 1) cresults[0].toIrType() else .void;

                const call_val: ValueId = if (func_idx < mod.imported_func_count)
                    out_func.emitCallHost(arena, entry_blk, @intCast(func_idx), res_ty, call_args[0..cparams.len]) orelse return .out_of_memory
                else blk: {
                    const span_idx: u32 = @intCast(out_func.call_spans.items.len);
                    const arg_start: u32 = @intCast(out_func.arg_pool.items.len);
                    if (!out_func.arg_pool.appendSlice(arena, call_args[0..cparams.len])) return .out_of_memory;
                    if (!out_func.call_spans.append(arena, .{
                        .start = arg_start,
                        .count = @intCast(cparams.len),
                        .target_id = @intCast(func_idx - mod.imported_func_count),
                    })) return .out_of_memory;
                    break :blk out_func.appendInst(arena, entry_blk, .{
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
            0x1A => { // drop
                if (sp == 0) return .wasm_validation_failed;
                sp -= 1;
            },
            0x20 => { // local.get
                const idx = r.readU32Leb() orelse return .wasm_decode_failed;
                if (idx >= local_count or sp >= stack.len) return .wasm_validation_failed;
                stack[sp] = locals[idx];
                sp += 1;
            },
            0x21 => { // local.set
                const idx = r.readU32Leb() orelse return .wasm_decode_failed;
                if (idx >= local_count or sp == 0) return .wasm_validation_failed;
                sp -= 1;
                locals[idx] = stack[sp];
            },
            0x22 => { // local.tee
                const idx = r.readU32Leb() orelse return .wasm_decode_failed;
                if (idx >= local_count or sp == 0) return .wasm_validation_failed;
                locals[idx] = stack[sp - 1];
            },
            0x28, 0x29 => { // i32.load, i64.load
                _ = r.readU32Leb() orelse return .wasm_decode_failed; // align
                const offset = r.readU32Leb() orelse return .wasm_decode_failed;
                if (sp == 0) return .wasm_validation_failed;
                const addr = stack[sp - 1].val;
                const ty: ir_types.IrType = if (b == 0x28) .i32 else .i64;
                const v = out_func.appendInst(arena, entry_blk, .{
                    .op = .lin_load,
                    .ty = ty,
                    .flags = Opcode.lin_load.defaultFlags(),
                    .arg0 = addr,
                    .aux = offset,
                }) orelse return .out_of_memory;
                stack[sp - 1] = .{ .val = v, .ty = ty };
            },
            0x36, 0x37 => { // i32.store, i64.store
                _ = r.readU32Leb() orelse return .wasm_decode_failed; // align
                const offset = r.readU32Leb() orelse return .wasm_decode_failed;
                if (sp < 2) return .wasm_validation_failed;
                const val = stack[sp - 1].val;
                const addr = stack[sp - 2].val;
                sp -= 2;
                _ = out_func.appendInst(arena, entry_blk, .{
                    .op = .lin_store,
                    .ty = .void,
                    .flags = Opcode.lin_store.defaultFlags(),
                    .arg0 = addr,
                    .arg1 = val,
                    .aux = offset,
                }) orelse return .out_of_memory;
            },
            0x3F => { // memory.size
                _ = r.readByte() orelse return .wasm_decode_failed;
                if (sp >= stack.len) return .out_of_memory;
                const v = out_func.appendInst(arena, entry_blk, .{
                    .op = .lin_memory_size,
                    .ty = .i32,
                    .flags = Opcode.lin_memory_size.defaultFlags(),
                }) orelse return .out_of_memory;
                stack[sp] = .{ .val = v, .ty = .i32 };
                sp += 1;
            },
            0x40 => { // memory.grow
                _ = r.readByte() orelse return .wasm_decode_failed;
                if (sp == 0) return .wasm_validation_failed;
                const delta = stack[sp - 1].val;
                const v = out_func.appendInst(arena, entry_blk, .{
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
                const v = out_func.emitConstI32(arena, entry_blk, val) orelse return .out_of_memory;
                stack[sp] = .{ .val = v, .ty = .i32 };
                sp += 1;
            },
            0x42 => { // i64.const
                const val = r.readI64Leb() orelse return .wasm_decode_failed;
                if (sp >= stack.len) return .out_of_memory;
                const v = out_func.emitConstI64(arena, entry_blk, val) orelse return .out_of_memory;
                stack[sp] = .{ .val = v, .ty = .i64 };
                sp += 1;
            },
            // i32 binary arithmetic/bitwise
            0x6A, 0x6B, 0x6C, 0x6D, 0x6E, 0x6F, 0x70, 0x71, 0x72, 0x73, 0x74, 0x75, 0x76 => {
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
                    else => unreachable,
                };
                const v = out_func.emitBinary(arena, entry_blk, op, .i32, lhs, rhs) orelse return .out_of_memory;
                stack[sp - 2] = .{ .val = v, .ty = .i32 };
                sp -= 1;
            },
            // i64 binary arithmetic/bitwise
            0x7C, 0x7D, 0x7E, 0x7F, 0x80, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88 => {
                if (sp < 2) return .wasm_validation_failed;
                const rhs = stack[sp - 1].val;
                const lhs = stack[sp - 2].val;
                const op: Opcode = switch (b) {
                    0x7C => .add,
                    0x7D => .sub,
                    0x7E => .mul,
                    0x7F => .sdiv,
                    0x80 => .udiv,
                    0x83 => .bit_and,
                    0x84 => .bit_or,
                    0x85 => .bit_xor,
                    0x86 => .shl,
                    0x87 => .shr_s,
                    0x88 => .shr_u,
                    else => unreachable,
                };
                const v = out_func.emitBinary(arena, entry_blk, op, .i64, lhs, rhs) orelse return .out_of_memory;
                stack[sp - 2] = .{ .val = v, .ty = .i64 };
                sp -= 1;
            },
            else => return .unimplemented,
        }
    }

    return .wasm_decode_failed;
}

test "WASM frontend decodes, lowers to Waist IR, and executes end-to-end on Cold Interpreter" {
    const interp_frame = @import("../../interp/frame.zig");
    const interp_dispatch = @import("../../interp/dispatch.zig");
    const ir_verify = @import("../../ir/verify.zig");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // (func (export "calc") (param i32 i32) (result i32) (i32.mul (i32.add (local.get 0) (local.get 1)) (i32.const 3)))
    const calc_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00,
        0x07, 0x08, 0x01, 0x04, 'c', 'a', 'l', 'c', 0x00, 0x00,
        0x0A, 0x0C, 0x01, 0x0A, 0x00,
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0x6A, // i32.add
        0x41, 0x03, // i32.const 3
        0x6C, // i32.mul
        0x0B, // end
    };

    var mod: decoder.WasmModule = .{};
    defer mod.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, decoder.decodeModule(&arena, &calc_wasm, &mod));

    var ir_fn: func_mod.IrFunc = .{};
    defer ir_fn.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, translateFunction(&arena, &mod, 0, &ir_fn));
    try std.testing.expect(ir_verify.verifyFunc(&ir_fn) == null);

    var fiber: interp_frame.Fiber = .{};
    defer fiber.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, fiber.pushFrame(&arena, &ir_fn, &.{ 5, 9 }, 0, false));

    const funcs = [_]*const func_mod.IrFunc{&ir_fn};
    var env: interp_dispatch.InterpEnv = .{
        .arena = &arena,
        .funcs = &funcs,
    };
    try std.testing.expectEqual(interp_frame.FiberState.completed, interp_dispatch.runFiber(&env, &fiber));
    try std.testing.expectEqual(@as(u64, 42), fiber.return_value); // (5 + 9) * 3 = 42
}
