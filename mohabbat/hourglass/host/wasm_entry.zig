//! Freestanding wasm32 entrypoint for the Hourglass Target Backend.

const hg = @import("hourglass");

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
