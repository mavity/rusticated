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
    opening_bash_script = 7,
    reading_bash_script = 8,
    reading_bash_stdin = 9,
    running_bash = 10,
    exited = 11,
};

var g_state: RunnerState = .uninit;
var g_arena: hg.arena.PalArena = undefined;
var g_arm64_guest: ?*hg.linux_abi.LinuxGuest = null;
var g_node_guest: ?*hg.js_node_host.NodeGuest = null;
var g_bash_rt: ?*hg.bash_runtime.BashRuntime = null;
var g_bash_session: ?*hg.bash_runtime.BashSession = null;
var g_bash_script_buf: hg.arena.PalVec(u8) = .{};
var g_bash_stdin_buf: hg.arena.PalVec(u8) = .{};
var g_bash_stdin_mode: bool = false;
var g_bash_stdin_eof: bool = false;
var g_bash_tty: bool = false;
var g_bash_line_buf: hg.arena.PalVec(u8) = .{};
var g_bash_esc_state: u8 = 0; // 0=normal, 1=ESC, 2=CSI
var g_bash_history: hg.arena.PalVec([]u8) = .{};
var g_bash_hist_idx: usize = 0;

const BrushParseResult = extern struct {
    status: u32,
    out_len: u32,
    out_ptr: ?[*]u8,
};

extern fn brush_parse_script(src_ptr: [*]const u8, src_len: u32, flags: u32) BrushParseResult;
extern fn brush_check_completeness(src_ptr: [*]const u8, src_len: u32, flags: u32) u32;
extern fn brush_free_buf(ptr: [*]u8, len: u32) void;

fn onWasmBashParseScript(
    _: ?*anyopaque,
    arena: *hg.arena.PalArena,
    script: []const u8,
    out_backing: *[]u8,
) ?hg.bash_parser.List {
    if (!build_options.enable_brush_parser) return null;
    const empty_ptr: [*]const u8 = "";
    const res = brush_parse_script(if (script.len > 0) script.ptr else empty_ptr, @truncate(script.len), 0);
    defer if (res.out_ptr) |p| brush_free_buf(p, res.out_len);
    if (res.status == hg.bash_ast_wire.STATUS_EMPTY) {
        out_backing.* = &.{};
        return .{};
    }
    if (res.status != hg.bash_ast_wire.STATUS_COMPLETE) return null;
    const ptr = res.out_ptr orelse return null;
    const copy = arena.allocSlice(u8, res.out_len) orelse return null;
    @memcpy(copy, ptr[0..res.out_len]);
    const lst = hg.bash_ast_wire.decodeBsh1(arena, copy) orelse {
        arena.freeSlice(copy);
        return null;
    };
    out_backing.* = copy;
    return lst;
}

fn checkWasmBashCompleteness(src: []const u8) hg.bash_parser.Completeness {
    if (build_options.enable_brush_parser) {
        const empty_ptr: [*]const u8 = "";
        const st = brush_check_completeness(if (src.len > 0) src.ptr else empty_ptr, @truncate(src.len), 0);
        return switch (st) {
            hg.bash_ast_wire.STATUS_COMPLETE => .complete,
            hg.bash_ast_wire.STATUS_EMPTY => .empty,
            hg.bash_ast_wire.STATUS_INCOMPLETE => .incomplete,
            else => .syntax_error,
        };
    }
    return hg.bash_parser.checkCompleteness(&g_arena, src);
}

fn writeBashPrompt(continuation: bool) void {
    if (!g_bash_tty) return;
    if (continuation) {
        onWasmBashFlush(null, "> ", &.{});
    } else {
        const ps1 = if (g_bash_rt) |rt| (rt.env.getVar("PS1") orelse "$ ") else "$ ";
        onWasmBashFlush(null, ps1, &.{});
    }
}

fn pushBashHistory(line: []const u8) void {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return;
    if (g_bash_history.items.len > 0) {
        const last = g_bash_history.items[g_bash_history.items.len - 1];
        if (std.mem.eql(u8, last, trimmed)) {
            g_bash_hist_idx = g_bash_history.items.len;
            return;
        }
    }
    const dup = g_arena.allocSlice(u8, trimmed.len) orelse return;
    @memcpy(dup, trimmed);
    if (!g_bash_history.append(&g_arena, dup)) {
        g_arena.freeSlice(dup);
        return;
    }
    g_bash_hist_idx = g_bash_history.items.len;
}

fn redrawBashTtyLine(continuation: bool) void {
    onWasmBashFlush(null, "\r", &.{});
    writeBashPrompt(continuation);
    if (g_bash_line_buf.items.len > 0) {
        onWasmBashFlush(null, g_bash_line_buf.items, &.{});
    }
    onWasmBashFlush(null, "\x1b[K", &.{});
}

