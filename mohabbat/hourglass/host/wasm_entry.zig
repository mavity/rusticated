//! Freestanding wasm32 entrypoint for the Hourglass Target Backend and
//! drop-in `kwemu.wasm` replacement (`export fn run() i32`) running unmodified
//! AArch64 Linux ELF64 binaries inside browser & Node.js hosts with zero JSPI
//! and zero Asyncify.

const std = @import("std");
const pal_abi = @import("pal_abi");
const hg = @import("hourglass");
const build_options = @import("build_options");
const wasm_pal = @import("wasm_env_pal.zig");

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

    var f: hg.srk_func.SrkFunc = .{ .id = 0, .param_count = 2, .result_type = .i32 };
    defer f.deinit(&arena);

    const b0 = f.createBlock(&arena) orelse return -1;
    const p0 = f.emitBlockParam(&arena, b0, .i32) orelse return -2;
    const p1 = f.emitBlockParam(&arena, b0, .i32) orelse return -3;
    const sum = f.emitBinary(&arena, b0, .add, .i32, p0, p1) orelse return -4;
    _ = f.emitRet(&arena, b0, sum) orelse return -5;

    if (hg.srk_verify.verifyFunc(&f) != null) return -6;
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

    var f: hg.srk_func.SrkFunc = .{ .id = 0, .param_count = 1, .local_count = 2, .result_type = .i32 };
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

var jit_arm64_globals: [hg.arm64_translate.CpuSlots.TOTAL_SLOTS]u64 = @splat(0);
var jit_arm64_ctx: hg.context.VmCtx = .{ .scratch = undefined };

export fn hourglass_wasm_arm64_ctx_ptr() usize {
    jit_arm64_ctx.globals_ptr = @intFromPtr(&jit_arm64_globals);
    jit_arm64_ctx.globals_len = jit_arm64_globals.len;
    jit_arm64_ctx.safepoint_countdown = std.math.maxInt(i64);
    jit_arm64_ctx.trap_code = 0;
    return @intFromPtr(&jit_arm64_ctx);
}

export fn hourglass_wasm_arm64_globals_ptr() usize {
    return @intFromPtr(&jit_arm64_globals);
}

/// Lifts a real AArch64 tight loop (`add x0, x0, x1; sub x1, x1, #1; cbnz x1, -8`)
/// into SRK (self-loop fused) and emits a Core 2.0 WASM `.vmctx` module into
/// `emitted_wasm_buf`. Returns byte length (or negative on error).
export fn hourglass_wasm_emit_arm64_loop() i32 {
    if (!build_options.enable_wasm_jit) return 0;
    wasm_heap_offset = 0;
    var arena = hg.arena.PalArena.init(.{
        .ctx = null,
        .alloc_fn = wasmBackingAlloc,
        .free_fn = wasmBackingFree,
    });
    defer arena.deinit();

    // Real AArch64 loop:
    //   0x00: add  x0, x0, x1   (0x8B010000)
    //   0x04: sub  x1, x1, #1   (0xD1000421)
    //   0x08: cbnz x1, -8       (0xB5FFFFC1)
    const insns = [_]u32{ 0x8B01_0000, 0xD100_0421, 0xB5FF_FFC1 };
    var phys = hg.sv48_mmu.PhysAlloc.init(wasm_pal.WasmLinearAlloc.vtable(), 4 * 1024 * 1024) orelse return -10;
    defer phys.deinit();
    var tlb_buf: [16]hg.soft_tlb.SoftTlbEntry = undefined;
    var tlb = hg.soft_tlb.SoftTlb.init(&tlb_buf) orelse return -11;
    var mmu = hg.sv48_mmu.AddressSpace.init(&phys) orelse return -12;
    defer mmu.deinit(&arena, &phys, &tlb);
    const code_va: u64 = 0x400000;
    if (!mmu.mapAnonRange(&phys, &tlb, code_va, 4096, hg.sv48_mmu.PTE_R | hg.sv48_mmu.PTE_W | hg.sv48_mmu.PTE_X)) return -13;
    var raw: [12]u8 = undefined;
    for (insns, 0..) |w, i| std.mem.writeInt(u32, raw[i * 4 ..][0..4], w, .little);
    if (mmu.copyIn(&phys, &tlb, code_va, &raw) != .none) return -14;

    var f: hg.srk_func.SrkFunc = .{};
    defer f.deinit(&arena);
    const lerr = hg.arm64_translate.liftBasicBlock(&arena, &mmu, &phys, &tlb, code_va, &f);
    if (lerr != .none) return -20 - @as(i32, @intFromEnum(lerr));

    var out: hg.codebuf.CodeBuf = .{};
    defer out.deinit(&arena);
    const err = hg.wasm_emit.emitWasmModule(&arena, &f, .{ .mode = .vmctx }, &out);
    if (err != .none) return -100 - @as(i32, @intFromEnum(err));
    if (out.bytes.items.len > emitted_wasm_buf.len) return -200;
    @memcpy(emitted_wasm_buf[0..out.bytes.items.len], out.bytes.items);
    return @intCast(out.bytes.items.len);
}

