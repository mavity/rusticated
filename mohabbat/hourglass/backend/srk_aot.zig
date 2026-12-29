//! Relocation-free W^X-safe native flat-binary AOT emitter & parser (`srk_aot.zig`).
//!
//! Compiles every function in an `SrkModule` via DDLJ (`compileFuncWithCtx`)
//! into a single contiguous payload buffer with zero link-time relocations:
//!   [FlatAotHeader (48 B)]
//!   [fn_offsets: u32[func_count]]          (relative to `code_offset`)
//!   [func_table: u32[func_table_len]]      (function indices)
//!   [host_imports: u16[host_import_count]] (canonical `EnvImportId` values)
//!   [data_slab: u8[data_slab_len]]         (aligned static data slab)
//!   [padding to 4096-byte page boundary]
//!   [code: aligned machine code bytes]     (strictly RX-mappable, 16-byte aligned per fn)

const builtin = @import("builtin");
const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const wire = @import("../srk/wire.zig");
const codebuf = @import("codebuf.zig");
const a64 = @import("aarch64.zig");
const x64 = @import("x86_64.zig");
const jit_compile = @import("../jit/compile.zig");
const jit_regalloc = @import("../jit/regalloc.zig");

pub const MAGIC = [4]u8{ 'S', 'R', 'K', 'A' };
pub const VERSION: u16 = 2;
pub const CODE_PAGE_ALIGN: usize = 4096;
pub const NO_ENTRY: u32 = 0xFFFF_FFFF;

pub const HostAbi = enum(u8) {
    aapcs64 = 0,
    win64 = 1,
    sysv64 = 2,
};

pub const FlatAotHeader = extern struct {
    magic: [4]u8 = MAGIC,
    version: u16 = VERSION,
    arch: u8 = 0, // TargetArch: 0 = aarch64, 1 = x86_64
    host_abi: u8 = 0, // HostAbi: 0 = aapcs64, 1 = win64, 2 = sysv64
    entry_func_id: u32 = NO_ENTRY,
    func_count: u32 = 0,
    func_table_len: u32 = 0,
    host_import_count: u32 = 0,
    data_slab_offset: u32 = 0,
    data_slab_len: u32 = 0,
    data_slab_align: u32 = 8,
    code_offset: u32 = 0,
    code_len: u32 = 0,
    _reserved: u32 = 0,
};

comptime {
    if (@sizeOf(FlatAotHeader) != 48) @compileError("FlatAotHeader must be 48 bytes");
}

pub const ParsedSrka = struct {
    header: FlatAotHeader,
    fn_offsets_bytes: []const u8,
    func_table_bytes: []const u8,
    host_imports_bytes: []const u8,
    data_slab: []const u8,
    code: []const u8,

    pub fn fnOffset(self: *const ParsedSrka, idx: u32) u32 {
        const off = @as(usize, idx) * 4;
        return std.mem.readInt(u32, self.fn_offsets_bytes[off .. off + 4][0..4], .little);
    }

    pub fn funcTableEntry(self: *const ParsedSrka, idx: u32) u32 {
        const off = @as(usize, idx) * 4;
        return std.mem.readInt(u32, self.func_table_bytes[off .. off + 4][0..4], .little);
    }
};

