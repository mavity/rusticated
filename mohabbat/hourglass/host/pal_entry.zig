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
    is_srka: bool = false,
    srka_code_ptr: ?[*]u8 = null,
    srka_code_len: usize = 0,
    srka_entry_func_id: u32 = 0,
    mod: hg.wasm_decoder.WasmModule = .{},
    inst: hg.wasm_translate.WasmInstance = .{},
    env_adapter: hg.wasm_env_adapter.WasmEnvAdapter = .{},
    child_abi: pal_abi.PalAbiTable = undefined,
    jit_cache: hg.jit_code_cache.JitCodeCache = undefined,
    fiber: hg.frame.Fiber = .{
        .budget_remaining = std.math.maxInt(i64),
    },
    entry_kind: EntryKind = .none,
    entry_local_idx: u32 = 0,
    started: bool = false,
    exited: bool = false,
    yield_ov: pal_abi.Overlapped = .{},
    yield_armed: bool = false,
};

fn rootGuestPtr() ?*RootGuest {
    const p = hg.context.globals().root_guest orelse return null;
    return @ptrCast(@alignCast(p));
}

fn mountAwarePathOpen(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, len: usize, flags: u32) callconv(pal_abi.pal_cc) void {
    const g = hg.context.globals();
    if (rootGuestPtr()) |rg| {
        const path = path_ptr[0..len];
        if (rg.env_adapter.user_mounts.openBuiltinMohabbat(&g.arena, ov, path)) return;
        if (rg.env_adapter.user_mounts.isSyntheticAncestor(path)) {
            rg.env_adapter.user_mounts.openSyntheticAncestor(&g.arena, ov, path);
            return;
        }
        if (rg.inst.linear_mem != null) {
            if (rg.env_adapter.user_mounts.findForPath(path)) |hit| {
                rg.env_adapter.user_mounts.sendHostRequest(&g.arena, &rg.inst.linear_mem.?, hit.mount, pal_abi.MOUNT_OP_OPEN, 0, 0, 0, flags, 0, hit.rel, ov, null, 0);
                return;
            }
        }
    }
    hg.context.abi().path_open(ov, path_ptr, len, flags);
}

fn mountAwareRead(ov: *pal_abi.Overlapped, h: u64, buf: [*]u8, len: usize) callconv(pal_abi.pal_cc) void {
    const g = hg.context.globals();
    if (rootGuestPtr()) |rg| {
        if (rg.env_adapter.user_mounts.readBuiltinFile(ov, h, false, 0, buf[0..len])) return;
        if (rg.inst.linear_mem != null) {
            if (rg.env_adapter.user_mounts.findOpenHandle(h)) |oh| {
                if (rg.env_adapter.user_mounts.findByHandle(oh.mount_handle)) |m| {
                    rg.env_adapter.user_mounts.sendHostRequest(&g.arena, &rg.inst.linear_mem.?, m, pal_abi.MOUNT_OP_READ, oh.fid, oh.handle, oh.offset, 0, @truncate(len), &.{}, ov, buf, @truncate(len));
                    return;
                }
            }
        }
    }
    hg.context.abi().read(ov, h, buf, len);
}

fn mountAwareDirRead(ov: *pal_abi.Overlapped, h: u64, buf: [*]u8, len: usize) callconv(pal_abi.pal_cc) void {
    const g = hg.context.globals();
    if (rootGuestPtr()) |rg| {
        if (rg.env_adapter.user_mounts.readSyntheticDir(ov, h, buf[0..len])) return;
        if (rg.inst.linear_mem != null) {
            if (rg.env_adapter.user_mounts.findOpenHandle(h)) |oh| {
                if (rg.env_adapter.user_mounts.findByHandle(oh.mount_handle)) |m| {
                    rg.env_adapter.user_mounts.sendHostRequest(&g.arena, &rg.inst.linear_mem.?, m, pal_abi.MOUNT_OP_READDIR, oh.fid, oh.handle, oh.offset, 0, @truncate(len), &.{}, ov, buf, @truncate(len));
                    return;
                }
            }
        }
    }
    hg.context.abi().dir_read(ov, h, buf, len);
}

