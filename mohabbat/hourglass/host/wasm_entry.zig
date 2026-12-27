//! Freestanding wasm32 entrypoint for the Hourglass Target Backend.

const hg = @import("hourglass");
const build_options = @import("build_options");

var wasm_scratch_heap: [64 * 1024]u8 align(4096) = undefined;
var wasm_heap_offset: usize = 0;

fn wasmBackingAlloc(_: ?*anyopaque, size: usize, align_bytes: usize) ?[*]u8 {
    const base = @intFromPtr(&wasm_scratch_heap);
    const cur = base + wasm_heap_offset;
    const aligned = @import("std").mem.alignForward(usize, cur, @max(align_bytes, 16));
    const next_off = (aligned - base) + size;
    if (next_off > wasm_scratch_heap.len) return null;
    wasm_heap_offset = next_off;
    return @ptrFromInt(aligned);
}

fn wasmBackingFree(_: ?*anyopaque, _: [*]u8, _: usize) void {}

export fn hourglass_wasm_selfcheck() i32 {
    wasm_heap_offset = 0;
    var arena = hg.arena.PalArena.init(.{
        .ctx = null,
        .alloc_fn = wasmBackingAlloc,
        .free_fn = wasmBackingFree,
    });
    defer arena.deinit();

    var f: hg.ir_func.IrFunc = .{ .id = 0, .param_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);

    const b0 = f.createBlock(&arena) orelse return -1;
    const p0 = f.emitBlockParam(&arena, b0, .i32) orelse return -2;
    const p1 = f.emitBlockParam(&arena, b0, .i32) orelse return -3;
    const sum = f.emitBinary(&arena, b0, .add, .i32, p0, p1) orelse return -4;
    _ = f.emitRet(&arena, b0, sum) orelse return -5;

    if (hg.ir_verify.verifyFunc(&f) != null) return -6;
    const v = hg.value.DynVal.fromInt32(1234);
    return v.asInt32() orelse -7;
}

var emitted_wasm_buf: [8192]u8 = undefined;

export fn hourglass_wasm_emit_ptr() usize {
    return @intFromPtr(&emitted_wasm_buf);
}

/// Emits a Core 2.0 WASM module for `factorial(n: i32) -> i32` into
/// `emitted_wasm_buf` and returns its byte length (or negative on error).
export fn hourglass_wasm_emit_factorial() i32 {
    if (!build_options.enable_wasm_jit) return 0;
    wasm_heap_offset = 0;
    var arena = hg.arena.PalArena.init(.{
        .ctx = null,
        .alloc_fn = wasmBackingAlloc,
        .free_fn = wasmBackingFree,
    });
    defer arena.deinit();

    var f: hg.ir_func.IrFunc = .{ .id = 0, .param_count = 1, .local_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);

    const b_entry = f.createBlock(&arena) orelse return -1;
    const b_loop = f.createBlock(&arena) orelse return -2;
    const b_body = f.createBlock(&arena) orelse return -3;
    const b_exit = f.createBlock(&arena) orelse return -4;

    const pn = f.emitBlockParam(&arena, b_entry, .i32) orelse return -5;
    const c1 = f.emitConstI32(&arena, b_entry, 1) orelse return -6;
    _ = f.appendInst(&arena, b_entry, .{ .op = .local_set, .ty = .void, .flags = hg.opcode.Opcode.local_set.defaultFlags(), .arg0 = pn, .aux = 0 }) orelse return -7;
    _ = f.appendInst(&arena, b_entry, .{ .op = .local_set, .ty = .void, .flags = hg.opcode.Opcode.local_set.defaultFlags(), .arg0 = c1, .aux = 1 }) orelse return -8;
    _ = f.emitBr(&arena, b_entry, b_loop) orelse return -9;

    f.beginBlock(b_loop);
    const cur_i = f.appendInst(&arena, b_loop, .{ .op = .local_get, .ty = .i32, .flags = hg.opcode.Opcode.local_get.defaultFlags(), .aux = 0 }) orelse return -10;
    const one_cmp = f.emitConstI32(&arena, b_loop, 1) orelse return -11;
    const cond = f.emitBinary(&arena, b_loop, .icmp_sgt, .i32, cur_i, one_cmp) orelse return -12;
    _ = f.emitBrIf(&arena, b_loop, cond, b_body, b_exit) orelse return -13;

    f.beginBlock(b_body);
    const acc0 = f.appendInst(&arena, b_body, .{ .op = .local_get, .ty = .i32, .flags = hg.opcode.Opcode.local_get.defaultFlags(), .aux = 1 }) orelse return -14;
    const iv0 = f.appendInst(&arena, b_body, .{ .op = .local_get, .ty = .i32, .flags = hg.opcode.Opcode.local_get.defaultFlags(), .aux = 0 }) orelse return -15;
    const acc1 = f.emitBinary(&arena, b_body, .mul, .i32, acc0, iv0) orelse return -16;
    const one_sub = f.emitConstI32(&arena, b_body, 1) orelse return -17;
    const iv1 = f.emitBinary(&arena, b_body, .sub, .i32, iv0, one_sub) orelse return -18;
    _ = f.appendInst(&arena, b_body, .{ .op = .local_set, .ty = .void, .flags = hg.opcode.Opcode.local_set.defaultFlags(), .arg0 = acc1, .aux = 1 }) orelse return -19;
    _ = f.appendInst(&arena, b_body, .{ .op = .local_set, .ty = .void, .flags = hg.opcode.Opcode.local_set.defaultFlags(), .arg0 = iv1, .aux = 0 }) orelse return -20;
    _ = f.emitBr(&arena, b_body, b_loop) orelse return -21;

    f.beginBlock(b_exit);
    const res = f.appendInst(&arena, b_exit, .{ .op = .local_get, .ty = .i32, .flags = hg.opcode.Opcode.local_get.defaultFlags(), .aux = 1 }) orelse return -22;
    _ = f.emitRet(&arena, b_exit, res) orelse return -23;

    var out: hg.codebuf.CodeBuf = .{};
    defer out.deinit(&arena);
    const err = hg.wasm_emit.emitWasmModule(&arena, &f, .{ .mode = .standalone }, &out);
    if (err != .none) return -100 - @as(i32, @intFromEnum(err));
    if (out.bytes.items.len > emitted_wasm_buf.len) return -200;
    @memcpy(emitted_wasm_buf[0..out.bytes.items.len], out.bytes.items);
    return @intCast(out.bytes.items.len);
}