pub fn parseFlatModule(bytes: []const u8) errors.Result(ParsedSrka) {
    if (bytes.len < @sizeOf(FlatAotHeader)) return .{ .err = .invalid_srk };
    const hdr = std.mem.bytesToValue(FlatAotHeader, bytes[0..@sizeOf(FlatAotHeader)]);
    if (!std.mem.eql(u8, &hdr.magic, &MAGIC)) return .{ .err = .invalid_srk };
    if (hdr.version != VERSION) return .{ .err = .invalid_srk };
    if (hdr.data_slab_align == 0 or (hdr.data_slab_align & (hdr.data_slab_align - 1)) != 0) {
        return .{ .err = .invalid_srk };
    }
    if ((hdr.code_offset % CODE_PAGE_ALIGN) != 0) return .{ .err = .invalid_srk };

    var pos: usize = @sizeOf(FlatAotHeader);
    const fn_off_len = std.math.mul(usize, hdr.func_count, 4) catch return .{ .err = .invalid_srk };
    const fn_off_end = std.math.add(usize, pos, fn_off_len) catch return .{ .err = .invalid_srk };
    if (fn_off_end > bytes.len) return .{ .err = .invalid_srk };
    const fn_offsets_bytes = bytes[pos..fn_off_end];
    pos = fn_off_end;

    const ftab_len = std.math.mul(usize, hdr.func_table_len, 4) catch return .{ .err = .invalid_srk };
    const ftab_end = std.math.add(usize, pos, ftab_len) catch return .{ .err = .invalid_srk };
    if (ftab_end > bytes.len) return .{ .err = .invalid_srk };
    const func_table_bytes = bytes[pos..ftab_end];
    pos = ftab_end;

    const himp_len = std.math.mul(usize, hdr.host_import_count, 2) catch return .{ .err = .invalid_srk };
    const himp_end = std.math.add(usize, pos, himp_len) catch return .{ .err = .invalid_srk };
    if (himp_end > bytes.len) return .{ .err = .invalid_srk };
    const host_imports_bytes = bytes[pos..himp_end];

    const data_end = std.math.add(usize, hdr.data_slab_offset, hdr.data_slab_len) catch return .{ .err = .invalid_srk };
    if (hdr.data_slab_offset < himp_end or data_end > bytes.len) return .{ .err = .invalid_srk };
    const code_end = std.math.add(usize, hdr.code_offset, hdr.code_len) catch return .{ .err = .invalid_srk };
    if (hdr.code_offset < data_end or code_end > bytes.len) return .{ .err = .invalid_srk };

    return .{
        .ok = .{
            .header = hdr,
            .fn_offsets_bytes = fn_offsets_bytes,
            .func_table_bytes = func_table_bytes,
            .host_imports_bytes = host_imports_bytes,
            .data_slab = bytes[hdr.data_slab_offset..data_end],
            .code = bytes[hdr.code_offset..code_end],
        },
    };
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

fn resolveEntryFuncId(mod: *const wire.SrkModule) u32 {
    if (mod.entry_func_id != wire.NO_ENTRY) {
        for (mod.funcs.items) |f| {
            if (f.id == mod.entry_func_id) return mod.entry_func_id;
        }
    }
    const candidates = [_][]const u8{ "run", "_initialize", "_start", "main" };
    for (candidates) |cand| {
        for (mod.symbols.items) |*sym| {
            if (sym.kind == .fn_export and std.mem.eql(u8, sym.name.items, cand)) {
                return sym.target_idx;
            }
        }
    }
    return if (mod.funcs.items.len > 0) 0 else NO_ENTRY;
}

/// Compiles all functions in `mod` into one relocation-free W^X-safe `SRKA` v2
/// payload for `arch` (`aarch64` or `x86_64`).
pub fn emitFlatModule(
    arena: *arena_mod.PalArena,
    mod: *wire.SrkModule,
    arch: jit_regalloc.TargetArch,
    out: *codebuf.CodeBuf,
) errors.VmError {
    const abi: HostAbi = switch (arch) {
        .aarch64 => .aapcs64,
        .x86_64 => .win64,
    };
    return emitFlatModuleWithAbi(arena, mod, arch, abi, out);
}

pub fn emitFlatModuleWithAbi(
    arena: *arena_mod.PalArena,
    mod: *wire.SrkModule,
    arch: jit_regalloc.TargetArch,
    host_abi: HostAbi,
    out: *codebuf.CodeBuf,
) errors.VmError {
    out.bytes.clearRetainingCapacity();

    const n_funcs: u32 = @intCast(mod.funcs.items.len);
    const n_ftab: u32 = @intCast(mod.func_table.items.len);
    const n_himp: u32 = @intCast(mod.host_imports.items.len);

    // Reserve 48-byte header space (patched at end).
    var hdr_zeros: [48]u8 = @splat(0);
    if (!out.emitSlice(arena, &hdr_zeros)) return .out_of_memory;

    // Reserve fn_offsets table (offsets relative to `code_offset`).
    const fn_off_table_pos = out.bytes.items.len;
    for (0..n_funcs) |_| {
        if (!out.emitU32(arena, 0)) return .out_of_memory;
    }

    // Emit func_table indices.
    for (mod.func_table.items) |fn_idx| {
        if (!out.emitU32(arena, fn_idx)) return .out_of_memory;
    }

    // Emit host_imports canonical IDs.
    for (mod.host_imports.items) |imp| {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, imp.host_id, .little);
        if (!out.emitSlice(arena, &b)) return .out_of_memory;
    }

    // Emit aligned data_slab.
    const slab_align = @max(@as(usize, mod.data_slab_align), 8);
    if (!alignPad(out, arena, slab_align)) return .out_of_memory;
    const data_slab_offset: u32 = @intCast(out.bytes.items.len);
    if (mod.data_slab.items.len > 0) {
        if (!out.emitSlice(arena, mod.data_slab.items)) return .out_of_memory;
    }

    // Page-align code segment for strict W^X RX mapping.
    if (!alignPad(out, arena, CODE_PAGE_ALIGN)) return .out_of_memory;
    const code_offset: u32 = @intCast(out.bytes.items.len);

    for (mod.funcs.items, 0..) |*f_mut, fi| {
        if (!alignPad(out, arena, 16)) return .out_of_memory;
        const fn_rel: u32 = @as(u32, @intCast(out.bytes.items.len)) - code_offset;
        std.mem.writeInt(u32, out.bytes.items[fn_off_table_pos + fi * 4 ..][0..4], fn_rel, .little);

        if (!jit_compile.canJitCompileWithCtx(f_mut, arch)) return .jit_unsupported;
        const res = jit_compile.compileFuncWithCtxAbi(arena, f_mut, arch, host_abi == .sysv64);
        if (res.isErr()) return res.err;
        var compiled = res.ok;
        defer compiled.deinit(arena);

        if (!out.emitSlice(arena, compiled.code.bytes.items)) return .out_of_memory;
    }

    const code_len: u32 = @as(u32, @intCast(out.bytes.items.len)) - code_offset;

    const hdr: FlatAotHeader = .{
        .arch = @intFromEnum(arch),
        .host_abi = @intFromEnum(host_abi),
        .entry_func_id = resolveEntryFuncId(mod),
        .func_count = n_funcs,
        .func_table_len = n_ftab,
        .host_import_count = n_himp,
        .data_slab_offset = data_slab_offset,
        .data_slab_len = @intCast(mod.data_slab.items.len),
        .data_slab_align = @intCast(slab_align),
        .code_offset = code_offset,
        .code_len = code_len,
    };
    const hdr_bytes = std.mem.asBytes(&hdr);
    @memcpy(out.bytes.items[0..@sizeOf(FlatAotHeader)], hdr_bytes);

    return .none;
}