fn mountAwarePathStat(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, len: usize, flags: u32, out_ptr: [*]u8, out_len: usize) callconv(pal_abi.pal_cc) void {
    const g = hg.context.globals();
    if (rootGuestPtr()) |rg| {
        const path = path_ptr[0..len];
        if (hg.mount_user.UserMountTable.statBuiltinMohabbat(ov, path, out_ptr[0..out_len])) return;
        if (rg.env_adapter.user_mounts.isSyntheticAncestor(path)) {
            hg.mount_user.UserMountTable.statSyntheticAncestor(ov, out_ptr[0..out_len]);
            return;
        }
        if (rg.inst.linear_mem != null) {
            if (rg.env_adapter.user_mounts.findForPath(path)) |hit| {
                rg.env_adapter.user_mounts.sendHostRequest(&g.arena, &rg.inst.linear_mem.?, hit.mount, pal_abi.MOUNT_OP_STAT, 0, 0, 0, flags, @truncate(out_len), hit.rel, ov, out_ptr, @truncate(out_len));
                return;
            }
        }
    }
    hg.context.abi().path_stat(ov, path_ptr, len, flags, out_ptr, out_len);
}

fn mountAwarePathReadlink(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, len: usize, out_ptr: [*]u8, out_len: usize) callconv(pal_abi.pal_cc) void {
    const g = hg.context.globals();
    if (rootGuestPtr()) |rg| {
        if (rg.inst.linear_mem != null) {
            const path = path_ptr[0..len];
            if (rg.env_adapter.user_mounts.findForPath(path)) |hit| {
                rg.env_adapter.user_mounts.sendHostRequest(&g.arena, &rg.inst.linear_mem.?, hit.mount, pal_abi.MOUNT_OP_READLINK, 0, 0, 0, 0, @truncate(out_len), hit.rel, ov, out_ptr, @truncate(out_len));
                return;
            }
        }
    }
    hg.context.abi().path_readlink(ov, path_ptr, len, out_ptr, out_len);
}

fn mountAwareSeek(ov: *pal_abi.Overlapped, h: u64, off: i64, whence: u32) callconv(pal_abi.pal_cc) void {
    if (rootGuestPtr()) |rg| {
        if (rg.env_adapter.user_mounts.findOpenHandle(h)) |oh| {
            const base: i64 = if (whence == 1) @intCast(oh.offset) else 0;
            const next = base + off;
            oh.offset = if (next < 0) 0 else @intCast(next);
            hg.virtual_io.completeOverlapped(ov, 0, 0, oh.offset);
            return;
        }
    }
    hg.context.abi().seek(ov, h, off, whence);
}

fn mountAwareWrite(ov: *pal_abi.Overlapped, h: u64, buf: [*]const u8, len: usize) callconv(pal_abi.pal_cc) void {
    const g = hg.context.globals();
    if (rootGuestPtr()) |rg| {
        if (rg.inst.linear_mem != null) {
            if (rg.env_adapter.user_mounts.findOpenHandle(h)) |oh| {
                if (rg.env_adapter.user_mounts.findByHandle(oh.mount_handle)) |m| {
                    rg.env_adapter.user_mounts.sendHostRequest(&g.arena, &rg.inst.linear_mem.?, m, pal_abi.MOUNT_OP_WRITE, oh.fid, oh.handle, oh.offset, 0, @truncate(len), buf[0..len], ov, null, 0);
                    return;
                }
            }
        }
    }
    hg.context.abi().write(ov, h, buf, len);
}

fn mountAwareHandleTruncate(ov: *pal_abi.Overlapped, h: u64, size: i64) callconv(pal_abi.pal_cc) void {
    const g = hg.context.globals();
    if (rootGuestPtr()) |rg| {
        if (rg.inst.linear_mem != null) {
            if (rg.env_adapter.user_mounts.findOpenHandle(h)) |oh| {
                if (rg.env_adapter.user_mounts.findByHandle(oh.mount_handle)) |m| {
                    rg.env_adapter.user_mounts.sendHostRequest(&g.arena, &rg.inst.linear_mem.?, m, pal_abi.MOUNT_OP_TRUNCATE, oh.fid, oh.handle, if (size < 0) 0 else @intCast(size), 0, 0, &.{}, ov, null, 0);
                    return;
                }
            }
        }
    }
    hg.context.abi().handle_truncate(ov, h, size);
}