// ---------------------------------------------------------------------------
// Stackless Async AArch64 ELF64 Emulator (`export fn run() i32`)
// ---------------------------------------------------------------------------

const RunnerState = enum(u8) {
    uninit = 0,
    opening_elf = 1,
    reading_elf = 2,
    opening_interp = 3,
    reading_interp = 4,
    running = 5,
    exited = 6,
};

var g_state: RunnerState = .uninit;
var g_arena: hg.arena.PalArena = undefined;
var g_guest: ?*hg.linux_abi.LinuxGuest = null;
var g_ov: pal_abi.Overlapped = .{};
var g_file_h: u64 = 0;
var g_elf_buf: hg.arena.PalVec(u8) = .{};
var g_interp_buf: hg.arena.PalVec(u8) = .{};
var g_chunk: [16384]u8 = undefined;
var g_args_raw: [8192]u8 = undefined;
var g_args_len: usize = 0;
var g_env_raw: [8192]u8 = undefined;
var g_env_len: usize = 0;
var g_argv: [64][]const u8 = undefined;
var g_argv_len: usize = 0;
var g_envp: [64][]const u8 = undefined;
var g_envp_len: usize = 0;
var g_interp_path: [256]u8 = @splat(0);
var g_exit_code: i32 = 0;

fn parseNulList(raw: []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    var pos: usize = 0;
    while (pos < raw.len and n < out.len) {
        const nul = std.mem.indexOfScalarPos(u8, raw, pos, 0) orelse raw.len;
        const item = raw[pos..nul];
        pos = if (nul < raw.len) nul + 1 else raw.len;
        if (item.len == 0) continue;
        out[n] = item;
        n += 1;
    }
    return n;
}

fn finishAndExit(code: i32) i32 {
    g_exit_code = code;
    g_state = .exited;
    _ = wasm_pal.env.process_exit(code, 0);
    return code;
}

fn startGuest() i32 {
    const guest = g_arena.create(hg.linux_abi.LinuxGuest) orelse return finishAndExit(126);
    const initialized = hg.linux_abi.LinuxGuest.init(&g_arena, wasm_pal.WasmLinearAlloc.vtable(), 16 * 1024 * 1024) orelse return finishAndExit(126);
    guest.* = initialized;
    guest.abi = &wasm_pal.table;
    guest.fds[0] = .{ .kind = .pal_file, .host_fd = 0 };
    guest.fds[1] = .{ .kind = .pal_file, .host_fd = 1 };
    guest.fds[2] = .{ .kind = .pal_file, .host_fd = 2 };

    const interp: ?[]const u8 = if (g_interp_buf.items.len > 0) g_interp_buf.items else null;
    if (guest.loadElfWithInterp(g_elf_buf.items, interp, g_argv[0..g_argv_len], g_envp[0..g_envp_len]) != .none) {
        return finishAndExit(126);
    }
    g_guest = guest;
    g_state = .running;
    return -1;
}

