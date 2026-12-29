//! Relocation-free native flat-binary AOT emitter (`srk_aot.zig`).
//!
//! Compiles every function in an `SrkModule` via DDLJ (`compileFuncWithCtx`)
//! into a single contiguous payload buffer with zero link-time relocations:
//!   [FlatAotHeader (32 B)]
//!   [fn_offsets: u32[func_count]]        (relative to payload start)
//!   [func_table: u32[func_table_len]]    (function indices)
//!   [data_slab: u8[data_slab_len]]       (aligned static data slab)
//!   [code: aligned machine code bytes]   (16-byte aligned per function)

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const wire = @import("../srk/wire.zig");
const codebuf = @import("codebuf.zig");
const jit_compile = @import("../jit/compile.zig");
const jit_regalloc = @import("../jit/regalloc.zig");

pub const MAGIC = [4]u8{ 'S', 'R', 'K', 'A' };
pub const VERSION: u16 = 1;

pub const FlatAotHeader = extern struct {
    magic: [4]u8 = MAGIC,
    version: u16 = VERSION,
    arch: u8 = 0, // TargetArch: 0 = aarch64, 1 = x86_64
    _pad: u8 = 0,
    func_count: u32 = 0,
    func_table_len: u32 = 0,
    data_slab_offset: u32 = 0,
    data_slab_len: u32 = 0,
    code_offset: u32 = 0,
    code_len: u32 = 0,
};

comptime {
    if (@sizeOf(FlatAotHeader) != 32) @compileError("FlatAotHeader must be 32 bytes");
}

fn alignPad(buf: *codebuf.CodeBuf, arena: *arena_mod.PalArena, alignment: usize) bool {
    const rem = buf.bytes.items.len % alignment;
    if (rem == 0) return true;
    const pad = alignment - rem;
    for (0..pad) |_| {
        if (!buf.emitU8(arena, 0)) return false;
    }
    return true;
}

/// Compiles all functions in `mod` into one relocation-free flat AOT payload
/// for `arch` (`aarch64` or `x86_64`).
pub fn emitFlatModule(
    arena: *arena_mod.PalArena,
    mod: *const wire.SrkModule,
    arch: jit_regalloc.TargetArch,
    out: *codebuf.CodeBuf,
) errors.VmError {
    out.bytes.clearRetainingCapacity();

    const n_funcs: u32 = @intCast(mod.funcs.items.len);
    const n_ftab: u32 = @intCast(mod.func_table.items.len);

    // Reserve header space (patched at end).
    var hdr_zeros: [32]u8 = @splat(0);
    if (!out.emitSlice(arena, &hdr_zeros)) return .out_of_memory;

    // Reserve fn_offsets table.
    const fn_off_table_pos = out.bytes.items.len;
    for (0..n_funcs) |_| {
        if (!out.emitU32(arena, 0)) return .out_of_memory;
    }

    // Emit func_table indices.
    for (mod.func_table.items) |fn_idx| {
        if (!out.emitU32(arena, fn_idx)) return .out_of_memory;
    }

    // Emit aligned data_slab.
    const slab_align = @max(@as(usize, mod.data_slab_align), 8);
    if (!alignPad(out, arena, slab_align)) return .out_of_memory;
    const data_slab_offset: u32 = @intCast(out.bytes.items.len);
    if (mod.data_slab.items.len > 0) {
        if (!out.emitSlice(arena, mod.data_slab.items)) return .out_of_memory;
    }

    // Emit 16-byte aligned compiled machine code per function.
    if (!alignPad(out, arena, 16)) return .out_of_memory;
    const code_offset: u32 = @intCast(out.bytes.items.len);

    for (mod.funcs.items, 0..) |*f_const, fi| {
        if (!alignPad(out, arena, 16)) return .out_of_memory;
        const fn_pos: u32 = @intCast(out.bytes.items.len);
        std.mem.writeInt(u32, out.bytes.items[fn_off_table_pos + fi * 4 ..][0..4], fn_pos, .little);

        if (!jit_compile.canJitCompileWithCtx(f_const, arch)) return .jit_unsupported;
        var f_mut = f_const.*;
        const res = jit_compile.compileFuncWithCtx(arena, &f_mut, arch);
        if (res.isErr()) return res.err;
        var compiled = res.ok;
        defer compiled.deinit(arena);

        if (!out.emitSlice(arena, compiled.code.bytes.items)) return .out_of_memory;
    }

    const code_len: u32 = @as(u32, @intCast(out.bytes.items.len)) - code_offset;

    const hdr: FlatAotHeader = .{
        .arch = @intFromEnum(arch),
        .func_count = n_funcs,
        .func_table_len = n_ftab,
        .data_slab_offset = data_slab_offset,
        .data_slab_len = @intCast(mod.data_slab.items.len),
        .code_offset = code_offset,
        .code_len = code_len,
    };
    const hdr_bytes = std.mem.asBytes(&hdr);
    @memcpy(out.bytes.items[0..32], hdr_bytes);

    return .none;
}

test "emitFlatModule produces relocation-free SRKA payload for aarch64 and x86_64" {
    const func_mod = @import("../srk/func.zig");
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mod: wire.SrkModule = .{};
    defer mod.deinit(&arena);
    try std.testing.expect(mod.data_slab.appendSlice(&arena, "SRKA"));
    try std.testing.expect(mod.func_table.append(&arena, 0));

    var f: func_mod.SrkFunc = .{ .id = 0, .param_count = 1, .local_count = 1, .result_type = .i32 };
    const b0 = f.createBlock(&arena).?;
    const p0 = f.emitBlockParam(&arena, b0, .i32).?;
    const c1 = f.emitConstI32(&arena, b0, 1).?;
    const sum = f.emitBinary(&arena, b0, .add, .i32, p0, c1).?;
    _ = f.emitRet(&arena, b0, sum).?;
    try std.testing.expect(mod.funcs.append(&arena, f));

    for ([_]jit_regalloc.TargetArch{ .aarch64, .x86_64 }) |arch| {
        var out: codebuf.CodeBuf = .{};
        defer out.deinit(&arena);
        try std.testing.expectEqual(errors.VmError.none, emitFlatModule(&arena, &mod, arch, &out));
        try std.testing.expectEqualStrings("SRKA", out.bytes.items[0..4]);
        const hdr = std.mem.bytesToValue(FlatAotHeader, out.bytes.items[0..32]);
        try std.testing.expectEqual(@as(u32, 1), hdr.func_count);
        try std.testing.expectEqual(@as(u32, 1), hdr.func_table_len);
        try std.testing.expectEqual(@as(u32, 4), hdr.data_slab_len);
        try std.testing.expect(hdr.code_len > 0);
        try std.testing.expectEqualStrings(
            "SRKA",
            out.bytes.items[hdr.data_slab_offset .. hdr.data_slab_offset + hdr.data_slab_len],
        );
    }
}
