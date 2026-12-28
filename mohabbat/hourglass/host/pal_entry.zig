//! Freestanding byte-offset-0 entrypoint for the Relocation-Free Hourglass Runtime.
//! Compiled to immutable RX / ROM-safe flat slices for x86_64 and aarch64 with
//! literal zero relocations, zero `.bss`, and zero `.rwinit`.

const builtin = @import("builtin");
const std = @import("std");
const pal_abi = @import("pal_abi");
const hg = @import("hourglass");

comptime {
    hg.memops.register();
}

const EntryKind = enum(u8) {
    none = 0,
    run = 1,
    initialize = 2,
    start = 3,
};

const RootGuest = struct {
    mod: hg.wasm_decoder.WasmModule = .{},
    inst: hg.wasm_translate.WasmInstance = .{},
    env_adapter: hg.wasm_env_adapter.WasmEnvAdapter = .{},
    jit_cache: hg.jit_code_cache.JitCodeCache = undefined,
    fiber: hg.frame.Fiber = .{
        .budget_remaining = std.math.maxInt(i64),
    },
    entry_kind: EntryKind = .none,
    entry_local_idx: u32 = 0,
    started: bool = false,
    exited: bool = false,
};

fn palJitAllocRw(_: ?*anyopaque, size: usize) ?[*]u8 {
    return hg.context.abi().alloc_mem(size, 4096, pal_abi.MEM_CODE_JIT_RW);
}

fn palJitProtectRw(_: ?*anyopaque, ptr: [*]u8, size: usize) bool {
    return hg.context.abi().protect_mem(ptr, size, pal_abi.MEM_CODE_JIT_RW) == 0;
}

fn palJitProtectRx(_: ?*anyopaque, ptr: [*]u8, size: usize) bool {
    return hg.context.abi().protect_mem(ptr, size, pal_abi.MEM_CODE_EXEC_RX) == 0;
}

fn palJitFlushIcache(_: ?*anyopaque, ptr: [*]const u8, size: usize) void {
    hg.context.abi().flush_icache(ptr, size);
}

fn palJitFree(_: ?*anyopaque, ptr: [*]u8, size: usize) void {
    hg.context.abi().free_mem(ptr, size);
}

fn makePalJitBacking() hg.jit_code_cache.ExecBacking {
    var b: hg.jit_code_cache.ExecBacking = undefined;
    b.ctx = null;
    b.alloc_rw_fn = &palJitAllocRw;
    b.protect_rw_fn = &palJitProtectRw;
    b.protect_rx_fn = &palJitProtectRx;
    b.flush_icache_fn = &palJitFlushIcache;
    b.free_fn = &palJitFree;
    return b;
}

fn defaultStub() callconv(.c) void {}

fn panicMsg(msg: []const u8) noreturn {
    hg.context.abi().host_panic(msg.ptr, msg.len);
}

fn palSlabReserve(_: ?*anyopaque, size: usize) ?[*]u8 {
    return hg.context.abi().alloc_mem(size, 65536, pal_abi.MEM_RESERVE_ONLY);
}

fn palSlabCommit(_: ?*anyopaque, ptr: [*]u8, size: usize) bool {
    return hg.context.abi().protect_mem(ptr, size, pal_abi.MEM_READWRITE) == 0;
}

fn palSlabRelease(_: ?*anyopaque, ptr: [*]u8, size: usize) void {
    hg.context.abi().free_mem(ptr, size);
}

fn makePalSlabBacking() hg.linear_slab.SlabBacking {
    var b: hg.linear_slab.SlabBacking = undefined;
    b.ctx = null;
    b.reserve_fn = &palSlabReserve;
    b.commit_fn = &palSlabCommit;
    b.release_fn = &palSlabRelease;
    return b;
}

fn initRuntime(g: *hg.context.RuntimeGlobals) void {
    g.arena = hg.arena.PalArena.init(hg.context.palBackingVtable());
    g.scratch = .{};
    const stub = @intFromPtr(&defaultStub);
    g.helpers.deopt_or_suspend = stub;
    g.helpers.gc_alloc_slow = stub;
    g.helpers.gc_barrier_slow = stub;
    g.helpers.tlb_fill_slow = stub;
    g.helpers.ic_get_prop_slow = stub;
    g.helpers.ic_set_prop_slow = stub;
    g.helpers.ic_call_dyn_slow = stub;
    g.helpers.host_call_bridge = stub;
    g.helpers.safepoint_poll_slow = stub;
    g.helpers.trap_handler = stub;
    g.ctx = .{
        .helpers = &g.helpers,
        .scratch = &g.scratch,
    };
    g.root_guest = null;
    g.tick_count = 0;
    g.initialized = true;
}

fn selectEntry(mod: *const hg.wasm_decoder.WasmModule) struct { kind: EntryKind, local_idx: u32 } {
    if (mod.findExportFunc("run")) |raw_idx| {
        if (raw_idx >= mod.imported_func_count) {
            return .{ .kind = .run, .local_idx = raw_idx - mod.imported_func_count };
        }
    }
    if (mod.findExportFunc("_initialize")) |raw_idx| {
        if (raw_idx >= mod.imported_func_count) {
            return .{ .kind = .initialize, .local_idx = raw_idx - mod.imported_func_count };
        }
    }
    if (mod.findExportFunc("_start")) |raw_idx| {
        if (raw_idx >= mod.imported_func_count) {
            return .{ .kind = .start, .local_idx = raw_idx - mod.imported_func_count };
        }
    }
    return .{ .kind = .none, .local_idx = 0 };
}