fn mountAwarePathMkdir(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, len: usize, mode: u32) callconv(pal_abi.pal_cc) void {
    const g = hg.context.globals();
    if (rootGuestPtr()) |rg| {
        if (rg.inst.linear_mem != null) {
            const path = path_ptr[0..len];
            if (rg.env_adapter.user_mounts.findForPath(path)) |hit| {
                rg.env_adapter.user_mounts.sendHostRequest(&g.arena, &rg.inst.linear_mem.?, hit.mount, pal_abi.MOUNT_OP_MKDIR, 0, 0, 0, mode, 0, hit.rel, ov, null, 0);
                return;
            }
        }
    }
    hg.context.abi().path_mkdir(ov, path_ptr, len, mode);
}

fn mountAwarePathRemove(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, len: usize, flags: u32) callconv(pal_abi.pal_cc) void {
    const g = hg.context.globals();
    if (rootGuestPtr()) |rg| {
        if (rg.inst.linear_mem != null) {
            const path = path_ptr[0..len];
            if (rg.env_adapter.user_mounts.findForPath(path)) |hit| {
                rg.env_adapter.user_mounts.sendHostRequest(&g.arena, &rg.inst.linear_mem.?, hit.mount, pal_abi.MOUNT_OP_REMOVE, 0, 0, 0, flags, 0, hit.rel, ov, null, 0);
                return;
            }
        }
    }
    hg.context.abi().path_remove(ov, path_ptr, len, flags);
}

fn mountAwarePathRename(ov: *pal_abi.Overlapped, old_ptr: [*]const u8, old_len: usize, new_ptr: [*]const u8, new_len: usize) callconv(pal_abi.pal_cc) void {
    if (rootGuestPtr()) |rg| {
        if (rg.env_adapter.user_mounts.findForPath(old_ptr[0..old_len]) != null or
            rg.env_adapter.user_mounts.findForPath(new_ptr[0..new_len]) != null)
        {
            hg.virtual_io.completeOverlapped(ov, pal_abi.ERROR_ROFS, 0, 0);
            return;
        }
    }
    hg.context.abi().path_rename(ov, old_ptr, old_len, new_ptr, new_len);
}

fn mountAwareHandleClose(h: u64) callconv(pal_abi.pal_cc) void {
    const g = hg.context.globals();
    if (rootGuestPtr()) |rg| {
        if (rg.inst.linear_mem != null) {
            if (rg.env_adapter.user_mounts.closeHandle(&g.arena, &rg.inst.linear_mem.?, h)) return;
        }
    }
    hg.context.abi().handle_close(h);
}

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