/// Emits a strictly relocation-free, loaderless **flat PIC blob** for host-native
/// code (PALs / bare-metal):
///   [offset 0..16]  Entry trampoline (`b entry_fn` on AArch64; `jmp rel32 entry_fn` on x86_64)
///   [16..data_off]  16-byte-aligned compiled functions (all intra-blob calls & data refs PC-relative)
///   [data_off..end] Aligned `data_slab`
/// Zero headers, zero relocation tables, zero absolute addresses.
pub fn emitFlatPicBlob(
    arena: *arena_mod.PalArena,
    mod: *wire.SrkModule,
    arch: jit_regalloc.TargetArch,
    host_abi: HostAbi,
    out: *codebuf.CodeBuf,
) errors.VmError {
    out.bytes.clearRetainingCapacity();

    const n_funcs = mod.funcs.items.len;
    if (n_funcs == 0) return .invalid_srk;
    const entry_id = resolveEntryFuncId(mod);
    if (entry_id == NO_ENTRY) return .invalid_srk;

    // Reserve 16-byte entry trampoline slot at blob offset 0.
    var tramp_zeros: [16]u8 = @splat(0);
    if (!out.emitSlice(arena, &tramp_zeros)) return .out_of_memory;

    const fn_abs_offsets = arena.allocSlice(u32, n_funcs) orelse return .out_of_memory;
    defer arena.freeSlice(fn_abs_offsets);
    @memset(fn_abs_offsets, 0);

    const AllPatch = struct {
        abs_code_offset: u32,
        kind: jit_compile.PicPatchKind,
        target_id_or_off: u32,
        rd: u8,
    };
    var all_patches: arena_mod.PalVec(AllPatch) = .{};
    defer all_patches.deinit(arena);

    for (mod.funcs.items, 0..) |*f_mut, fi| {
        if (!alignPad(out, arena, 16)) return .out_of_memory;
        const fn_base: u32 = @intCast(out.bytes.items.len);
        fn_abs_offsets[fi] = fn_base;

        if (!jit_compile.canJitCompileWithCtx(f_mut, arch)) return .jit_unsupported;
        const res = jit_compile.compileFuncHostNative(arena, f_mut, arch, host_abi == .sysv64);
        if (res.isErr()) return res.err;
        var compiled = res.ok;
        defer compiled.deinit(arena);

        for (compiled.pic_patches.items) |pp| {
            if (!all_patches.append(arena, .{
                .abs_code_offset = fn_base + pp.code_offset,
                .kind = pp.kind,
                .target_id_or_off = pp.target_id_or_off,
                .rd = pp.rd,
            })) return .out_of_memory;
        }
        if (!out.emitSlice(arena, compiled.code.bytes.items)) return .out_of_memory;
    }

    // Place trailing `data_slab` aligned to max(data_slab_align, 16).
    const slab_align = @max(@as(usize, mod.data_slab_align), 16);
    if (!alignPad(out, arena, slab_align)) return .out_of_memory;
    const data_slab_abs: u32 = @intCast(out.bytes.items.len);
    if (mod.data_slab.items.len > 0) {
        if (!out.emitSlice(arena, mod.data_slab.items)) return .out_of_memory;
    }

    // Find entry function's absolute offset and patch offset-0 trampoline.
    var entry_abs: ?u32 = null;
    for (mod.funcs.items, 0..) |f_item, fi| {
        if (f_item.id == entry_id) {
            entry_abs = fn_abs_offsets[fi];
            break;
        }
    }
    const entry_off = entry_abs orelse return .invalid_function_id;
    switch (arch) {
        .aarch64 => {
            const delta_insns: i26 = @intCast(@divExact(@as(i64, entry_off), 4));
            out.patchU32(0, a64.encodeB(delta_insns));
        },
        .x86_64 => {
            out.bytes.items[0] = 0xE9; // jmp rel32
            const rel: i32 = @intCast(@as(i64, entry_off) - 5);
            out.patchU32(1, @bitCast(rel));
        },
    }

    // Patch all PC-relative PIC sites (`blob_origin`, `blob_data_addr`, `direct_call`).
    for (all_patches.items) |pp| {
        switch (arch) {
            .aarch64 => switch (pp.kind) {
                .blob_origin => {
                    const delta: i64 = -@as(i64, pp.abs_code_offset);
                    if (delta < -(1 << 20) or delta >= (1 << 20)) return .jit_compile_failed;
                    out.patchU32(pp.abs_code_offset, a64.encodeAdr(@enumFromInt(pp.rd), @intCast(delta)));
                },
                .blob_data_addr => {
                    const target: i64 = @as(i64, data_slab_abs) + @as(i64, pp.target_id_or_off);
                    const delta: i64 = target - @as(i64, pp.abs_code_offset);
                    if (delta < -(1 << 20) or delta >= (1 << 20)) return .jit_compile_failed;
                    out.patchU32(pp.abs_code_offset, a64.encodeAdr(@enumFromInt(pp.rd), @intCast(delta)));
                },
                .direct_call => {
                    var target_off: ?u32 = null;
                    for (mod.funcs.items, 0..) |f_item, fi| {
                        if (f_item.id == pp.target_id_or_off) {
                            target_off = fn_abs_offsets[fi];
                            break;
                        }
                    }
                    const toff = target_off orelse return .invalid_function_id;
                    const delta_insns: i26 = @intCast(@divExact(@as(i64, toff) - @as(i64, pp.abs_code_offset), 4));
                    out.patchU32(pp.abs_code_offset, a64.encodeBl(delta_insns));
                },
                .func_addr => {
                    const target_fid: u32 = if (pp.target_id_or_off < mod.func_table.items.len)
                        mod.func_table.items[pp.target_id_or_off]
                    else
                        pp.target_id_or_off;
                    var target_off: ?u32 = null;
                    for (mod.funcs.items, 0..) |f_item, fi| {
                        if (f_item.id == target_fid) {
                            target_off = fn_abs_offsets[fi];
                            break;
                        }
                    }
                    const toff = target_off orelse return .invalid_function_id;
                    const delta: i64 = @as(i64, toff) - @as(i64, pp.abs_code_offset);
                    if (delta < -(1 << 20) or delta >= (1 << 20)) return .jit_compile_failed;
                    out.patchU32(pp.abs_code_offset, a64.encodeAdr(@enumFromInt(pp.rd), @intCast(delta)));
                },
            },
            .x86_64 => switch (pp.kind) {
                .blob_origin => {
                    const rel: i32 = @intCast(-@as(i64, pp.abs_code_offset + 4));
                    out.patchU32(pp.abs_code_offset, @bitCast(rel));
                },
                .blob_data_addr => {
                    const target: i64 = @as(i64, data_slab_abs) + @as(i64, pp.target_id_or_off);
                    const rel: i32 = @intCast(target - @as(i64, pp.abs_code_offset + 4));
                    out.patchU32(pp.abs_code_offset, @bitCast(rel));
                },
                .direct_call => {
                    var target_off: ?u32 = null;
                    for (mod.funcs.items, 0..) |f_item, fi| {
                        if (f_item.id == pp.target_id_or_off) {
                            target_off = fn_abs_offsets[fi];
                            break;
                        }
                    }
                    const toff = target_off orelse return .invalid_function_id;
                    const rel: i32 = @intCast(@as(i64, toff) - @as(i64, pp.abs_code_offset + 4));
                    out.patchU32(pp.abs_code_offset, @bitCast(rel));
                },
                .func_addr => {
                    const target_fid: u32 = if (pp.target_id_or_off < mod.func_table.items.len)
                        mod.func_table.items[pp.target_id_or_off]
                    else
                        pp.target_id_or_off;
                    var target_off: ?u32 = null;
                    for (mod.funcs.items, 0..) |f_item, fi| {
                        if (f_item.id == target_fid) {
                            target_off = fn_abs_offsets[fi];
                            break;
                        }
                    }
                    const toff = target_off orelse return .invalid_function_id;
                    const rel: i32 = @intCast(@as(i64, toff) - @as(i64, pp.abs_code_offset + 4));
                    out.patchU32(pp.abs_code_offset, @bitCast(rel));
                },
            },
        }
    }

    return .none;
}

