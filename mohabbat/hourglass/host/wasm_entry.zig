//! Freestanding wasm32 entrypoint for the unified Hourglass DDLJ WASM runtime
//! (`ddlj.wasm`, `export fn run() i32`).
//!
//! Shares one SRK + Cold Interpreter + DDLJ WASM Emitter (`wasm_emit.zig`) core
//! to deliver both:
//! - AArch64 Linux ELF64 emulation (`LinuxGuest` + `Sv48Mmu` + `SoftTlb`), and
//! - Node.js / JS / TypeScript emulation (`NodeGuest` + `JsRuntime` + `GcHeap`)
//! inside browser and Node.js hosts with zero JSPI, zero Asyncify, and zero WASI.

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
    const aligned = std.mem.alignForward(usize, cur, @max(align_bytes, 16));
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

/// Compiles a JS/TS numeric function into SRK and emits a Core 2.0 WASM module
/// via the shared DDLJ `wasm_emit.zig` pipeline into `emitted_wasm_buf`.
export fn ddlj_wasm_emit_js() i32 {
    if (!build_options.enable_wasm_jit) return 0;
    wasm_heap_offset = 0;
    var arena = hg.arena.PalArena.init(.{
        .ctx = null,
        .alloc_fn = wasmBackingAlloc,
        .free_fn = wasmBackingFree,
    });
    defer arena.deinit();

    var atoms = hg.js_atom.AtomTable.init(&arena);
    defer atoms.deinit();
    var f: hg.srk_func.SrkFunc = .{};
    defer f.deinit(&arena);

    const ts_src =
        \\export function sumTo(n: number): number {
        \\  let acc: number = 0;
        \\  for (let i: number = 1; i <= n; i = i + 1) {
        \\    acc = acc + i;
        \\  }
        \\  return acc;
        \\}
    ;
    var p = hg.js_parser.Parser.init(&arena, &atoms, ts_src, &f);
    defer p.deinit();
    if (p.compileFunction() != .none) return -50;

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
// Unified Stackless Async AArch64 ELF64 + Node.js/JS Emulator (`export fn run() i32`)
// ---------------------------------------------------------------------------

const RunnerState = enum(u8) {
    uninit = 0,
    opening_elf = 1,
    reading_elf = 2,
    opening_interp = 3,
    reading_interp = 4,
    running_arm64 = 5,
    running_node = 6,
    exited = 7,
};

var g_state: RunnerState = .uninit;
var g_arena: hg.arena.PalArena = undefined;
var g_arm64_guest: ?*hg.linux_abi.LinuxGuest = null;
var g_node_guest: ?*hg.js_node_host.NodeGuest = null;
var g_ov: pal_abi.Overlapped = .{};
var g_file_h: u64 = 0;
var g_elf_buf: hg.arena.PalVec(u8) = .{};
var g_interp_buf: hg.arena.PalVec(u8) = .{};
var g_chunk: [16384]u8 = undefined;
var g_args_buf: []u8 = &.{};
var g_env_buf: []u8 = &.{};
var g_argv: [128][]const u8 = undefined;
var g_argv_len: usize = 0;
var g_envp: [128][]const u8 = undefined;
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

fn pathBasename(p: []const u8) []const u8 {
    var i = p.len;
    while (i > 0) {
        i -= 1;
        if (p[i] == '/' or p[i] == '\\') return p[i + 1 ..];
    }
    return p;
}

fn isSelfModuleName(arg0: []const u8) bool {
    const b = pathBasename(arg0);
    return std.mem.eql(u8, b, "ddlj.wasm") or
        std.mem.eql(u8, b, "kwemu.wasm") or
        std.mem.eql(u8, b, "hourglass-wasm32.wasm");
}

fn isNodeCommandName(arg0: []const u8) bool {
    const b = pathBasename(arg0);
    return std.mem.eql(u8, b, "node") or
        std.mem.eql(u8, b, "node.wasm") or
        std.mem.eql(u8, b, "node.exe") or
        std.mem.eql(u8, b, "npm") or
        std.mem.eql(u8, b, "npx");
}

fn isJsSourcePath(p: []const u8) bool {
    return std.mem.endsWith(u8, p, ".js") or
        std.mem.endsWith(u8, p, ".mjs") or
        std.mem.endsWith(u8, p, ".cjs") or
        std.mem.endsWith(u8, p, ".ts") or
        std.mem.endsWith(u8, p, ".mts");
}

fn finishAndExit(code: i32) i32 {
    g_exit_code = code;
    g_state = .exited;
    _ = wasm_pal.env.process_exit(code, 0);
    return code;
}

const WasmJitFn = *const fn (*hg.context.VmCtx, [*]const u64) callconv(.c) u64;

fn makeWasmJitStub(comptime id: usize) WasmJitFn {
    return struct {
        fn stub(_: *hg.context.VmCtx, _: [*]const u64) callconv(.c) u64 {
            return id;
        }
    }.stub;
}

const WASM_JIT_SLOT_COUNT = 64;
const wasm_jit_stubs: [WASM_JIT_SLOT_COUNT]WasmJitFn = blk: {
    var arr: [WASM_JIT_SLOT_COUNT]WasmJitFn = undefined;
    for (0..WASM_JIT_SLOT_COUNT) |i| {
        arr[i] = makeWasmJitStub(i);
    }
    break :blk arr;
};
var wasm_jit_next_slot: usize = 0;

fn wasmJitCompile(f: *const hg.srk_func.SrkFunc) usize {
    if (!build_options.enable_wasm_jit) return 0;
    if (wasm_pal.env.kw_host_jit_caps() == 0) return 0;
    if (wasm_jit_next_slot >= WASM_JIT_SLOT_COUNT) return 0;
    // Only tier-up functions that don't require `tlb_fill_slow` import (pure/globals/linear-memory hot loops).
    for (f.insts.items) |inst| {
        switch (inst.op) {
            .tlb_load, .tlb_store, .call_host, .call, .call_indirect => return 0,
            else => {},
        }
    }
    const slot_idx: usize = @intFromPtr(wasm_jit_stubs[wasm_jit_next_slot]);
    var out: hg.codebuf.CodeBuf = .{};
    defer out.deinit(&g_arena);
    const err = hg.wasm_emit.emitWasmModule(&g_arena, @constCast(f), .{
        .mode = .kw_jit,
        .slot_idx = @truncate(slot_idx),
    }, &out);
    if (err != .none) return 0;
    if (wasm_pal.env.kw_host_jit_compile(out.bytes.items.ptr, @truncate(out.bytes.items.len), @truncate(slot_idx), 0) != 0) {
        return 0;
    }
    wasm_jit_next_slot += 1;
    return slot_idx;
}

fn startArm64Guest() i32 {
    const guest = g_arena.create(hg.linux_abi.LinuxGuest) orelse return finishAndExit(126);
    const initialized = hg.linux_abi.LinuxGuest.init(&g_arena, wasm_pal.WasmLinearAlloc.vtable(), 16 * 1024 * 1024) orelse return finishAndExit(126);
    guest.* = initialized;
    guest.abi = &wasm_pal.table;
    guest.wasm_jit_compile_fn = &wasmJitCompile;
    guest.fds[0] = .{ .kind = .pal_file, .host_fd = 0 };
    guest.fds[1] = .{ .kind = .pal_file, .host_fd = 1 };
    guest.fds[2] = .{ .kind = .pal_file, .host_fd = 2 };

    const interp: ?[]const u8 = if (g_interp_buf.items.len > 0) g_interp_buf.items else null;
    if (guest.loadElfWithInterp(g_elf_buf.items, interp, g_argv[0..g_argv_len], g_envp[0..g_envp_len]) != .none) {
        return finishAndExit(126);
    }
    g_arm64_guest = guest;
    g_state = .running_arm64;
    return -1;
}

fn startNodeGuest() i32 {
    const guest = hg.js_node_host.NodeGuest.init(&g_arena, &wasm_pal.table, wasm_pal.WasmLinearAlloc.vtable(), 8 * 1024 * 1024) orelse return finishAndExit(126);
    guest.start(g_argv[0..g_argv_len], g_envp[0..g_envp_len]);
    g_node_guest = guest;
    if (guest.exited) return finishAndExit(guest.exit_code);
    g_state = .running_node;
    return -1;
}

/// Rusticated stackless async entrypoint for `ddlj.wasm` (unified ARM64 + Node.js).
/// Returns `-1` when parked on pending async `Overlapped` I/O, or `>= 0` on exit.
export fn run() i32 {
    if (g_state == .exited) return g_exit_code;

    if (g_state == .uninit) {
        g_arena = hg.arena.PalArena.init(wasm_pal.WasmLinearAlloc.vtable());

        // Dynamically size args and env buffers (no fixed 8 KiB truncation).
        const need_a = wasm_pal.env.get_args(null, 0);
        const cap_a: usize = if (need_a > 0) @intCast(need_a + 16) else 8192;
        g_args_buf = g_arena.allocSlice(u8, cap_a) orelse return finishAndExit(126);
        const an = wasm_pal.env.get_args(g_args_buf.ptr, @truncate(g_args_buf.len));
        const args_len: usize = if (an > 0) @min(@as(usize, @intCast(an)), g_args_buf.len) else 0;

        const need_e = wasm_pal.env.get_env(null, 0);
        const cap_e: usize = if (need_e > 0) @intCast(need_e + 16) else 8192;
        g_env_buf = g_arena.allocSlice(u8, cap_e) orelse return finishAndExit(126);
        const en = wasm_pal.env.get_env(g_env_buf.ptr, @truncate(g_env_buf.len));
        const env_len: usize = if (en > 0) @min(@as(usize, @intCast(en)), g_env_buf.len) else 0;

        var raw_argv: [128][]const u8 = undefined;
        const raw_argc = parseNulList(g_args_buf[0..args_len], &raw_argv);
        if (raw_argc == 0) return finishAndExit(127);

        var start_idx: usize = 0;
        if (raw_argc >= 2 and isSelfModuleName(raw_argv[0])) {
            start_idx = 1;
        }
        g_argv_len = raw_argc - start_idx;
        for (0..g_argv_len) |i| g_argv[i] = raw_argv[start_idx + i];
        g_envp_len = parseNulList(g_env_buf[0..env_len], &g_envp);

        const prog = g_argv[0];
        if (isNodeCommandName(prog)) {
            const rc = startNodeGuest();
            if (rc >= 0) return rc;
        } else if (isJsSourcePath(prog)) {
            // Shift argv right to prepend `"node"` so `NodeGuest` runs the script.
            if (g_argv_len + 1 <= g_argv.len) {
                var k = g_argv_len;
                while (k > 0) : (k -= 1) g_argv[k] = g_argv[k - 1];
                g_argv[0] = "node";
                g_argv_len += 1;
            }
            const rc = startNodeGuest();
            if (rc >= 0) return rc;
        } else {
            g_ov = .{};
            g_state = .opening_elf;
            wasm_pal.env.path_open(&g_ov, prog.ptr, @truncate(prog.len), 0);
        }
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
                        const rc = startArm64Guest();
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
                    const rc = startArm64Guest();
                    if (rc >= 0) return rc;
                }
            },
            .running_arm64 => {
                const guest = g_arm64_guest orelse return finishAndExit(126);
                const st = guest.step(64);
                switch (st) {
                    .yielded => {},
                    .suspended => return -1,
                    .exited => return finishAndExit(guest.exit_code),
                    .trapped => return finishAndExit(139),
                }
            },
            .running_node => {
                const guest = g_node_guest orelse return finishAndExit(126);
                const st = guest.step(64);
                switch (st) {
                    .yielded => {},
                    .suspended => return -1,
                    .exited => return finishAndExit(guest.exit_code),
                    .trapped => return finishAndExit(1),
                }
            },
            .exited => return g_exit_code,
            .uninit => return -1,
        }
    }
    return -1;
}
