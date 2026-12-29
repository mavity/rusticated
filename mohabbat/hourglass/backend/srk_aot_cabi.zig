//! C-ABI static library entrypoint exposing Hourglass SRK AOT compilation
//! (`SRKW` -> `.wasm` | ARM64 `SRKA` | AMD64 `SRKA`) to `rustc_codegen_srk`.

const std = @import("std");
const hg = @import("hourglass");

fn pageAllocFn(_: ?*anyopaque, size: usize, align_bytes: usize) ?[*]u8 {
    const a = std.mem.Alignment.fromByteUnits(@max(align_bytes, 1));
    const slice = std.heap.page_allocator.rawAlloc(size, a, @returnAddress()) orelse return null;
    return slice;
}

fn pageFreeFn(_: ?*anyopaque, ptr: [*]u8, size: usize) void {
    std.heap.page_allocator.rawFree(ptr[0..size], std.mem.Alignment.@"1", @returnAddress());
}

fn hostBackingVtable() hg.arena.BackingVtable {
    return .{
        .ctx = null,
        .alloc_fn = &pageAllocFn,
        .free_fn = &pageFreeFn,
    };
}

/// Target kind:
///   0 = wasm32 (`.wasm`)
///   1 = aarch64 (`SRKA`)
///   2 = x86_64 (`SRKA`)
///   3 = aarch64 host-native flat PIC blob
///   4 = x86_64 host-native flat PIC blob
/// Host ABI (for native `SRKA`):
///   0 = aapcs64
///   1 = win64
///   2 = sysv64
/// Returns 0 (`VmError.none`) on success and writes the newly allocated buffer
/// to `out_ptr` / `out_len` (caller must release via `srk_aot_free`).
export fn srk_aot_compile(
    srkw_ptr: [*]const u8,
    srkw_len: usize,
    target_kind: u8,
    host_abi_raw: u8,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) u32 {
    out_ptr.* = null;
    out_len.* = 0;

    var arena = hg.arena.PalArena.init(hostBackingVtable());
    defer arena.deinit();

    var mod: hg.srk_wire.SrkModule = .{};
    defer mod.deinit(&arena);

    const dec_err = hg.srk_wire.decode(srkw_ptr[0..srkw_len], &arena, &mod);
    if (dec_err != .none) return @intFromEnum(dec_err);

    var out: hg.codebuf.CodeBuf = .{};
    defer out.deinit(&arena);

    const abi: hg.srk_aot.HostAbi = switch (host_abi_raw) {
        0 => .aapcs64,
        1 => .win64,
        2 => .sysv64,
        else => return @intFromEnum(hg.errors.VmError.invalid_srk),
    };

    const emit_err: hg.errors.VmError = switch (target_kind) {
        0 => hg.wasm_emit.emitWasmSrkModule(&arena, &mod, &out),
        1 => hg.srk_aot.emitFlatModuleWithAbi(&arena, &mod, .aarch64, abi, &out),
        2 => hg.srk_aot.emitFlatModuleWithAbi(&arena, &mod, .x86_64, abi, &out),
        3 => hg.srk_aot.emitFlatPicBlob(&arena, &mod, .aarch64, abi, &out),
        4 => hg.srk_aot.emitFlatPicBlob(&arena, &mod, .x86_64, abi, &out),
        else => .jit_unsupported,
    };
    if (emit_err != .none) return @intFromEnum(emit_err);

    const len = out.bytes.items.len;
    if (len == 0) return @intFromEnum(hg.errors.VmError.jit_compile_failed);

    const buf = std.heap.page_allocator.alloc(u8, len) catch return @intFromEnum(hg.errors.VmError.out_of_memory);
    @memcpy(buf, out.bytes.items);
    out_ptr.* = buf.ptr;
    out_len.* = len;
    return 0;
}

export fn srk_aot_free(ptr: ?[*]u8, len: usize) callconv(.c) void {
    const p = ptr orelse return;
    if (len == 0) return;
    std.heap.page_allocator.free(p[0..len]);
}