test "emitFlatPicBlob emits relocation-free flat PIC blob and runs natively on Windows and Linux" {
    const func_mod = @import("../srk/func.zig");
    const op_mod = @import("../srk/opcode.zig");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mod: wire.SrkModule = .{
        .flags = wire.FLAG_HOST_NATIVE_PIC,
        .entry_func_id = 1,
    };
    defer mod.deinit(&arena);

    // Put a static u64 constant `0x1122334455667788` at data_slab offset 0.
    var magic_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &magic_bytes, 0x1122_3344_5566_7788, .little);
    try std.testing.expect(mod.data_slab.appendSlice(&arena, &magic_bytes));

    // fn 0: helper(x: u64) -> u64 { return x + 100; }
    var f0: func_mod.SrkFunc = .{ .id = 0, .param_count = 1, .local_count = 1, .result_type = .i64 };
    const b0 = f0.createBlock(&arena).?;
    const p0 = f0.emitBlockParam(&arena, b0, .i64).?;
    const c100 = f0.emitConstI64(&arena, b0, 100).?;
    const sum = f0.emitBinary(&arena, b0, .add, .i64, p0, c100).?;
    _ = f0.emitRet(&arena, b0, sum).?;
    try std.testing.expect(mod.funcs.append(&arena, f0));

    // fn 1 (entry): entry(out_origin_ptr: *u64) -> u64 {
    //   *out_origin_ptr = blob_origin();
    //   val = host_load64(blob_data_addr(0));
    //   return helper(val);
    // }
    var f1: func_mod.SrkFunc = .{ .id = 1, .param_count = 1, .local_count = 1, .result_type = .i64 };
    const eb = f1.createBlock(&arena).?;
    const out_ptr = f1.emitBlockParam(&arena, eb, .raw_ptr).?;
    const orig = f1.appendInst(&arena, eb, .{
        .op = .blob_origin,
        .ty = .raw_ptr,
        .flags = op_mod.Opcode.blob_origin.defaultFlags(),
    }).?;
    _ = f1.appendInst(&arena, eb, .{
        .op = .host_store,
        .ty = .void,
        .flags = op_mod.Opcode.host_store.defaultFlags(),
        .arg0 = out_ptr,
        .arg1 = orig,
        .aux = 0,
    }).?;
    const daddr = f1.appendInst(&arena, eb, .{
        .op = .blob_data_addr,
        .ty = .raw_ptr,
        .flags = op_mod.Opcode.blob_data_addr.defaultFlags(),
        .aux = 0,
    }).?;
    const loaded = f1.appendInst(&arena, eb, .{
        .op = .host_load,
        .ty = .i64,
        .flags = op_mod.Opcode.host_load.defaultFlags(),
        .arg0 = daddr,
        .aux = 0,
    }).?;
    const arg_start: u32 = @intCast(f1.arg_pool.items.len);
    try std.testing.expect(f1.arg_pool.append(&arena, loaded));
    const span_idx: u32 = @intCast(f1.call_spans.items.len);
    try std.testing.expect(f1.call_spans.append(&arena, .{ .start = arg_start, .count = 1, .target_id = 0 }));
    const res = f1.appendInst(&arena, eb, .{
        .op = .call,
        .ty = .i64,
        .flags = op_mod.Opcode.call.defaultFlags(),
        .aux = span_idx,
    }).?;
    _ = f1.emitRet(&arena, eb, res).?;
    try std.testing.expect(mod.funcs.append(&arena, f1));

    var blob_a64: codebuf.CodeBuf = .{};
    defer blob_a64.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, emitFlatPicBlob(&arena, &mod, .aarch64, .aapcs64, &blob_a64));
    try std.testing.expect(blob_a64.bytes.items.len >= 32);

    var blob_x64_sysv: codebuf.CodeBuf = .{};
    defer blob_x64_sysv.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, emitFlatPicBlob(&arena, &mod, .x86_64, .sysv64, &blob_x64_sysv));
    try std.testing.expect(blob_x64_sysv.bytes.items.len >= 32);

    var blob_x64_win: codebuf.CodeBuf = .{};
    defer blob_x64_win.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, emitFlatPicBlob(&arena, &mod, .x86_64, .win64, &blob_x64_win));
    try std.testing.expect(blob_x64_win.bytes.items.len >= 32);

    // Live native execution on Windows ARM64 via VirtualAlloc + VirtualProtect(PAGE_EXECUTE_READ)
    if (builtin.os.tag == .windows and builtin.cpu.arch == .aarch64) {
        const WinK32 = struct {
            extern "kernel32" fn VirtualAlloc(addr: ?*anyopaque, size: usize, alloc_type: u32, protect: u32) callconv(.winapi) ?[*]u8;
            extern "kernel32" fn VirtualProtect(addr: *anyopaque, size: usize, new_protect: u32, old_protect: *u32) callconv(.winapi) i32;
            extern "kernel32" fn VirtualFree(addr: *anyopaque, size: usize, free_type: u32) callconv(.winapi) i32;
            extern "kernel32" fn FlushInstructionCache(proc: ?*anyopaque, base: *const anyopaque, size: usize) callconv(.winapi) i32;
            extern "kernel32" fn GetCurrentProcess() callconv(.winapi) ?*anyopaque;
        };
        const bytes = blob_a64.bytes.items;
        const page = WinK32.VirtualAlloc(null, 4096, 0x3000, 0x04).?; // PAGE_READWRITE
        defer _ = WinK32.VirtualFree(page, 0, 0x8000);
        @memcpy(page[0..bytes.len], bytes);
        var old_prot: u32 = 0;
        try std.testing.expect(WinK32.VirtualProtect(page, 4096, 0x20, &old_prot) != 0); // PAGE_EXECUTE_READ
        _ = WinK32.FlushInstructionCache(WinK32.GetCurrentProcess(), page, bytes.len);

        const EntryFn = *const fn (*u64) callconv(.c) u64;
        const entry: EntryFn = @ptrCast(@alignCast(page));
        var got_origin: u64 = 0;
        const ans = entry(&got_origin);
        try std.testing.expectEqual(@intFromPtr(page), got_origin);
        try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788 + 100), ans);
    }

    // Live native execution on Linux ARM64 (WSL2) via mmap(PROT_READ|PROT_EXEC)
    if (builtin.os.tag == .linux and builtin.cpu.arch == .aarch64) {
        const bytes = blob_a64.bytes.items;
        const page = std.posix.mmap(
            null,
            4096,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        ) catch return error.TestUnexpectedResult;
        defer std.posix.munmap(page);
        @memcpy(page[0..bytes.len], bytes);
        const rc = std.os.linux.mprotect(page.ptr, page.len, .{ .READ = true, .EXEC = true });
        try std.testing.expectEqual(@as(usize, 0), rc);

        const EntryFn = *const fn (*u64) callconv(.c) u64;
        const entry: EntryFn = @ptrCast(@alignCast(page.ptr));
        var got_origin: u64 = 0;
        const ans = entry(&got_origin);
        try std.testing.expectEqual(@intFromPtr(page.ptr), got_origin);
        try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788 + 100), ans);
    }

    // Also test real Linux `host_syscall` (`SYS_getpid = 172` on aarch64) in a flat PIC blob!
    if (builtin.os.tag == .linux and builtin.cpu.arch == .aarch64) {
        var sc_mod: wire.SrkModule = .{ .flags = wire.FLAG_HOST_NATIVE_PIC, .entry_func_id = 0 };
        defer sc_mod.deinit(&arena);
        var sf: func_mod.SrkFunc = .{ .id = 0, .param_count = 0, .local_count = 0, .result_type = .i64 };
        const sb = sf.createBlock(&arena).?;
        const nr = sf.emitConstI64(&arena, sb, 172).?; // SYS_getpid on linux-aarch64
        const sp_idx: u32 = @intCast(sf.call_spans.items.len);
        try std.testing.expect(sf.call_spans.append(&arena, .{ .start = 0, .count = 0, .target_id = 0 }));
        const pid_v = sf.appendInst(&arena, sb, .{
            .op = .host_syscall,
            .ty = .i64,
            .flags = op_mod.Opcode.host_syscall.defaultFlags(),
            .arg0 = nr,
            .aux = sp_idx,
        }).?;
        _ = sf.emitRet(&arena, sb, pid_v).?;
        try std.testing.expect(sc_mod.funcs.append(&arena, sf));

        var sc_blob: codebuf.CodeBuf = .{};
        defer sc_blob.deinit(&arena);
        try std.testing.expectEqual(errors.VmError.none, emitFlatPicBlob(&arena, &sc_mod, .aarch64, .aapcs64, &sc_blob));

        const page = std.posix.mmap(
            null,
            4096,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        ) catch return error.TestUnexpectedResult;
        defer std.posix.munmap(page);
        @memcpy(page[0..sc_blob.bytes.items.len], sc_blob.bytes.items);
        const rc = std.os.linux.mprotect(page.ptr, page.len, .{ .READ = true, .EXEC = true });
        try std.testing.expectEqual(@as(usize, 0), rc);

        const GetPidFn = *const fn () callconv(.c) i64;
        const getpid_fn: GetPidFn = @ptrCast(@alignCast(page.ptr));
        const got_pid = getpid_fn();
        const want_pid: i64 = @intCast(std.os.linux.getpid());
        try std.testing.expectEqual(want_pid, got_pid);
    }
}