fn bootSrkaGuest(g: *hg.context.RuntimeGlobals, guest: *RootGuest, payload: []const u8) void {
    const a = hg.context.abi();
    const parsed_res = hg.srk_aot.parseFlatModule(payload);
    if (parsed_res.isErr()) panicMsg(parsed_res.err.message());
    const srka = parsed_res.ok;

    const host_arch: u8 = switch (builtin.cpu.arch) {
        .aarch64 => 0,
        .x86_64 => 1,
        else => panicMsg("hourglass: SRKA unsupported host arch"),
    };
    if (srka.header.arch != host_arch) panicMsg("hourglass: SRKA arch mismatch");
    if (srka.header.entry_func_id >= srka.header.func_count) panicMsg("hourglass: SRKA missing entry");

    // Reserve RW linear memory covering data_slab + 1 MiB linear stack.
    const stack_bytes: usize = 1024 * 1024;
    const min_bytes = std.mem.alignForward(usize, srka.data_slab.len + stack_bytes, hg.linear_slab.WASM_PAGE_SIZE);
    const init_pages: u32 = @intCast(@max(min_bytes / hg.linear_slab.WASM_PAGE_SIZE, 16));
    var slab = hg.linear_slab.LinearSlab.init(makePalSlabBacking(), init_pages, 65536) orelse
        panicMsg("hourglass: SRKA LinearSlab OOM");
    if (srka.data_slab.len > 0) {
        const dst = slab.slice(0, srka.data_slab.len) orelse panicMsg("hourglass: SRKA data_slab OOB");
        @memcpy(dst, srka.data_slab);
    }
    guest.inst.linear_mem = slab;

    // Initialize mutable globals with SP_GLOBAL_ID (0) pointing to top of linear stack.
    const globals = g.arena.allocSlice(u64, 16) orelse panicMsg("hourglass: SRKA globals OOM");
    @memset(globals, 0);
    globals[0] = @as(u64, @intCast(min_bytes & ~@as(usize, 15)));
    guest.inst.globals = globals;

    // Map code strictly W^X: allocate RW, copy machine code, flip RX, flush icache.
    const code_alloc_len = std.mem.alignForward(usize, @max(srka.code.len, 1), 4096);
    const code_ptr = palJitAllocRw(null, code_alloc_len) orelse panicMsg("hourglass: SRKA code alloc OOM");
    if (srka.code.len > 0) {
        @memcpy(code_ptr[0..srka.code.len], srka.code);
    }
    if (!palJitProtectRx(null, code_ptr, code_alloc_len)) panicMsg("hourglass: SRKA RX protect failed");
    palJitFlushIcache(null, code_ptr, code_alloc_len);
    guest.srka_code_ptr = code_ptr;
    guest.srka_code_len = code_alloc_len;

    const jit_entries = g.arena.allocSlice(usize, srka.header.func_count) orelse panicMsg("hourglass: SRKA jit_entries OOM");
    const code_base = @intFromPtr(code_ptr);
    for (0..srka.header.func_count) |i| {
        const rel = srka.fnOffset(@intCast(i));
        if (rel >= srka.code.len) panicMsg("hourglass: SRKA fn_offset OOB");
        jit_entries[i] = code_base + rel;
    }
    guest.inst.jit_entries = jit_entries;

    const ftab = g.arena.allocSlice(u32, srka.header.func_table_len) orelse panicMsg("hourglass: SRKA func_table OOM");
    for (0..srka.header.func_table_len) |i| {
        ftab[i] = srka.funcTableEntry(@intCast(i));
    }
    guest.inst.func_table = ftab;

    const slab_ptr: *hg.linear_slab.LinearSlab = &guest.inst.linear_mem.?;
    const env_res = hg.wasm_env_adapter.WasmEnvAdapter.bindSrkImports(&g.arena, a, slab_ptr);
    if (env_res.isErr()) panicMsg(env_res.err.message());
    guest.env_adapter = env_res.ok;
    guest.child_abi = a.*;
    guest.child_abi.path_open = &mountAwarePathOpen;
    guest.child_abi.read = &mountAwareRead;
    guest.child_abi.dir_read = &mountAwareDirRead;
    guest.child_abi.path_stat = &mountAwarePathStat;
    guest.child_abi.path_readlink = &mountAwarePathReadlink;
    guest.child_abi.seek = &mountAwareSeek;
    guest.child_abi.write = &mountAwareWrite;
    guest.child_abi.handle_truncate = &mountAwareHandleTruncate;
    guest.child_abi.path_mkdir = &mountAwarePathMkdir;
    guest.child_abi.path_remove = &mountAwarePathRemove;
    guest.child_abi.path_rename = &mountAwarePathRename;
    guest.child_abi.handle_close = &mountAwareHandleClose;
    guest.env_adapter.child_abi = &guest.child_abi;
    guest.jit_cache = hg.jit_code_cache.JitCodeCache.init(makePalJitBacking());
    guest.env_adapter.child_mgr.jit_cache = &guest.jit_cache;

    guest.is_srka = true;
    guest.srka_entry_func_id = srka.header.entry_func_id;
    guest.entry_kind = .run;
    g.root_guest = guest;
}