const WasmVfsKind = enum(u8) { none = 0, read_open, read_chunk, write_open, write_chunk, stat_op };
const WasmBashVfs = struct {
    kind: WasmVfsKind = .none,
    ov: pal_abi.Overlapped = .{},
    file_h: u64 = 0,
    data_buf: hg.arena.PalVec(u8) = .{},
    write_off: usize = 0,
    chunk: [4096]u8 = undefined,
    stat_out: pal_abi.AbiStat = .{},

    fn reset(self: *WasmBashVfs) void {
        self.kind = .none;
        self.ov = .{};
        self.file_h = 0;
        self.data_buf.items.len = 0;
        self.write_off = 0;
        self.stat_out = .{};
    }

    fn pump(
        self: *WasmBashVfs,
        sync_read_out: ?*hg.arena.PalVec(u8),
        ok_out: ?*bool,
        stat_out: ?*hg.bash_runtime.StatFileResult,
    ) bool {
        while (self.kind != .none) {
            if ((@atomicLoad(u32, &self.ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return false;
            switch (self.kind) {
                .none => return true,
                .read_open => {
                    if (self.ov.@"error" != 0) {
                        self.reset();
                        if (ok_out) |p| p.* = false else if (g_bash_session) |s| s.resumeVfsRead(false, &.{});
                        return true;
                    }
                    self.file_h = self.ov.result_ext;
                    self.ov = .{};
                    self.kind = .read_chunk;
                    wasm_pal.env.read(&self.ov, self.file_h, &self.chunk, self.chunk.len);
                },
                .read_chunk => {
                    if (self.ov.@"error" != 0) {
                        if (self.file_h != 0) wasm_pal.env.handle_close(self.file_h);
                        self.reset();
                        if (ok_out) |p| p.* = false else if (g_bash_session) |s| s.resumeVfsRead(false, &.{});
                        return true;
                    }
                    const n: usize = @intCast(@min(self.ov.result_ext, self.chunk.len));
                    if (n == 0) {
                        if (self.file_h != 0) wasm_pal.env.handle_close(self.file_h);
                        if (sync_read_out) |dst| {
                            if (self.data_buf.items.len > 0) _ = dst.appendSlice(&g_arena, self.data_buf.items);
                            if (ok_out) |p| p.* = true;
                        } else if (g_bash_session) |s| {
                            s.resumeVfsRead(true, self.data_buf.items);
                        }
                        self.reset();
                        return true;
                    }
                    _ = self.data_buf.appendSlice(&g_arena, self.chunk[0..n]);
                    self.ov = .{};
                    wasm_pal.env.read(&self.ov, self.file_h, &self.chunk, self.chunk.len);
                },
                .write_open => {
                    if (self.ov.@"error" != 0) {
                        self.reset();
                        if (ok_out) |p| p.* = false else if (g_bash_session) |s| s.resumeVfsWrite(false);
                        return true;
                    }
                    self.file_h = self.ov.result_ext;
                    if (self.data_buf.items.len == 0) {
                        wasm_pal.env.handle_close(self.file_h);
                        self.reset();
                        if (ok_out) |p| p.* = true else if (g_bash_session) |s| s.resumeVfsWrite(true);
                        return true;
                    }
                    self.ov = .{};
                    self.kind = .write_chunk;
                    wasm_pal.env.write(&self.ov, self.file_h, self.data_buf.items.ptr, @truncate(self.data_buf.items.len));
                },
                .write_chunk => {
                    if (self.ov.@"error" != 0) {
                        wasm_pal.env.handle_close(self.file_h);
                        self.reset();
                        if (ok_out) |p| p.* = false else if (g_bash_session) |s| s.resumeVfsWrite(false);
                        return true;
                    }
                    const n: usize = @intCast(self.ov.result_ext);
                    self.write_off += n;
                    if (n > 0 and self.write_off < self.data_buf.items.len) {
                        const rem = self.data_buf.items[self.write_off..];
                        self.ov = .{};
                        wasm_pal.env.write(&self.ov, self.file_h, rem.ptr, @truncate(rem.len));
                    } else {
                        wasm_pal.env.handle_close(self.file_h);
                        self.reset();
                        if (ok_out) |p| p.* = true else if (g_bash_session) |s| s.resumeVfsWrite(true);
                        return true;
                    }
                },
                .stat_op => {
                    var res: hg.bash_runtime.StatFileResult = .{};
                    if (self.ov.@"error" == 0) {
                        res = .{
                            .exists = true,
                            .is_dir = (self.stat_out.kind == pal_abi.STAT_KIND_DIR),
                            .size = self.stat_out.size,
                        };
                    }
                    self.reset();
                    if (stat_out) |p| p.* = res else if (g_bash_session) |s| s.resumeVfsStat(res);
                    return true;
                },
            }
        }
        return true;
    }
};

const WasmExtState = enum(u8) { none = 0, spawning, running };
const WasmBashExt = struct {
    state: WasmExtState = .none,
    spawn_ov: pal_abi.ProcessSpawnOverlapped = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped),
    cfg_buf: hg.arena.PalVec(u8) = .{},
    stdin_buf: hg.arena.PalVec(u8) = .{},
    child_h: u64 = 0,
    in_h: u64 = 0,
    out_h: u64 = 0,
    err_h: u64 = 0,
    in_ov: pal_abi.Overlapped = .{},
    out_ov: pal_abi.Overlapped = .{},
    err_ov: pal_abi.Overlapped = .{},
    wait_ov: pal_abi.Overlapped = .{},
    out_buf: [4096]u8 = undefined,
    err_buf: [4096]u8 = undefined,
    in_off: usize = 0,
    in_pending: bool = false,
    out_pending: bool = false,
    err_pending: bool = false,
    wait_pending: bool = false,
    out_done: bool = false,
    err_done: bool = false,
    wait_done: bool = false,
    exit_code: i32 = 0,

    fn reset(self: *WasmBashExt) void {
        self.state = .none;
        self.spawn_ov = std.mem.zeroes(pal_abi.ProcessSpawnOverlapped);
        self.cfg_buf.items.len = 0;
        self.stdin_buf.items.len = 0;
        self.child_h = 0;
        self.in_h = 0;
        self.out_h = 0;
        self.err_h = 0;
        self.in_ov = .{};
        self.in_off = 0;
        self.in_pending = false;
        self.out_pending = false;
        self.err_pending = false;
        self.wait_pending = false;
        self.out_done = false;
        self.err_done = false;
        self.wait_done = false;
        self.exit_code = 0;
    }

    fn step(self: *WasmBashExt) bool {
        if (self.state == .none) return false;
        if (self.state == .spawning) {
            if ((@atomicLoad(u32, &self.spawn_ov.header.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return false;
            if (self.spawn_ov.header.@"error" != 0) {
                self.reset();
                if (g_bash_session) |s| s.resumeExternal(127);
                return true;
            }
            self.child_h = self.spawn_ov.child_handle;
            self.in_h = self.spawn_ov.in_handle;
            self.out_h = self.spawn_ov.out_handle;
            self.err_h = self.spawn_ov.err_handle;
            if (self.in_h != 0) {
                if (self.stdin_buf.items.len > 0) {
                    self.in_off = 0;
                    self.in_ov = .{};
                    wasm_pal.env.write(&self.in_ov, self.in_h, self.stdin_buf.items.ptr, @truncate(self.stdin_buf.items.len));
                    self.in_pending = true;
                } else {
                    wasm_pal.env.handle_close(self.in_h);
                    self.in_h = 0;
                }
            }
            if (self.out_h != 0) {
                self.out_ov = .{};
                wasm_pal.env.read(&self.out_ov, self.out_h, &self.out_buf, self.out_buf.len);
                self.out_pending = true;
            } else self.out_done = true;
            if (self.err_h != 0) {
                self.err_ov = .{};
                wasm_pal.env.read(&self.err_ov, self.err_h, &self.err_buf, self.err_buf.len);
                self.err_pending = true;
            } else self.err_done = true;
            if (self.child_h != 0) {
                self.wait_ov = .{};
                wasm_pal.env.process_wait(&self.wait_ov, self.child_h);
                self.wait_pending = true;
            } else self.wait_done = true;
            self.state = .running;
            return true;
        }
        var progressed = false;
        if (self.in_pending and (@atomicLoad(u32, &self.in_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
            self.in_pending = false;
            progressed = true;
            const n: usize = @intCast(self.in_ov.result_ext);
            if (self.in_ov.@"error" == 0 and n > 0 and self.in_off + n < self.stdin_buf.items.len) {
                self.in_off += n;
                const rem = self.stdin_buf.items[self.in_off..];
                self.in_ov = .{};
                wasm_pal.env.write(&self.in_ov, self.in_h, rem.ptr, @truncate(rem.len));
                self.in_pending = true;
            } else {
                if (self.in_h != 0) {
                    wasm_pal.env.handle_close(self.in_h);
                    self.in_h = 0;
                }
            }
        }
        if (self.out_pending and (@atomicLoad(u32, &self.out_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
            self.out_pending = false;
            progressed = true;
            const n: usize = @intCast(@min(self.out_ov.result_ext, self.out_buf.len));
            if (self.out_ov.@"error" != 0 or n == 0) {
                wasm_pal.env.handle_close(self.out_h);
                self.out_h = 0;
                self.out_done = true;
            } else {
                if (g_bash_session) |s| s.appendCapturedOutput(self.out_buf[0..n], &.{});
                self.out_ov = .{};
                wasm_pal.env.read(&self.out_ov, self.out_h, &self.out_buf, self.out_buf.len);
                self.out_pending = true;
            }
        }
        if (self.err_pending and (@atomicLoad(u32, &self.err_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
            self.err_pending = false;
            progressed = true;
            const n: usize = @intCast(@min(self.err_ov.result_ext, self.err_buf.len));
            if (self.err_ov.@"error" != 0 or n == 0) {
                wasm_pal.env.handle_close(self.err_h);
                self.err_h = 0;
                self.err_done = true;
            } else {
                if (g_bash_session) |s| s.appendCapturedOutput(&.{}, self.err_buf[0..n]);
                self.err_ov = .{};
                wasm_pal.env.read(&self.err_ov, self.err_h, &self.err_buf, self.err_buf.len);
                self.err_pending = true;
            }
        }
        if (self.wait_pending and (@atomicLoad(u32, &self.wait_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
            self.wait_pending = false;
            progressed = true;
            const raw = self.wait_ov.result_ext;
            const high: i32 = @bitCast(@as(u32, @truncate(raw >> 32)));
            const low: i32 = @bitCast(@as(u32, @truncate(raw & 0xFFFF_FFFF)));
            self.exit_code = if (high != 0 or low == 0) high else low;
            self.wait_done = true;
        }
        if (self.out_done and self.err_done and self.wait_done and !self.in_pending) {
            if (self.in_h != 0) wasm_pal.env.handle_close(self.in_h);
            if (self.child_h != 0) wasm_pal.env.handle_close(self.child_h);
            const ec = self.exit_code;
            self.reset();
            if (g_bash_session) |s| s.resumeExternal(ec);
            return true;
        }
        return progressed;
    }
};

var g_bash_vfs: WasmBashVfs = .{};
var g_bash_ext: WasmBashExt = .{};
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

fn isShellCommandName(prog: []const u8) bool {
    const b = pathBasename(prog);
    return std.mem.eql(u8, b, "sh") or std.mem.eql(u8, b, "bash");
}

fn onWasmBashFlush(_: ?*anyopaque, out_bytes: []const u8, err_bytes: []const u8) void {
    if (out_bytes.len > 0) {
        var ov: pal_abi.Overlapped = .{};
        wasm_pal.env.write(&ov, 1, out_bytes.ptr, @truncate(out_bytes.len));
    }
    if (err_bytes.len > 0) {
        var ov: pal_abi.Overlapped = .{};
        wasm_pal.env.write(&ov, 2, err_bytes.ptr, @truncate(err_bytes.len));
    }
}

fn onWasmBashStartRead(_: ?*anyopaque, path: []const u8, out_buf: *hg.arena.PalVec(u8), ok_out: *bool) hg.bash_runtime.AsyncOpResult {
    g_bash_vfs.reset();
    if (std.mem.eql(u8, path, "/dev/stdin")) {
        g_bash_vfs.file_h = 0;
        g_bash_vfs.kind = .read_chunk;
        wasm_pal.env.read(&g_bash_vfs.ov, 0, &g_bash_vfs.chunk, g_bash_vfs.chunk.len);
        return if (g_bash_vfs.pump(out_buf, ok_out, null)) .completed else .pending;
    }
    g_bash_vfs.kind = .read_open;
    wasm_pal.env.path_open(&g_bash_vfs.ov, path.ptr, @truncate(path.len), 0);
    return if (g_bash_vfs.pump(out_buf, ok_out, null)) .completed else .pending;
}

fn onWasmBashStartWrite(_: ?*anyopaque, path: []const u8, data: []const u8, append: bool, ok_out: *bool) hg.bash_runtime.AsyncOpResult {
    g_bash_vfs.reset();
    if (data.len > 0) _ = g_bash_vfs.data_buf.appendSlice(&g_arena, data);
    const flags: u32 = 1 | pal_abi.OPEN_FLAG_CREATE | (if (append) pal_abi.OPEN_FLAG_APPEND else pal_abi.OPEN_FLAG_TRUNC);
    g_bash_vfs.kind = .write_open;
    wasm_pal.env.path_open(&g_bash_vfs.ov, path.ptr, @truncate(path.len), flags);
    return if (g_bash_vfs.pump(null, ok_out, null)) .completed else .pending;
}

fn onWasmBashStartStat(_: ?*anyopaque, path: []const u8, out_stat: *hg.bash_runtime.StatFileResult) hg.bash_runtime.AsyncOpResult {
    g_bash_vfs.reset();
    g_bash_vfs.kind = .stat_op;
    wasm_pal.env.path_stat(&g_bash_vfs.ov, path.ptr, @truncate(path.len), 0, @ptrCast(&g_bash_vfs.stat_out), @sizeOf(pal_abi.AbiStat));
    var dummy: bool = false;
    return if (g_bash_vfs.pump(null, &dummy, out_stat)) .completed else .pending;
}

fn onWasmBashStartExec(_: ?*anyopaque, argv: []const []const u8, stdin_bytes: []const u8) bool {
    if (argv.len == 0) return false;
    g_bash_ext.reset();
    // Serialize PAL ProcessSpawn config: program\0 + args\0...\0 + env\0...\0 + cwd\0 + pipe\0pipe\0pipe\0
    _ = g_bash_ext.cfg_buf.appendSlice(&g_arena, argv[0]);
    _ = g_bash_ext.cfg_buf.append(&g_arena, 0);
    for (argv[1..]) |a| {
        _ = g_bash_ext.cfg_buf.appendSlice(&g_arena, a);
        _ = g_bash_ext.cfg_buf.append(&g_arena, 0);
    }
    _ = g_bash_ext.cfg_buf.append(&g_arena, 0); // end args
    if (g_bash_rt) |rt| {
        for (rt.env.vars.items) |v| {
            if (!v.exported) continue;
            _ = g_bash_ext.cfg_buf.appendSlice(&g_arena, v.name);
            _ = g_bash_ext.cfg_buf.append(&g_arena, '=');
            _ = g_bash_ext.cfg_buf.appendSlice(&g_arena, v.val);
            _ = g_bash_ext.cfg_buf.append(&g_arena, 0);
        }
    }
    _ = g_bash_ext.cfg_buf.append(&g_arena, 0); // end env
    if (g_bash_rt) |rt| {
        if (rt.env.cwd.len > 0) {
            _ = g_bash_ext.cfg_buf.appendSlice(&g_arena, rt.env.cwd);
        }
    }
    _ = g_bash_ext.cfg_buf.append(&g_arena, 0); // cwd
    _ = g_bash_ext.cfg_buf.append(&g_arena, 0); // end cwd section
    _ = g_bash_ext.cfg_buf.appendSlice(&g_arena, "pipe\x00pipe\x00pipe\x00");
    if (stdin_bytes.len > 0) _ = g_bash_ext.stdin_buf.appendSlice(&g_arena, stdin_bytes);
    g_bash_ext.state = .spawning;
    wasm_pal.env.process_spawn(&g_bash_ext.spawn_ov.header, g_bash_ext.cfg_buf.items.ptr, @truncate(g_bash_ext.cfg_buf.items.len));
    return true;
}

fn startBashGuest() i32 {
    var cwd_buf: [1024]u8 = undefined;
    const cwd_raw = wasm_pal.env.get_cwd(&cwd_buf, cwd_buf.len);
    const cwd_n: usize = @intCast(@as(u64, @bitCast(cwd_raw)) & 0xFFFF_FFFF);
    const init_cwd: []const u8 = if (cwd_n > 0) cwd_buf[0..@min(cwd_n, cwd_buf.len)] else "/";
    const rt_ptr = g_arena.create(hg.bash_runtime.BashRuntime) orelse return finishAndExit(126);
    rt_ptr.* = hg.bash_runtime.BashRuntime.init(&g_arena, init_cwd) orelse return finishAndExit(126);
    for (g_envp[0..g_envp_len]) |ev| {
        if (std.mem.indexOfScalar(u8, ev, '=')) |eq| {
            _ = rt_ptr.env.setVar(&g_arena, ev[0..eq], ev[eq + 1 ..], true);
        }
    }
    var arg_i: usize = 1;
    var has_c = false;
    var force_stdin = false;
    while (arg_i < g_argv_len) : (arg_i += 1) {
        const a = g_argv[arg_i];
        if (std.mem.eql(u8, a, "--")) {
            arg_i += 1;
            break;
        }
        if (a.len >= 2 and a[0] == '-' and a[1] != '-') {
            for (a[1..]) |fl| {
                if (fl == 'c') has_c = true;
                if (fl == 'e') rt_ptr.env.errexit = true;
                if (fl == 'u') rt_ptr.env.nounset = true;
                if (fl == 's') force_stdin = true;
            }
            if (has_c) {
                arg_i += 1;
                break;
            }
        } else {
            break;
        }
    }
    const sess_ptr = g_arena.create(hg.bash_runtime.BashSession) orelse return finishAndExit(126);
    sess_ptr.* = hg.bash_runtime.BashSession.init(&g_arena, rt_ptr, .{
        .ctx = null,
        .start_exec_fn = onWasmBashStartExec,
        .start_read_fn = onWasmBashStartRead,
        .start_write_fn = onWasmBashStartWrite,
        .start_stat_fn = onWasmBashStartStat,
        .flush_output_fn = onWasmBashFlush,
        .parse_script_fn = if (build_options.enable_brush_parser) onWasmBashParseScript else null,
    });
    g_bash_rt = rt_ptr;
    g_bash_session = sess_ptr;
    if (has_c and arg_i < g_argv_len) {
        if (arg_i + 1 < g_argv_len) {
            if (hg.bash_env.ShellEnv.dupBytes(&g_arena, g_argv[arg_i + 1])) |dup0| {
                g_arena.freeSlice(rt_ptr.env.arg0);
                rt_ptr.env.arg0 = dup0;
            }
        }
        if (arg_i + 2 < g_argv_len) {
            _ = rt_ptr.env.setPosArgs(&g_arena, g_argv[arg_i + 2 .. g_argv_len]);
        }
        if (!sess_ptr.beginScript(g_argv[arg_i])) {
            onWasmBashFlush(null, &.{}, "sh: syntax error\n");
            return finishAndExit(2);
        }
        g_state = .running_bash;
        return -1;
    }
    if (!force_stdin and arg_i < g_argv_len) {
        const script_path = g_argv[arg_i];
        if (hg.bash_env.ShellEnv.dupBytes(&g_arena, script_path)) |dup0| {
            g_arena.freeSlice(rt_ptr.env.arg0);
            rt_ptr.env.arg0 = dup0;
        }
        if (arg_i + 1 < g_argv_len) {
            _ = rt_ptr.env.setPosArgs(&g_arena, g_argv[arg_i + 1 .. g_argv_len]);
        }
        g_bash_script_buf.items.len = 0;
        g_ov = .{};
        g_state = .opening_bash_script;
        wasm_pal.env.path_open(&g_ov, script_path.ptr, @truncate(script_path.len), 0);
        return -1;
    }
    if (arg_i < g_argv_len) {
        _ = rt_ptr.env.setPosArgs(&g_arena, g_argv[arg_i..g_argv_len]);
    }
    g_bash_stdin_mode = true;
    g_bash_stdin_eof = false;
    g_bash_tty = (wasm_pal.env.fd_isatty(0) != 0);
    g_bash_stdin_buf.items.len = 0;
    g_bash_line_buf.items.len = 0;
    g_bash_esc_state = 0;
    if (g_bash_tty) writeBashPrompt(false);
    g_ov = .{};
    g_state = .reading_bash_stdin;
    wasm_pal.env.read(&g_ov, 0, &g_chunk, g_chunk.len);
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

        // Dynamically size args and env buffers (low 32 bits = byte length; high 32 bits = count).
        const need_a_raw = wasm_pal.env.get_args(null, 0);
        const need_a: usize = @intCast(@as(u64, @bitCast(need_a_raw)) & 0xFFFF_FFFF);
        const cap_a: usize = if (need_a > 0) need_a + 16 else 8192;
        g_args_buf = g_arena.allocSlice(u8, cap_a) orelse return finishAndExit(126);
        const an_raw = wasm_pal.env.get_args(g_args_buf.ptr, @truncate(g_args_buf.len));
        const an: usize = @intCast(@as(u64, @bitCast(an_raw)) & 0xFFFF_FFFF);
        const args_len: usize = @min(an, g_args_buf.len);

        const need_e_raw = wasm_pal.env.get_env(null, 0);
        const need_e: usize = @intCast(@as(u64, @bitCast(need_e_raw)) & 0xFFFF_FFFF);
        const cap_e: usize = if (need_e > 0) need_e + 16 else 8192;
        g_env_buf = g_arena.allocSlice(u8, cap_e) orelse return finishAndExit(126);
        const en_raw = wasm_pal.env.get_env(g_env_buf.ptr, @truncate(g_env_buf.len));
        const en: usize = @intCast(@as(u64, @bitCast(en_raw)) & 0xFFFF_FFFF);
        const env_len: usize = @min(en, g_env_buf.len);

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
        if (isShellCommandName(prog)) {
            const rc = startBashGuest();
            if (rc >= 0) return rc;
        } else if (isNodeCommandName(prog)) {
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
            .opening_bash_script => {
                if ((@atomicLoad(u32, &g_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return -1;
                if (g_ov.@"error" != 0) {
                    onWasmBashFlush(null, &.{}, "sh: cannot open script\n");
                    return finishAndExit(127);
                }
                g_file_h = g_ov.result_ext;
                g_ov = .{};
                g_state = .reading_bash_script;
                wasm_pal.env.read(&g_ov, g_file_h, &g_chunk, g_chunk.len);
            },
            .reading_bash_script => {
                if ((@atomicLoad(u32, &g_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return -1;
                if (g_ov.@"error" != 0) {
                    wasm_pal.env.handle_close(g_file_h);
                    return finishAndExit(126);
                }
                const n: usize = @intCast(@min(g_ov.result_ext, g_chunk.len));
                if (n > 0) {
                    _ = g_bash_script_buf.appendSlice(&g_arena, g_chunk[0..n]);
                    g_ov = .{};
                    wasm_pal.env.read(&g_ov, g_file_h, &g_chunk, g_chunk.len);
                } else {
                    wasm_pal.env.handle_close(g_file_h);
                    const sess = g_bash_session orelse return finishAndExit(126);
                    if (!sess.beginScript(g_bash_script_buf.items)) {
                        onWasmBashFlush(null, &.{}, "sh: syntax error\n");
                        return finishAndExit(2);
                    }
                    g_state = .running_bash;
                }
            },
            .reading_bash_stdin => {
                if ((@atomicLoad(u32, &g_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) == 0) return -1;
                const sess = g_bash_session orelse return finishAndExit(126);
                const n: usize = if (g_ov.@"error" == 0) @intCast(@min(g_ov.result_ext, g_chunk.len)) else 0;
                if (n == 0) {
                    g_bash_stdin_eof = true;
                    if (g_bash_line_buf.items.len > 0) {
                        _ = g_bash_stdin_buf.appendSlice(&g_arena, g_bash_line_buf.items);
                        g_bash_line_buf.items.len = 0;
                    }
                    const trimmed = std.mem.trim(u8, g_bash_stdin_buf.items, " \t\r\n");
                    if (trimmed.len == 0) {
                        return finishAndExit(sess.last_exit_code);
                    }
                    g_bash_script_buf.items.len = 0;
                    _ = g_bash_script_buf.appendSlice(&g_arena, g_bash_stdin_buf.items);
                    g_bash_stdin_buf.items.len = 0;
                    if (!sess.beginScript(g_bash_script_buf.items)) {
                        onWasmBashFlush(null, &.{}, "sh: syntax error\n");
                        return finishAndExit(2);
                    }
                    g_state = .running_bash;
                } else {
                    if (g_bash_tty) {
                        const is_cont = g_bash_stdin_buf.items.len > 0;
                        var submitted_line = false;
                        for (g_chunk[0..n]) |ch| {
                            if (g_bash_esc_state == 1) {
                                g_bash_esc_state = if (ch == '[') 2 else 0;
                                continue;
                            } else if (g_bash_esc_state == 2) {
                                g_bash_esc_state = 0;
                                if (ch == 'A' and g_bash_history.items.len > 0 and g_bash_hist_idx > 0) {
                                    g_bash_hist_idx -= 1;
                                    g_bash_line_buf.items.len = 0;
                                    _ = g_bash_line_buf.appendSlice(&g_arena, g_bash_history.items[g_bash_hist_idx]);
                                    redrawBashTtyLine(is_cont);
                                } else if (ch == 'B' and g_bash_hist_idx < g_bash_history.items.len) {
                                    g_bash_hist_idx += 1;
                                    g_bash_line_buf.items.len = 0;
                                    if (g_bash_hist_idx < g_bash_history.items.len) {
                                        _ = g_bash_line_buf.appendSlice(&g_arena, g_bash_history.items[g_bash_hist_idx]);
                                    }
                                    redrawBashTtyLine(is_cont);
                                }
                                continue;
                            }
                            if (ch == 0x1b) {
                                g_bash_esc_state = 1;
                            } else if (ch == 0x03) { // Ctrl-C
                                onWasmBashFlush(null, "^C\r\n", &.{});
                                g_bash_line_buf.items.len = 0;
                                g_bash_stdin_buf.items.len = 0;
                                writeBashPrompt(false);
                            } else if (ch == 0x04 and g_bash_line_buf.items.len == 0 and g_bash_stdin_buf.items.len == 0) { // Ctrl-D
                                onWasmBashFlush(null, "\r\n", &.{});
                                return finishAndExit(sess.last_exit_code);
                            } else if (ch == 0x7f or ch == 0x08) { // Backspace
                                if (g_bash_line_buf.items.len > 0) {
                                    g_bash_line_buf.items.len -= 1;
                                    onWasmBashFlush(null, "\x08 \x08", &.{});
                                }
                            } else if (ch == '\r' or ch == '\n') {
                                onWasmBashFlush(null, "\r\n", &.{});
                                pushBashHistory(g_bash_line_buf.items);
                                _ = g_bash_stdin_buf.appendSlice(&g_arena, g_bash_line_buf.items);
                                _ = g_bash_stdin_buf.append(&g_arena, '\n');
                                g_bash_line_buf.items.len = 0;
                                submitted_line = true;
                            } else if (ch >= 0x20 and ch < 0x7f) {
                                _ = g_bash_line_buf.append(&g_arena, ch);
                                const one = [_]u8{ch};
                                onWasmBashFlush(null, &one, &.{});
                            }
                        }
                        if (!submitted_line) {
                            g_ov = .{};
                            wasm_pal.env.read(&g_ov, 0, &g_chunk, g_chunk.len);
                            continue;
                        }
                    } else {
                        _ = g_bash_stdin_buf.appendSlice(&g_arena, g_chunk[0..n]);
                    }
                    if (std.mem.lastIndexOfScalar(u8, g_bash_stdin_buf.items, '\n')) |nl| {
                        const ready = g_bash_stdin_buf.items[0 .. nl + 1];
                        const comp = checkWasmBashCompleteness(ready);
                        switch (comp) {
                            .empty => {
                                const rem_len = g_bash_stdin_buf.items.len - (nl + 1);
                                if (rem_len > 0) std.mem.copyForwards(u8, g_bash_stdin_buf.items[0..rem_len], g_bash_stdin_buf.items[nl + 1 ..]);
                                g_bash_stdin_buf.items.len = rem_len;
                                writeBashPrompt(false);
                                g_ov = .{};
                                wasm_pal.env.read(&g_ov, 0, &g_chunk, g_chunk.len);
                            },
                            .incomplete => {
                                writeBashPrompt(true);
                                g_ov = .{};
                                wasm_pal.env.read(&g_ov, 0, &g_chunk, g_chunk.len);
                            },
                            .syntax_error => {
                                onWasmBashFlush(null, &.{}, "sh: syntax error\n");
                                if (g_bash_rt) |rt| rt.env.last_status = 2;
                                sess.last_exit_code = 2;
                                const rem_len = g_bash_stdin_buf.items.len - (nl + 1);
                                if (rem_len > 0) std.mem.copyForwards(u8, g_bash_stdin_buf.items[0..rem_len], g_bash_stdin_buf.items[nl + 1 ..]);
                                g_bash_stdin_buf.items.len = rem_len;
                                writeBashPrompt(false);
                                g_ov = .{};
                                wasm_pal.env.read(&g_ov, 0, &g_chunk, g_chunk.len);
                            },
                            .complete => {
                                g_bash_script_buf.items.len = 0;
                                _ = g_bash_script_buf.appendSlice(&g_arena, ready);
                                const rem_len = g_bash_stdin_buf.items.len - (nl + 1);
                                if (rem_len > 0) std.mem.copyForwards(u8, g_bash_stdin_buf.items[0..rem_len], g_bash_stdin_buf.items[nl + 1 ..]);
                                g_bash_stdin_buf.items.len = rem_len;
                                if (sess.beginScript(g_bash_script_buf.items)) {
                                    g_state = .running_bash;
                                } else {
                                    onWasmBashFlush(null, &.{}, "sh: syntax error\n");
                                    if (g_bash_rt) |rt| rt.env.last_status = 2;
                                    sess.last_exit_code = 2;
                                    writeBashPrompt(false);
                                    g_ov = .{};
                                    wasm_pal.env.read(&g_ov, 0, &g_chunk, g_chunk.len);
                                }
                            },
                        }
                    } else {
                        g_ov = .{};
                        wasm_pal.env.read(&g_ov, 0, &g_chunk, g_chunk.len);
                    }
                }
            },
            .running_bash => {
                const sess = g_bash_session orelse return finishAndExit(126);
                if (g_bash_ext.state != .none) {
                    if (!g_bash_ext.step()) return -1;
                    continue;
                }
                if (g_bash_vfs.kind != .none) {
                    if (!g_bash_vfs.pump(null, null, null)) return -1;
                    continue;
                }
                const st = sess.step(64);
                switch (st) {
                    .has_runnable => {},
                    .quiescent_parked => {
                        if (g_bash_ext.state != .none or g_bash_vfs.kind != .none) continue;
                        return -1;
                    },
                    .all_done => {
                        if (g_bash_stdin_mode and !g_bash_stdin_eof and !(g_bash_rt != null and g_bash_rt.?.env.exited)) {
                            writeBashPrompt(false);
                            g_ov = .{};
                            g_state = .reading_bash_stdin;
                            wasm_pal.env.read(&g_ov, 0, &g_chunk, g_chunk.len);
                        } else {
                            return finishAndExit(sess.last_exit_code);
                        }
                    },
                    .trapped => return finishAndExit(1),
                }
            },
            .exited => return g_exit_code,
            .uninit => return -1,
        }
    }
    return -1;
}