test "emitFlatModule produces W^X page-aligned SRKA v2 payload and runs strictly RX" {
    const func_mod = @import("../srk/func.zig");
    const context_mod = @import("../core/context.zig");
    const pal_abi = @import("pal_abi");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mod: wire.SrkModule = .{};
    defer mod.deinit(&arena);
    try std.testing.expect(mod.data_slab.appendSlice(&arena, "SRKA"));
    try std.testing.expect(mod.func_table.append(&arena, 0));
    var sym: wire.Symbol = .{ .kind = .fn_export, .target_idx = 0 };
    try std.testing.expect(sym.name.appendSlice(&arena, "main"));
    try std.testing.expect(mod.symbols.append(&arena, sym));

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
        const parsed = parseFlatModule(out.bytes.items);
        try std.testing.expect(!parsed.isErr());
        const srka = parsed.ok;
        try std.testing.expectEqual(@as(u16, VERSION), srka.header.version);
        try std.testing.expectEqual(@as(u32, 0), srka.header.entry_func_id);
        try std.testing.expectEqual(@as(u32, 1), srka.header.func_count);
        try std.testing.expectEqual(@as(u32, 1), srka.header.func_table_len);
        try std.testing.expectEqual(@as(u32, 0), srka.header.code_offset % CODE_PAGE_ALIGN);
        try std.testing.expectEqual(@as(u32, 0), srka.fnOffset(0));
        try std.testing.expect(srka.header.code_len > 0);
        try std.testing.expectEqualStrings("SRKA", srka.data_slab);

        // Execute strictly W^X (RW copy -> flip PAGE_EXECUTE_READ -> FlushInstructionCache -> call).
        if (builtin.os.tag == .windows and ((builtin.cpu.arch == .aarch64 and arch == .aarch64) or (builtin.cpu.arch == .x86_64 and arch == .x86_64))) {
            const WinK32 = struct {
                extern "kernel32" fn VirtualAlloc(addr: ?*anyopaque, size: usize, alloc_type: u32, protect: u32) callconv(.winapi) ?[*]u8;
                extern "kernel32" fn VirtualProtect(addr: *anyopaque, size: usize, new_protect: u32, old_protect: *u32) callconv(.winapi) i32;
                extern "kernel32" fn VirtualFree(addr: *anyopaque, size: usize, free_type: u32) callconv(.winapi) i32;
                extern "kernel32" fn FlushInstructionCache(proc: ?*anyopaque, base: *const anyopaque, size: usize) callconv(.winapi) i32;
                extern "kernel32" fn GetCurrentProcess() callconv(.winapi) ?*anyopaque;
            };
            const map_len = std.mem.alignForward(usize, srka.code.len, 4096);
            const page = WinK32.VirtualAlloc(null, map_len, 0x3000, 0x04).?; // PAGE_READWRITE
            defer _ = WinK32.VirtualFree(page, 0, 0x8000);
            @memcpy(page[0..srka.code.len], srka.code);
            var old_prot: u32 = 0;
            try std.testing.expect(WinK32.VirtualProtect(page, map_len, 0x20, &old_prot) != 0); // PAGE_EXECUTE_READ (RX only!)
            _ = WinK32.FlushInstructionCache(WinK32.GetCurrentProcess(), page, map_len);

            var scratch: context_mod.ScratchRegs = .{};
            var ctx: context_mod.VmCtx = .{ .scratch = &scratch };
            const EntryFn = *const fn (*context_mod.VmCtx, [*]const u64) callconv(pal_abi.pal_cc) u64;
            const entry: EntryFn = @ptrFromInt(@intFromPtr(page) + srka.fnOffset(srka.header.entry_func_id));
            const args = [_]u64{41};
            try std.testing.expectEqual(@as(u64, 42), entry(&ctx, &args));
            try std.testing.expectEqual(@as(u32, 0), ctx.trap_code);
        }
    }
}