fn bootRootGuest(g: *hg.context.RuntimeGlobals) void {
    const a = hg.context.abi();
    const wasm_ptr = a.wasm_bytes orelse panicMsg("hourglass: wasm_bytes is null");
    const wasm_len = a.wasm_len;
    if (wasm_len == 0) panicMsg("hourglass: wasm_len is 0");

    const guest = g.arena.create(RootGuest) orelse panicMsg("hourglass: OOM RootGuest");
    guest.* = .{};

    if (wasm_len >= 4 and std.mem.eql(u8, wasm_ptr[0..4], "SRKA")) {
        bootSrkaGuest(g, guest, wasm_ptr[0..wasm_len]);
        return;
    }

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
    guest.child_abi = a.*;
    guest.child_abi.path_open = &mountAwarePathOpen;
    guest.child_abi.read = &mountAwareRead;
    guest.child_abi.dir_read = &mountAwareDirRead;
    guest.child_abi.path_stat = &mountAwarePathStat;
    guest.child_abi.path_readlink = &mountAwarePathReadlink;
    guest.child_abi.seek = &mountAwareSeek;
    guest.child_abi.write = &mountAwareWrite;
    guest.child_abi.handle_truncate = &mountAwareHandleTruncate;
    guest.child_abi.path_mkdir = &mountAwarePathMkdir;
    guest.child_abi.path_remove = &mountAwarePathRemove;
    guest.child_abi.path_rename = &mountAwarePathRename;
    guest.child_abi.handle_close = &mountAwareHandleClose;
    guest.env_adapter.child_abi = &guest.child_abi;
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

    if (guest.is_srka) {
        const slab_ptr: ?*hg.linear_slab.LinearSlab = if (guest.inst.linear_mem != null)
            &guest.inst.linear_mem.?
        else
            null;
        var env: hg.despatch.InterpEnv = .{
            .arena = &g.arena,
            .globals = guest.inst.globals,
            .func_table = guest.inst.func_table,
            .linear_mem = slab_ptr,
            .host = guest.env_adapter.hostBridge(),
            .jit_entries = guest.inst.jit_entries,
            .active_fiber = &guest.fiber,
        };
        var vm_ctx: hg.context.VmCtx = undefined;
        hg.despatch.buildVmCtx(&env, &vm_ctx);
        const SrkaEntryFn = *const fn (*hg.context.VmCtx, [*]const u64) callconv(pal_abi.pal_cc) u64;
        const entry_fn: SrkaEntryFn = @ptrFromInt(guest.inst.jit_entries[guest.srka_entry_func_id]);
        var empty_args = [_]u64{0};
        const raw = entry_fn(&vm_ctx, &empty_args);
        if (vm_ctx.trap_code != 0) {
            const trap_err: hg.errors.VmError = std.enums.fromInt(hg.errors.VmError, @as(u16, @truncate(vm_ctx.trap_code))) orelse .unreachable_trap;
            if (trap_err != .suspended) panicMsg(trap_err.message());
            return;
        }
        guest.exited = true;
        const ret_i32: i32 = @bitCast(@as(u32, @truncate(raw)));
        _ = hg.context.abi().process_exit(ret_i32, null);
        while (true) {}
    }

    const entry_fn = guest.inst.ensureTranslated(guest.entry_local_idx) orelse panicMsg("hourglass: failed to translate entry");

    const slab_ptr: ?*hg.linear_slab.LinearSlab = if (guest.inst.linear_mem != null)
        &guest.inst.linear_mem.?
    else
        null;

    var env: hg.despatch.InterpEnv = .{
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
        .jit_threshold = 8,
    };

    if (guest.yield_armed and (@atomicLoad(u32, &guest.yield_ov.flags, .acquire) & pal_abi.FLAG_COMPLETED) != 0) {
        guest.yield_armed = false;
    }

    var iter: u32 = 0;
    while (iter < 4096) : (iter += 1) {
        guest.env_adapter.user_mounts.did_complete = false;
        guest.env_adapter.child_mgr.did_progress = false;
        guest.env_adapter.child_mgr.poll(&g.arena, &guest.child_abi);
        guest.fiber.budget_remaining = std.math.maxInt(i64);
        guest.fiber.top_frame = null;
        guest.fiber.call_depth = 0;
        const push_err = guest.fiber.pushFrame(&g.arena, entry_fn, &.{}, 0, false);
        if (push_err != .none) panicMsg(push_err.message());

        const state = hg.despatch.runFiber(&env, &guest.fiber);
        if (state == .trapped) {
            if (guest.inst.last_translate_err != .none) {
                panicMsg(guest.inst.last_translate_err.message());
            }
            panicMsg(guest.fiber.last_error.message());
        }

        guest.env_adapter.child_mgr.poll(&g.arena, &guest.child_abi);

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
    if (!guest.exited and !guest.env_adapter.exited and guest.entry_kind == .run and !guest.yield_armed) {
        if ((iter == 4096 and (guest.env_adapter.user_mounts.did_complete or guest.env_adapter.child_mgr.did_progress)) or guest.env_adapter.child_mgr.hasRunnableChildren()) {
            guest.yield_ov = .{};
            guest.yield_armed = true;
            hg.context.abi().timer_set(&guest.yield_ov, 1);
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