fn bootRootGuest(g: *hg.context.RuntimeGlobals) void {
    const a = hg.context.abi();
    const wasm_ptr = a.wasm_bytes orelse panicMsg("hourglass: wasm_bytes is null");
    const wasm_len = a.wasm_len;
    if (wasm_len == 0) panicMsg("hourglass: wasm_len is 0");

    const guest = g.arena.create(RootGuest) orelse panicMsg("hourglass: OOM RootGuest");
    guest.* = .{};

    const dec_err = hg.wasm_decoder.decodeModule(&g.arena, wasm_ptr[0..wasm_len], &guest.mod);
    if (dec_err != .none) panicMsg(dec_err.message());

    const inst_res = hg.wasm_translate.WasmInstance.init(&g.arena, &guest.mod, makePalSlabBacking());
    if (inst_res.isErr()) panicMsg(inst_res.err.message());
    guest.inst = inst_res.ok;

    const slab_ptr: ?*hg.linear_slab.LinearSlab = if (guest.inst.linear_mem != null)
        &guest.inst.linear_mem.?
    else
        null;

    const env_res = hg.wasm_env_adapter.WasmEnvAdapter.bindModule(&g.arena, &guest.mod, a, slab_ptr);
    if (env_res.isErr()) panicMsg(env_res.err.message());
    guest.env_adapter = env_res.ok;
    guest.jit_cache = hg.jit_code_cache.JitCodeCache.init(makePalJitBacking());
    guest.env_adapter.child_mgr.jit_cache = &guest.jit_cache;

    const sel = selectEntry(&guest.mod);
    guest.entry_kind = sel.kind;
    guest.entry_local_idx = sel.local_idx;
    g.root_guest = guest;
}

fn stepRootGuest(g: *hg.context.RuntimeGlobals, guest: *RootGuest) void {
    if (guest.exited or guest.env_adapter.exited) {
        guest.exited = true;
        return;
    }
    if (guest.entry_kind == .none) return;
    if (guest.entry_kind != .run and guest.started) return;
    guest.started = true;

    const entry_fn = guest.inst.ensureTranslated(guest.entry_local_idx) orelse panicMsg("hourglass: failed to translate entry");

    const slab_ptr: ?*hg.linear_slab.LinearSlab = if (guest.inst.linear_mem != null)
        &guest.inst.linear_mem.?
    else
        null;

    var env: hg.dispatch.InterpEnv = .{
        .arena = &g.arena,
        .funcs = guest.inst.func_ptrs,
        .lazy_ctx = &guest.inst,
        .lazy_resolve_fn = &hg.wasm_translate.WasmInstance.lazyResolveCallback,
        .globals = guest.inst.globals,
        .func_table = guest.inst.func_table,
        .linear_mem = slab_ptr,
        .host = guest.env_adapter.hostBridge(),
        .jit_cache = &guest.jit_cache,
        .jit_entries = guest.inst.jit_entries,
        .jit_threshold = 64,
    };

    var iter: u32 = 0;
    while (iter < 1024) : (iter += 1) {
        guest.env_adapter.user_mounts.did_complete = false;
        guest.env_adapter.child_mgr.did_progress = false;
        guest.env_adapter.child_mgr.poll(&g.arena, hg.context.abi());
        guest.fiber.budget_remaining = std.math.maxInt(i64);
        guest.fiber.top_frame = null;
        guest.fiber.call_depth = 0;
        const push_err = guest.fiber.pushFrame(&g.arena, entry_fn, &.{}, 0, false);
        if (push_err != .none) panicMsg(push_err.message());

        const state = hg.dispatch.runFiber(&env, &guest.fiber);
        if (state == .trapped) {
            if (guest.inst.last_translate_err != .none) {
                panicMsg(guest.inst.last_translate_err.message());
            }
            panicMsg(guest.fiber.last_error.message());
        }

        guest.env_adapter.child_mgr.poll(&g.arena, hg.context.abi());

        if (entry_fn.result_type == .i32) {
            const ret_i32: i32 = @bitCast(@as(u32, @truncate(guest.fiber.return_value)));
            if (ret_i32 >= 0) {
                guest.exited = true;
                _ = hg.context.abi().process_exit(ret_i32, null);
                while (true) {}
            }
        }
        if (guest.exited or guest.env_adapter.exited or guest.entry_kind != .run or (!guest.env_adapter.user_mounts.did_complete and !guest.env_adapter.child_mgr.did_progress)) {
            break;
        }
    }
}

export fn hourglass_entry() linksection(".text.hourglass_entry") callconv(pal_abi.pal_cc) void {
    const g = hg.context.globals();
    if (!g.initialized) {
        initRuntime(g);
        bootRootGuest(g);
    }
    g.tick_count += 1;
    if (g.root_guest) |ptr| {
        const guest: *RootGuest = @ptrCast(@alignCast(ptr));
        stepRootGuest(g, guest);
    }
}