test "SRKA v2 executes call_host and data_slab strictly RX with VmHelpers bridge" {
    const func_mod = @import("../srk/func.zig");
    const op_mod = @import("../srk/opcode.zig");
    const context_mod = @import("../core/context.zig");
    const pal_abi = @import("pal_abi");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mod: wire.SrkModule = .{};
    defer mod.deinit(&arena);
    // 16-byte null-guard prefix + u32(0x1234_5678) at offset 16.
    var slab_bytes: [20]u8 = @splat(0);
    std.mem.writeInt(u32, slab_bytes[16..20], 42, .little);
    try std.testing.expect(mod.data_slab.appendSlice(&arena, &slab_bytes));

    var imp: wire.HostImport = .{ .host_id = 1 };
    try std.testing.expect(imp.name.appendSlice(&arena, "rusticated_debug"));
    try std.testing.expect(mod.host_imports.append(&arena, imp));

    var sym: wire.Symbol = .{ .kind = .fn_export, .target_idx = 0 };
    try std.testing.expect(sym.name.appendSlice(&arena, "main"));
    try std.testing.expect(mod.symbols.append(&arena, sym));

    var f: func_mod.SrkFunc = .{ .id = 0, .param_count = 0, .local_count = 0, .result_type = .i32 };
    const b0 = f.createBlock(&arena).?;
    const addr = f.emitConstI32(&arena, b0, 16).?;
    const val = f.appendInst(&arena, b0, .{
        .op = .lin_load,
        .ty = .i32,
        .flags = op_mod.Opcode.lin_load.defaultFlags(),
        .arg0 = addr,
        .aux = 0,
    }).?;
    const a_start: u32 = @intCast(f.arg_pool.items.len);
    try std.testing.expect(f.arg_pool.append(&arena, val));
    const sp_idx: u32 = @intCast(f.call_spans.items.len);
    try std.testing.expect(f.call_spans.append(&arena, .{ .start = a_start, .count = 1, .target_id = 1 }));
    _ = f.appendInst(&arena, b0, .{
        .op = .call_host,
        .ty = .void,
        .flags = op_mod.Opcode.call_host.defaultFlags(),
        .aux = sp_idx,
    }).?;
    _ = f.emitRet(&arena, b0, val).?;
    try std.testing.expect(mod.funcs.append(&arena, f));

    var out: codebuf.CodeBuf = .{};
    defer out.deinit(&arena);
    const host_arch: jit_regalloc.TargetArch = switch (builtin.cpu.arch) {
        .aarch64 => .aarch64,
        .x86_64 => .x86_64,
        else => return,
    };
    try std.testing.expectEqual(errors.VmError.none, emitFlatModule(&arena, &mod, host_arch, &out));
    const srka = parseFlatModule(out.bytes.items).ok;
    try std.testing.expectEqual(@as(u32, 1), srka.header.host_import_count);

    if (builtin.os.tag == .windows) {
        const WinK32 = struct {
            extern "kernel32" fn VirtualAlloc(addr: ?*anyopaque, size: usize, alloc_type: u32, protect: u32) callconv(.winapi) ?[*]u8;
            extern "kernel32" fn VirtualProtect(addr: *anyopaque, size: usize, new_protect: u32, old_protect: *u32) callconv(.winapi) i32;
            extern "kernel32" fn VirtualFree(addr: *anyopaque, size: usize, free_type: u32) callconv(.winapi) i32;
            extern "kernel32" fn FlushInstructionCache(proc: ?*anyopaque, base: *const anyopaque, size: usize) callconv(.winapi) i32;
            extern "kernel32" fn GetCurrentProcess() callconv(.winapi) ?*anyopaque;
        };
        const State = struct {
            last_host_id: u32 = 0,
            last_arg0: u64 = 0,
            calls: u32 = 0,
        };
        const Bridge = struct {
            fn call(vm_ctx: *context_mod.VmCtx, host_id: u32, args_ptr: [*]const u64, arg_count: u32) callconv(pal_abi.pal_cc) u64 {
                const st: *State = @ptrFromInt(vm_ctx.env_ptr);
                st.last_host_id = host_id;
                st.last_arg0 = if (arg_count > 0) args_ptr[0] else 0;
                st.calls += 1;
                return 0;
            }
        };

        const map_len = std.mem.alignForward(usize, srka.code.len, 4096);
        const page = WinK32.VirtualAlloc(null, map_len, 0x3000, 0x04).?;
        defer _ = WinK32.VirtualFree(page, 0, 0x8000);
        @memcpy(page[0..srka.code.len], srka.code);
        var old_prot: u32 = 0;
        try std.testing.expect(WinK32.VirtualProtect(page, map_len, 0x20, &old_prot) != 0);
        _ = WinK32.FlushInstructionCache(WinK32.GetCurrentProcess(), page, map_len);

        var mem: [64]u8 align(8) = @splat(0);
        @memcpy(mem[0..srka.data_slab.len], srka.data_slab);
        var st: State = .{};
        var helpers: context_mod.VmHelpers = .{ .host_call_bridge = @intFromPtr(&Bridge.call) };
        var scratch: context_mod.ScratchRegs = .{};
        var ctx: context_mod.VmCtx = .{
            .linear_mem_base = @intFromPtr(&mem),
            .linear_mem_len = mem.len,
            .helpers = &helpers,
            .scratch = &scratch,
            .env_ptr = @intFromPtr(&st),
        };
        const EntryFn = *const fn (*context_mod.VmCtx, [*]const u64) callconv(pal_abi.pal_cc) u64;
        const entry: EntryFn = @ptrFromInt(@intFromPtr(page) + srka.fnOffset(srka.header.entry_func_id));
        const empty_args = [_]u64{0};
        const got = entry(&ctx, &empty_args);
        try std.testing.expectEqual(@as(u32, 0), ctx.trap_code);
        try std.testing.expectEqual(@as(u64, 42), got);
        try std.testing.expectEqual(@as(u32, 1), st.calls);
        try std.testing.expectEqual(@as(u32, 1), st.last_host_id);
        try std.testing.expectEqual(@as(u64, 42), st.last_arg0);
    }
}