/// Rusticated stackless async entrypoint (drop-in replacement for `kwemu.wasm`).
/// Returns `-1` when parked on pending async `Overlapped` I/O, or `>= 0` on exit.
export fn run() i32 {
    if (g_state == .exited) return g_exit_code;

    if (g_state == .uninit) {
        g_arena = hg.arena.PalArena.init(wasm_pal.WasmLinearAlloc.vtable());
        const an = wasm_pal.env.get_args(&g_args_raw, g_args_raw.len);
        g_args_len = if (an > 0) @min(@as(usize, @intCast(an)), g_args_raw.len) else 0;
        const en = wasm_pal.env.get_env(&g_env_raw, g_env_raw.len);
        g_env_len = if (en > 0) @min(@as(usize, @intCast(en)), g_env_raw.len) else 0;

        var raw_argv: [64][]const u8 = undefined;
        const raw_argc = parseNulList(g_args_raw[0..g_args_len], &raw_argv);
        if (raw_argc == 0) return finishAndExit(127);

        // If invoked as `["kwemu.wasm", "<elf>", ...]`, skip argv[0].
        var start_idx: usize = 0;
        if (raw_argc >= 2 and (std.mem.endsWith(u8, raw_argv[0], "kwemu.wasm") or std.mem.endsWith(u8, raw_argv[0], "hourglass-wasm32.wasm"))) {
            start_idx = 1;
        }
        g_argv_len = raw_argc - start_idx;
        for (0..g_argv_len) |i| g_argv[i] = raw_argv[start_idx + i];
        g_envp_len = parseNulList(g_env_raw[0..g_env_len], &g_envp);

        const prog = g_argv[0];
        g_ov = .{};
        g_state = .opening_elf;
        wasm_pal.env.path_open(&g_ov, prog.ptr, @truncate(prog.len), 0);
    }

    var iter: u32 = 0;
    while (iter < 1024) : (iter += 1) {
        switch (g_state) {
            .opening_elf => {
                if ((@atomicLoad(u32, &g_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return -1;
                if (g_ov.@"error" != 0) return finishAndExit(127);
                g_file_h = g_ov.result_ext;
                g_ov = .{};
                g_state = .reading_elf;
                wasm_pal.env.read(&g_ov, g_file_h, &g_chunk, g_chunk.len);
            },
            .reading_elf => {
                if ((@atomicLoad(u32, &g_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return -1;
                if (g_ov.@"error" != 0) {
                    wasm_pal.env.handle_close(g_file_h);
                    return finishAndExit(126);
                }
                const n: usize = @intCast(@min(g_ov.result_ext, g_chunk.len));
                if (n > 0) {
                    _ = g_elf_buf.appendSlice(&g_arena, g_chunk[0..n]);
                    g_ov = .{};
                    wasm_pal.env.read(&g_ov, g_file_h, &g_chunk, g_chunk.len);
                } else {
                    wasm_pal.env.handle_close(g_file_h);
                    if (hg.arm64_elf.extractInterpPath(g_elf_buf.items)) |ipath| {
                        const cp = @min(ipath.len, g_interp_path.len);
                        @memcpy(g_interp_path[0..cp], ipath[0..cp]);
                        g_ov = .{};
                        g_state = .opening_interp;
                        wasm_pal.env.path_open(&g_ov, &g_interp_path, @truncate(cp), 0);
                    } else {
                        const rc = startGuest();
                        if (rc >= 0) return rc;
                    }
                }
            },
            .opening_interp => {
                if ((@atomicLoad(u32, &g_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return -1;
                if (g_ov.@"error" != 0) return finishAndExit(127);
                g_file_h = g_ov.result_ext;
                g_ov = .{};
                g_state = .reading_interp;
                wasm_pal.env.read(&g_ov, g_file_h, &g_chunk, g_chunk.len);
            },
            .reading_interp => {
                if ((@atomicLoad(u32, &g_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return -1;
                if (g_ov.@"error" != 0) {
                    wasm_pal.env.handle_close(g_file_h);
                    return finishAndExit(126);
                }
                const n: usize = @intCast(@min(g_ov.result_ext, g_chunk.len));
                if (n > 0) {
                    _ = g_interp_buf.appendSlice(&g_arena, g_chunk[0..n]);
                    g_ov = .{};
                    wasm_pal.env.read(&g_ov, g_file_h, &g_chunk, g_chunk.len);
                } else {
                    wasm_pal.env.handle_close(g_file_h);
                    const rc = startGuest();
                    if (rc >= 0) return rc;
                }
            },
            .running => {
                const guest = g_guest orelse return finishAndExit(126);
                const st = guest.step(64);
                switch (st) {
                    .yielded => {},
                    .suspended => return -1,
                    .exited => return finishAndExit(guest.exit_code),
                    .trapped => return finishAndExit(139),
                }
            },
            .exited => return g_exit_code,
            .uninit => return -1,
        }
    }
    return -1;
}
