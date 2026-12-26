const builtin = @import("builtin");
const std = @import("std");
const pal_abi = @import("pal_abi");
const win = @import("win_ffi.zig");
const mem = @import("mem.zig");
const env_time = @import("env_time.zig");
const fs_ops = @import("fs_ops.zig");
const net_ops = @import("net_ops.zig");
const proc_tty = @import("proc_tty.zig");
const worker_pool = @import("worker_pool.zig");

const PalState = mem.PalState;

var test_state: ?*PalState = null;

inline fn sliceOrigin() [*]u8 {
    const addr = switch (builtin.cpu.arch) {
        .x86_64 => asm ("lea windows_platform_entry(%rip), %[ret]"
            : [ret] "=r" (-> usize),
        ),
        .aarch64 => asm ("adr %[ret], windows_platform_entry"
            : [ret] "=r" (-> usize),
        ),
        else => @compileError("Unsupported arch"),
    };
    return @ptrFromInt(addr);
}

inline fn hostPtr() *const win.WindowsPlatformHost {
    return @ptrCast(@alignCast(sliceOrigin() - pal_abi.PREFIX_ABI_OFFSET));
}

const PROFILE_MAGIC: u32 = 0x50524F46; // 'PROF'
const PROFILE_HEADER_OFFSET: usize = 0x0800;

const ProfileSharedHeader = extern struct {
    magic: u32 = 0,
    _pad: u32 = 0,
    on_exit_fn: u64 = 0,
    runtime_code_base: u64 = 0,
    runtime_code_size: u64 = 0,
    tick_count: u64 = 0,
    first_entry_us: u64 = 0,
    total_entry_us: u64 = 0,
    max_tick_us: u64 = 0,
    slow_ticks_5ms: u64 = 0,
};

const RuntimeSharedHeader = extern struct {
    initialized: u8 = 0,
    guard_fault_ready: u8 = 0,
    _pad: [2]u8 = @splat(0),
    phase: u32 = 0,
    mem_base: ?[*]u8 = null,
    jit_code_base: u64 = 0,
    jit_code_len: u64 = 0,
    func_entities_ptr: u64 = 0,
    func_entities_count: u64 = 0,
    func_entity_stride: u32 = 0,
    func_idx_off: u32 = 0,
    funcptr_off: u32 = 0,
    _pad2: u32 = 0,
    classify_fault_fn: u64 = 0,
};

const ClassifyFaultFn = *const fn (usize, usize) callconv(win.win_cc) usize;

fn guardVehHandler(info: *std.os.windows.EXCEPTION_POINTERS) callconv(win.win_cc) c_long {
    const rec = info.ExceptionRecord;
    // EXCEPTION_ACCESS_VIOLATION = 0xC0000005
    if (rec.ExceptionCode == 0xC000_0005 and rec.NumberParameters >= 2) {
        const s = statePtr();
        const rt_base = s.rt_header_addr;
        if (rt_base != 0) {
            const hdr: *const RuntimeSharedHeader = @ptrFromInt(rt_base);
            const fn_addr = @atomicLoad(u64, &hdr.classify_fault_fn, .acquire);
            if (fn_addr != 0) {
                const cb: ClassifyFaultFn = @ptrFromInt(fn_addr);
                const fault_addr = rec.ExceptionInformation[1];
                const pc = info.ContextRecord.getRegs().ip;
                const stub = cb(fault_addr, pc);
                if (stub != 0) {
                    info.ContextRecord.setIp(stub);
                    return -1; // EXCEPTION_CONTINUE_EXECUTION
                }
            }
        }
    }
    return 0; // EXCEPTION_CONTINUE_SEARCH
}

inline fn profileHeader() ?*ProfileSharedHeader {
    if (builtin.is_test) return null;
    return @ptrCast(@alignCast(sliceOrigin() - pal_abi.PREFIX_ABI_OFFSET + PROFILE_HEADER_OFFSET));
}

fn fileTimeNowUs(s: *PalState) u64 {
    return env_time.getTime(s) / 1000;
}

inline fn statePtr() *PalState {
    if (builtin.is_test) {
        return test_state orelse unreachable;
    } else {
        return @ptrCast(@alignCast(sliceOrigin() - pal_abi.PREFIX_GLOBALS_OFFSET));
    }
}

fn pageAlign(n: usize) usize {
    return (n + 4095) & ~@as(usize, 4095);
}

// ─── PalAbiTable Implementations ─────────────────────────────────────────────

fn trackAlloc(s: *PalState, ptr: [*]u8, size: usize) void {
    for (&s.alloc_track_inline) |*e| {
        if (e.ptr == null) {
            e.* = .{ .ptr = ptr, .size = size };
            return;
        }
    }
    var node = s.alloc_track_head;
    while (node) |n| : (node = n.next) {
        for (&n.entries) |*e| {
            if (e.ptr == null) {
                e.* = .{ .ptr = ptr, .size = size };
                return;
            }
        }
    }
    const va = s.p_virtual_alloc orelse return;
    const raw = va(null, pageAlign(@sizeOf(mem.AllocTrackNode)), 0x3000, 0x04) orelse return;
    const new_node: *mem.AllocTrackNode = @ptrCast(@alignCast(raw));
    new_node.* = .{ .next = s.alloc_track_head };
    new_node.entries[0] = .{ .ptr = ptr, .size = size };
    s.alloc_track_head = new_node;
}

fn untrackAlloc(s: *PalState, ptr: [*]u8) void {
    for (&s.alloc_track_inline) |*e| {
        if (e.ptr == ptr) {
            e.* = .{};
            return;
        }
    }
    var node = s.alloc_track_head;
    while (node) |n| : (node = n.next) {
        for (&n.entries) |*e| {
            if (e.ptr == ptr) {
                e.* = .{};
                return;
            }
        }
    }
}

fn freeAllTrackedAllocs(s: *PalState) void {
    const vf = s.p_virtual_free orelse return;
    for (&s.alloc_track_inline) |*e| {
        if (e.ptr) |p| {
            _ = vf(p, 0, 0x8000);
            e.* = .{};
        }
    }
    var node = s.alloc_track_head;
    while (node) |n| {
        const next = n.next;
        for (&n.entries) |*e| {
            if (e.ptr) |p| {
                _ = vf(p, 0, 0x8000);
                e.* = .{};
            }
        }
        _ = vf(@ptrCast(n), 0, 0x8000);
        node = next;
    }
    s.alloc_track_head = null;
}

fn abiAllocMem(size: usize, _: usize, flags: u32) callconv(win.win_cc) ?[*]u8 {
    const s = statePtr();
    const va = s.p_virtual_alloc orelse return null;
    const aligned = pageAlign(@max(size, 1));
    const ptr = if (flags == pal_abi.MEM_RESERVE_ONLY)
        // MEM_RESERVE = 0x2000, PAGE_NOACCESS = 0x01
        va(null, aligned, 0x2000, 0x01)
    else blk: {
        const prot: u32 = if (flags == pal_abi.MEM_CODE_EXEC_RX) 0x20 else 0x04;
        // MEM_COMMIT | MEM_RESERVE = 0x3000
        break :blk va(null, aligned, 0x3000, prot);
    };
    if (ptr) |p| trackAlloc(s, p, aligned);
    return ptr;
}

fn abiProtectMem(ptr: [*]u8, size: usize, flags: u32) callconv(win.win_cc) i32 {
    const s = statePtr();
    if (flags == pal_abi.MEM_READWRITE) {
        const va = s.p_virtual_alloc orelse return -1;
        // MEM_COMMIT = 0x1000, PAGE_READWRITE = 0x04
        return if (va(ptr, pageAlign(@max(size, 1)), 0x1000, 0x04) != null) 0 else -1;
    }
    const vp = s.p_virtual_protect orelse return -1;
    const prot: u32 = if (flags == pal_abi.MEM_CODE_EXEC_RX) 0x20 else 0x04;
    var old: u32 = 0;
    return if (vp(ptr, pageAlign(@max(size, 1)), prot, &old) != 0) 0 else -1;
}

fn abiFreeMem(ptr: [*]u8, _: usize) callconv(win.win_cc) void {
    const s = statePtr();
    untrackAlloc(s, ptr);
    if (s.p_virtual_free) |vf| {
        _ = vf(ptr, 0, 0x8000); // MEM_RELEASE
    }
}

fn abiFlushIcache(ptr: [*]const u8, size: usize) callconv(win.win_cc) void {
    const s = statePtr();
    if (s.p_flush_icache) |fi| {
        if (s.p_get_current_process) |gcp| {
            _ = fi(gcp(), ptr, size);
        }
    }
}

const HOST_PANIC_EXIT_CODE: i32 = 99;

fn writeHostPanicMessage(s: *PalState, msg: [*]const u8, len: usize) void {
    if (s.p_write_file) |wf| {
        var written: u32 = 0;
        _ = wf(s.stderr_h, msg, @intCast(@min(len, 0x7fff_ffff)), &written, null);
    }
}

fn abiHostPanic(msg: [*]const u8, len: usize) callconv(win.win_cc) noreturn {
    const s = statePtr();
    proc_tty.ttySetMode(s, 0, 0);
    proc_tty.restoreVtOutput(s);
    writeHostPanicMessage(s, msg, len);
    if (s.p_exit_process) |ep| ep(HOST_PANIC_EXIT_CODE);
    while (true) {}
}

fn abiRusticatedDebug(val: i32) callconv(win.win_cc) void {
    _ = val;
}

fn prepareProcessExit(s: *PalState, code: i32) i32 {
    proc_tty.ttySetMode(s, 0, 0);
    proc_tty.restoreVtOutput(s);
    return code;
}

fn stageWindowsReload(s: *PalState, req: *const pal_abi.ReloadRequest) u32 {
    if (s.reload_pending) return pal_abi.ERROR_INVALID;
    if (req.pal_len == 0 or req.runtime_len == 0 or req.wasm_len == 0) return pal_abi.ERROR_INVALID;
    const va = s.p_virtual_alloc orelse return pal_abi.ERROR_UNSUPPORTED;
    const vf = s.p_virtual_free orelse return pal_abi.ERROR_UNSUPPORTED;

    const pal_code_aligned = pageAlign(req.pal_len);
    const new_pal_total = pal_abi.PREFIX_ABI_OFFSET + pal_code_aligned;
    const new_pal_base = va(null, new_pal_total, 0x3000, 0x04) orelse return pal_abi.ERROR_NOMEM;
    @memcpy((new_pal_base + pal_abi.PREFIX_ABI_OFFSET)[0..req.pal_len], req.pal_ptr[0..req.pal_len]);

    const payload_total_raw = req.runtime_len + req.wasm_len + req.kwemu_len + req.node_len + req.state_len;
    const payload_total = pageAlign(@max(payload_total_raw, 1));
    const payload_base = va(null, payload_total, 0x3000, 0x04) orelse {
        _ = vf(new_pal_base, 0, 0x8000);
        return pal_abi.ERROR_NOMEM;
    };

    var off: usize = 0;
    const rt_dst = payload_base + off;
    @memcpy(rt_dst[0..req.runtime_len], req.runtime_ptr[0..req.runtime_len]);
    off += req.runtime_len;

    const wasm_dst = payload_base + off;
    @memcpy(wasm_dst[0..req.wasm_len], req.wasm_ptr[0..req.wasm_len]);
    off += req.wasm_len;

    const kwemu_dst: ?[*]const u8 = if (req.kwemu_len > 0 and req.kwemu_ptr != null) blk: {
        const dst = payload_base + off;
        @memcpy(dst[0..req.kwemu_len], req.kwemu_ptr.?[0..req.kwemu_len]);
        off += req.kwemu_len;
        break :blk dst;
    } else null;

    const node_dst: ?[*]const u8 = if (req.node_len > 0 and req.node_ptr != null) blk: {
        const dst = payload_base + off;
        @memcpy(dst[0..req.node_len], req.node_ptr.?[0..req.node_len]);
        off += req.node_len;
        break :blk dst;
    } else null;

    const state_dst: ?[*]const u8 = if (req.state_len > 0 and req.state_ptr != null) blk: {
        const dst = payload_base + off;
        @memcpy(dst[0..req.state_len], req.state_ptr.?[0..req.state_len]);
        off += req.state_len;
        break :blk dst;
    } else null;

    // Populate forwarded WindowsPlatformHost at new_pal_base + 0x0000.
    var new_host = s.host;
    new_host.runtime_slice = rt_dst;
    new_host.runtime_slice_size = req.runtime_len;
    new_host.wasm_payload = wasm_dst;
    new_host.wasm_payload_size = req.wasm_len;
    new_host.kwemu_payload = kwemu_dst;
    new_host.kwemu_payload_size = req.kwemu_len;
    new_host.node_payload = node_dst;
    new_host.node_payload_size = req.node_len;
    const dst_host: *win.WindowsPlatformHost = @ptrCast(@alignCast(new_pal_base));
    dst_host.* = new_host;

    // Populate ReloadSharedHeader at new_pal_base + RELOAD_HEADER_OFFSET.
    const r_hdr: *pal_abi.ReloadSharedHeader = @ptrCast(@alignCast(new_pal_base + pal_abi.RELOAD_HEADER_OFFSET));
    r_hdr.* = .{
        .magic = pal_abi.RELOAD_MAGIC,
        .version = 1,
        .parked_state_ptr = state_dst,
        .parked_state_len = req.state_len,
        .prev_pal_base = null,
        .prev_pal_len = 0,
        .prev_payload_base = null,
        .prev_payload_len = 0,
    };

    s.reload_new_pal_base = new_pal_base;
    s.reload_new_pal_len = new_pal_total;
    s.reload_new_pal_code_len = req.pal_len;
    s.reload_payload_base = payload_base;
    s.reload_payload_len = payload_total;
    s.reload_pending = true;
    return 0;
}

fn executeWindowsReload(s: *PalState) noreturn {
    @atomicStore(u32, &s.shutting_down, 1, .release);

    // 1. Force-close all guest-owned non-stdio OS handles to unblock pending I/O.
    var h = s.active_handles_head;
    while (h) |he| {
        const next = he.next;
        if (he.used and he.token >= 3) {
            if (he.is_socket) {
                if (mem.resolveDll(s, &s.ws2_32, "ws2_32.dll", "closesocket")) |p_cs| {
                    const CloseSockFn = *const fn (usize) callconv(win.win_cc) i32;
                    const cs: CloseSockFn = @ptrCast(@alignCast(p_cs));
                    _ = cs(@intFromPtr(he.handle));
                }
            } else if (he.is_pty) {
                if (s.p_close_handle) |ch| {
                    if (he.pty_read != null) _ = ch(he.pty_read);
                    if (he.pty_write != null) _ = ch(he.pty_write);
                }
            } else if (he.handle != null and he.handle != win.INVALID_HANDLE_VALUE) {
                if (s.p_close_handle) |ch| _ = ch(he.handle);
            }
            if (he.watch_handle != null and he.watch_handle != win.INVALID_HANDLE_VALUE) {
                if (s.p_close_handle) |ch| _ = ch(he.watch_handle);
            }
            if (he.dir_find != win.INVALID_HANDLE_VALUE) {
                if (s.p_find_close) |fc| _ = fc(he.dir_find);
            }
            he.used = false;
        }
        h = next;
    }

    // 2. Unregister any active threadpool waits before freeing ops/state.
    var op = s.active_ops_head;
    while (op) |cur| {
        const next = cur.next;
        if (cur.used and cur.wait_reg_handle != null) {
            if (s.p_unregister_wait_ex) |uw| {
                _ = uw(cur.wait_reg_handle, win.INVALID_HANDLE_VALUE);
            }
            cur.wait_reg_handle = null;
        }
        op = next;
    }

    // 3. Stop and join both worker pools and the dedicated stdin thread.
    if (s.pool_ptr) |p| p.stopAndJoin(2000);
    if (s.net_pool_ptr) |np| np.stopAndJoin(2000);
    if (s.stdin_thread != null) {
        @atomicStore(?*mem.PendingOp, &s.stdin_op, null, .release);
        if (s.stdin_req_event != null) {
            if (s.p_set_event) |se| _ = se(s.stdin_req_event);
        }
        if (s.p_cancel_sync_io) |cancel| _ = cancel(s.stdin_thread);
        if (s.p_wait_single) |ws| {
            // WAIT_TIMEOUT = 258: retry CancelSynchronousIo once if ReadFile had not yet started.
            var wrc = ws(s.stdin_thread, 250);
            var tries: usize = 0;
            while (wrc == 258 and tries < 20) : (tries += 1) {
                if (s.stdin_req_event != null) {
                    if (s.p_set_event) |se| _ = se(s.stdin_req_event);
                }
                if (s.p_cancel_sync_io) |cancel| _ = cancel(s.stdin_thread);
                wrc = ws(s.stdin_thread, 250);
            }
        }
        if (s.p_close_handle) |ch| _ = ch(s.stdin_thread);
        s.stdin_thread = null;
    }
    if (s.stdin_req_event != null) {
        if (s.p_close_handle) |ch| _ = ch(s.stdin_req_event);
        s.stdin_req_event = null;
    }

    // 4. Unregister VEH before releasing runtime/PAL code.
    if (s.veh_handle) |vh| {
        if (mem.resolveKernel32(s, "RemoveVectoredExceptionHandler")) |p_rveh| {
            const RemoveVehFn = *const fn (?*anyopaque) callconv(win.win_cc) u32;
            const rveh: RemoveVehFn = @ptrCast(@alignCast(p_rveh));
            _ = rveh(vh);
        }
        s.veh_handle = null;
    }

    // 5. Release all runtime/WASM allocations and event loop handles.
    freeAllTrackedAllocs(s);
    if (s.rt_mem_base) |rb| {
        if (s.p_virtual_free) |vf| _ = vf(rb, 0, 0x8000);
        s.rt_mem_base = null;
        s.rt_mem_size = 0;
    }
    if (s.iocp != null) {
        if (s.p_close_handle) |ch| _ = ch(s.iocp);
        s.iocp = null;
    }
    if (s.pal_heap != null) {
        if (mem.resolveKernel32(s, "HeapDestroy")) |p_hd| {
            const HeapDestroyFn = *const fn (win.HANDLE) callconv(win.win_cc) i32;
            const hd: HeapDestroyFn = @ptrCast(@alignCast(p_hd));
            _ = hd(s.pal_heap);
        }
        s.pal_heap = null;
    }

    // 6. Restore original console modes so new_pal captures cooked state on startup
    //    and restores the terminal properly when the user later exits.
    proc_tty.ttySetMode(s, 0, 0);
    proc_tty.restoreVtOutput(s);

    // 7. Finalize new PAL RX mapping and jump cleanly.
    const new_pal_base = s.reload_new_pal_base.?;
    const new_code_ptr = new_pal_base + pal_abi.PREFIX_ABI_OFFSET;
    const new_code_aligned = pageAlign(s.reload_new_pal_code_len);
    var old_prot: u32 = 0;
    if (s.p_virtual_protect) |vp| {
        _ = vp(new_code_ptr, new_code_aligned, 0x20, &old_prot); // PAGE_EXECUTE_READ
    }
    abiFlushIcache(new_code_ptr, s.reload_new_pal_code_len);

    const NewPalEntry = *const fn () callconv(win.win_cc) i32;
    const new_entry: NewPalEntry = @ptrCast(@alignCast(new_code_ptr));
    const rc = new_entry();
    if (s.p_exit_process) |ep| ep(rc);
    while (true) {}
}

fn abiProcessExit(code: i32, reload_opt: ?*const pal_abi.ReloadRequest) callconv(win.win_cc) u32 {
    const s = statePtr();
    if (reload_opt) |req| {
        return stageWindowsReload(s, req);
    }
    const exit_code = prepareProcessExit(s, code);
    if (profileHeader()) |prof| {
        if (prof.magic == PROFILE_MAGIC and prof.on_exit_fn != 0) {
            const cb: *const fn (i32) callconv(win.win_cc) void = @ptrFromInt(prof.on_exit_fn);
            cb(exit_code);
        }
    }
    if (s.p_exit_process) |ep| ep(exit_code);
    while (true) {}
}

fn abiGetTime() callconv(win.win_cc) u64 {
    return env_time.getTime(statePtr());
}

fn abiGetRandom(buf: [*]u8, len: usize) callconv(win.win_cc) void {
    env_time.getRandom(statePtr(), buf, len);
}

fn abiGetArgs(buf: [*]u8, cap: usize) callconv(win.win_cc) u64 {
    return env_time.getArgs(statePtr(), buf, cap);
}

fn abiGetEnv(buf: [*]u8, cap: usize) callconv(win.win_cc) u64 {
    return env_time.getEnv(statePtr(), buf, cap);
}

fn abiGetCwd(buf: [*]u8, cap: usize) callconv(win.win_cc) u64 {
    return env_time.getCwd(statePtr(), buf, cap);
}

fn abiSetCwd(path: [*]const u8, len: usize) callconv(win.win_cc) u32 {
    return env_time.setCwd(statePtr(), path, len);
}

fn abiGetPlatformInfo(out: [*]u8, cap: usize) callconv(win.win_cc) u32 {
    return env_time.getPlatformInfo(statePtr(), out, cap);
}

fn abiTimerSet(ov: *pal_abi.Overlapped, delay_ms: u32) callconv(win.win_cc) void {
    if (delay_ms == 0) {
        mem.completeInline(ov, 0, 0, 0);
        return;
    }
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    const now = if (s.p_get_tick_count64) |gtc| gtc() else 0;
    op.kind = .timer;
    op.guest_ov = ov;
    op.deadline_ms = now + delay_ms;
}

fn allocStagingBuf(s: *PalState, len: usize) ?[*]u8 {
    if (len == 0) return null;
    if (s.pal_heap == null and s.p_virtual_alloc == null) return null;
    const raw = mem.allocNative(s, len) orelse return null;
    return @ptrCast(raw);
}

fn freeStagingBuf(s: *PalState, buf: ?[*]u8) void {
    if (buf) |p| {
        mem.freeWideAlloc(s, @ptrCast(p));
    }
}

fn abiCancel(ov: *pal_abi.Overlapped) callconv(win.win_cc) void {
    const s = statePtr();
    var cur = s.active_ops_head;
    while (cur) |op| {
        const nxt = op.next;
        if (op.used and op.guest_ov == ov) {
            @atomicStore(bool, &op.canceled, true, .release);
            op.guest_ov = null;
            if (op.kind == .worker_op) {
                mem.completeInline(ov, pal_abi.ERROR_CANCELED, 0, 0);
                return;
            }
            if (op.kind == .timer or op.kind == .signal_wait or op.kind == .system_info_wait) {
                mem.freeOp(s, op);
                mem.completeInline(ov, pal_abi.ERROR_CANCELED, 0, 0);
                return;
            }
            if (op.kind == .proc_wait and op.wait_reg_handle != null) {
                const reg_h = op.wait_reg_handle;
                if (s.p_unregister_wait_ex) |unreg| {
                    if (unreg(reg_h, null) != 0) {
                        op.wait_reg_handle = null;
                        if (@cmpxchgStrong(bool, &op.posted, false, true, .acq_rel, .acquire) == null) {
                            const held = op.held_handle;
                            mem.freeOp(s, op);
                            if (held) |h| mem.releaseHandle(s, h);
                        }
                    }
                }
                mem.completeInline(ov, pal_abi.ERROR_CANCELED, 0, 0);
                return;
            }
            if (op.native_io) {
                const he_opt = op.held_handle orelse mem.findHandle(s, op.handle_token);
                if (he_opt) |he| {
                    const io_h: win.HANDLE = if (op.kind == .watch_read)
                        he.watch_handle
                    else if (he.is_pty)
                        (if (op.kind == .read) he.pty_read else he.pty_write)
                    else
                        he.handle;
                    if (s.p_cancel_io_ex) |cancel| _ = cancel(io_h, &op.win_ov);
                }
            } else if (op.kind == .read and op.handle_token == 0 and s.stdin_thread != null and
                @atomicLoad(?*mem.PendingOp, &s.stdin_op, .acquire) == op)
            {
                if (s.p_cancel_sync_io) |cancel| _ = cancel(s.stdin_thread);
            }
            mem.completeInline(ov, pal_abi.ERROR_CANCELED, 0, 0);
            return;
        }
        cur = nxt;
    }
}

fn stdHandleReadOnce(s: *PalState, op: *mem.PendingOp, clear_stdin_op: bool) void {
    const rf = s.p_read_file orelse {
        op.win_error = pal_abi.ERROR_UNSUPPORTED;
        if (clear_stdin_op) @atomicStore(?*mem.PendingOp, &s.stdin_op, null, .release);
        if (s.p_post_queued) |pq| _ = pq(s.iocp, 0, @intFromPtr(op), &op.win_ov);
        return;
    };
    const pq = s.p_post_queued orelse {
        if (clear_stdin_op) @atomicStore(?*mem.PendingOp, &s.stdin_op, null, .release);
        return;
    };
    const io_buf = op.staging_buf orelse op.buf;
    var n: u32 = 0;
    const ok = rf(s.stdin_h, io_buf, @intCast(@min(op.len, 0x7fff_ffff)), &n, null);
    if (ok == 0) {
        const err = if (s.p_get_last_error) |gle| gle() else 109;
        if (err == 109 or err == 232) {
            op.win_error = 0;
            n = 0;
        } else {
            op.win_error = win.mapWinError(err);
        }
    } else {
        op.win_error = 0;
    }
    if (@atomicLoad(u32, &s.shutting_down, .acquire) != 0) return;
    if (clear_stdin_op) @atomicStore(?*mem.PendingOp, &s.stdin_op, null, .release);
    _ = pq(s.iocp, n, @intFromPtr(op), &op.win_ov);
}

fn stdHandleReadLoop(_: ?*anyopaque) callconv(win.win_cc) u32 {
    const s = statePtr();
    const wait = s.p_wait_single orelse return 0;
    const ev = s.stdin_req_event orelse return 0;
    while (@atomicLoad(u32, &s.shutting_down, .acquire) == 0) {
        if (wait(ev, 0xffff_ffff) != 0) break;
        if (@atomicLoad(u32, &s.shutting_down, .acquire) != 0) break;
        const op = @atomicLoad(?*mem.PendingOp, &s.stdin_op, .acquire) orelse continue;
        stdHandleReadOnce(s, op, true);
    }
    return 0;
}

fn dispatchStdinRead(s: *PalState, op: *mem.PendingOp) bool {
    if (s.stdin_thread == null) {
        const ce = s.p_create_event_w orelse return false;
        const ct = s.p_create_thread orelse return false;
        if (s.p_set_event == null or s.p_wait_single == null) return false;
        const ev = ce(null, 0, 0, null);
        if (ev == null) return false;
        s.stdin_req_event = ev;
        const th = ct(null, 0, stdHandleReadLoop, null, 0, null);
        if (th == null) {
            if (s.p_close_handle) |ch| _ = ch(ev);
            s.stdin_req_event = null;
            return false;
        }
        s.stdin_thread = th;
    }
    if (@cmpxchgStrong(?*mem.PendingOp, &s.stdin_op, null, op, .acq_rel, .acquire) != null) {
        return false;
    }
    if (s.p_set_event.?(s.stdin_req_event) == 0) {
        @atomicStore(?*mem.PendingOp, &s.stdin_op, null, .release);
        return false;
    }
    return true;
}

const WsaGleFn = *const fn () callconv(win.win_cc) i32;

fn mapWsaErrorFromFn(p_gle: ?*anyopaque) u32 {
    if (p_gle) |p| {
        const wsa_gle: WsaGleFn = @ptrCast(@alignCast(p));
        const raw = wsa_gle();
        if (raw <= 0) return pal_abi.ERROR_IO;
        const mapped = win.mapWinError(@intCast(raw));
        return if (mapped == 0) pal_abi.ERROR_IO else mapped;
    }
    return pal_abi.ERROR_IO;
}

fn abiRead(ov: *pal_abi.Overlapped, handle: u64, buf: [*]u8, len: usize) callconv(win.win_cc) void {
    const s = statePtr();
    if (handle == 0) {
        if (len == 0) {
            mem.completeInline(ov, 0, 0, 0);
            return;
        }
        const op = mem.allocOp(s) orelse {
            mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        op.kind = .read;
        op.guest_ov = ov;
        op.handle_token = handle;
        op.buf = buf;
        op.len = len;
        if (allocStagingBuf(s, len)) |sb| {
            op.staging_buf = sb;
            op.staging_len = len;
        }
        if (dispatchStdinRead(s, op)) {
            return;
        }
        freeStagingBuf(s, op.staging_buf);
        mem.freeOp(s, op);
        mem.completeInline(ov, pal_abi.ERROR_IO, 0, 0);
        return;
    }

    const he = mem.acquireHandle(s, handle) orelse {
        mem.completeInline(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    };
    if (he.is_pty) {
        if (len == 0) {
            mem.releaseHandle(s, he);
            mem.completeInline(ov, 0, 0, 0);
            return;
        }
        const rf = s.p_read_file orelse {
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
            return;
        };
        const op = mem.allocOp(s) orelse {
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        op.kind = .read;
        op.guest_ov = ov;
        op.handle_token = handle;
        op.held_handle = he;
        op.buf = buf;
        op.len = len;
        op.native_io = true;
        if (allocStagingBuf(s, len)) |sb| {
            op.staging_buf = sb;
            op.staging_len = len;
        }
        const io_buf = op.staging_buf orelse buf;
        if (rf(he.pty_read, io_buf, @intCast(@min(len, 0x7fff_ffff)), null, &op.win_ov) == 0) {
            const err = if (s.p_get_last_error) |gle| gle() else 5;
            if (err == 38 or err == 109 or err == 232) {
                freeStagingBuf(s, op.staging_buf);
                mem.freeOp(s, op);
                mem.releaseHandle(s, he);
                mem.completeInline(ov, 0, 0, 0);
                return;
            }
            if (err != 997) {
                freeStagingBuf(s, op.staging_buf);
                mem.freeOp(s, op);
                mem.releaseHandle(s, he);
                mem.completeInline(ov, win.mapWinError(err), 0, 0);
            }
        }
        return;
    }
    if (!he.is_socket and he.access_mode == 1) {
        mem.releaseHandle(s, he);
        mem.completeInline(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    }
    if (len == 0) {
        mem.releaseHandle(s, he);
        mem.completeInline(ov, 0, 0, 0);
        return;
    }
    if (he.is_socket) {
        const p_wsa_recv = mem.resolveDll(s, &s.ws2_32, "ws2_32.dll", "WSARecv") orelse {
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
            return;
        };
        const p_gle = mem.resolveDll(s, &s.ws2_32, "ws2_32.dll", "WSAGetLastError");
        const op = mem.allocOp(s) orelse {
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        op.kind = .sock_recv;
        op.guest_ov = ov;
        op.handle_token = handle;
        op.held_handle = he;
        op.sock_fd = @intFromPtr(he.handle);
        op.is_udp = he.is_udp;
        op.buf = buf;
        op.len = len;
        if (allocStagingBuf(s, len)) |sb| {
            op.staging_buf = sb;
            op.staging_len = len;
        }
        const WsaRecvFn = *const fn (usize, *mem.WSABuf, u32, ?*u32, *u32, *win.WinOverlapped, ?*anyopaque) callconv(win.win_cc) i32;
        const wsa_recv: WsaRecvFn = @ptrCast(@alignCast(p_wsa_recv));
        op.native_io = true;
        op.wsa_buf = .{
            .len = @intCast(@min(len, 0x7fff_ffff)),
            .buf = op.staging_buf orelse buf,
        };
        op.wsa_flags = 0;
        const rc = wsa_recv(op.sock_fd, &op.wsa_buf, 1, null, &op.wsa_flags, &op.win_ov, null);
        if (rc == 0) return;
        const raw_err: i32 = if (p_gle) |pg| @as(WsaGleFn, @ptrCast(@alignCast(pg)))() else 0;
        if (raw_err == 997) return; // WSA_IO_PENDING
        freeStagingBuf(s, op.staging_buf);
        mem.freeOp(s, op);
        mem.releaseHandle(s, he);
        const mapped = if (raw_err > 0) win.mapWinError(@intCast(raw_err)) else pal_abi.ERROR_IO;
        mem.completeInline(ov, if (mapped == 0) pal_abi.ERROR_IO else mapped, 0, 0);
        return;
    }

    if (!he.is_overlapped) {
        mem.releaseHandle(s, he);
        mem.completeInline(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
        return;
    }
    const rf = s.p_read_file orelse {
        mem.releaseHandle(s, he);
        mem.completeInline(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
        return;
    };
    const positional = (ov.flags & pal_abi.READ_FLAG_POSITIONAL) != 0;
    const op = mem.allocOp(s) orelse {
        mem.releaseHandle(s, he);
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .read;
    op.guest_ov = ov;
    op.handle_token = handle;
    op.held_handle = he;
    op.buf = buf;
    op.len = len;
    op.native_io = true;
    if (he.is_pipe) {
        op.file_offset = 0;
    } else if (positional) {
        const trailing: *const i64 = @ptrCast(@alignCast(@as([*]const u8, @ptrCast(ov)) + @sizeOf(pal_abi.Overlapped)));
        const off = trailing.*;
        if (off < 0) {
            mem.freeOp(s, op);
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_INVALID, 0, 0);
            return;
        }
        op.file_offset = @intCast(off);
    } else {
        op.file_offset = he.seq_pos;
        op.advance_seq = true;
    }
    if (allocStagingBuf(s, len)) |sb| {
        op.staging_buf = sb;
        op.staging_len = len;
    }
    const io_buf = op.staging_buf orelse buf;
    op.win_ov.offset = @truncate(op.file_offset);
    op.win_ov.offset_high = @truncate(op.file_offset >> 32);
    if (rf(he.handle, io_buf, @intCast(@min(len, 0x7fff_ffff)), null, &op.win_ov) == 0) {
        const err = if (s.p_get_last_error) |gle| gle() else 5;
        if (err == 38 or err == 109 or err == 232) {
            freeStagingBuf(s, op.staging_buf);
            mem.freeOp(s, op);
            mem.releaseHandle(s, he);
            mem.completeInline(ov, 0, 0, 0);
            return;
        }
        if (err != 997) {
            freeStagingBuf(s, op.staging_buf);
            mem.freeOp(s, op);
            mem.releaseHandle(s, he);
            mem.completeInline(ov, win.mapWinError(err), 0, 0);
        }
    }
}

fn abiWrite(ov: *pal_abi.Overlapped, handle: u64, buf: [*]const u8, len: usize) callconv(win.win_cc) void {
    const s = statePtr();
    if (handle == 1 or handle == 2) {
        if (len == 0) {
            mem.completeInline(ov, 0, 0, 0);
            return;
        }
        const h = if (handle == 1) s.stdout_h else s.stderr_h;
        if (s.p_write_file) |wf| {
            var n: u32 = 0;
            if (wf(h, buf, @intCast(@min(len, 0x7fff_ffff)), &n, null) == 0) {
                const err = if (s.p_get_last_error) |gle| gle() else 5;
                mem.completeInline(ov, win.mapWinError(err), 0, 0);
            } else {
                mem.completeInline(ov, 0, 0, n);
            }
            return;
        }
        mem.completeInline(ov, pal_abi.ERROR_IO, 0, 0);
        return;
    }

    const he = mem.acquireHandle(s, handle) orelse {
        mem.completeInline(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    };
    if (he.is_pty) {
        if (len == 0) {
            mem.releaseHandle(s, he);
            mem.completeInline(ov, 0, 0, 0);
            return;
        }
        const wf = s.p_write_file orelse {
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
            return;
        };
        const op = mem.allocOp(s) orelse {
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        op.kind = .write;
        op.guest_ov = ov;
        op.handle_token = handle;
        op.held_handle = he;
        op.buf = @ptrCast(@constCast(buf));
        op.len = len;
        op.native_io = true;
        if (allocStagingBuf(s, len)) |sb| {
            @memcpy(sb[0..len], buf[0..len]);
            op.staging_buf = sb;
            op.staging_len = len;
        }
        const io_buf: [*]const u8 = if (op.staging_buf) |sb| sb else buf;
        if (wf(he.pty_write, io_buf, @intCast(@min(len, 0x7fff_ffff)), null, &op.win_ov) == 0) {
            const err = if (s.p_get_last_error) |gle| gle() else 5;
            if (err != 997) {
                freeStagingBuf(s, op.staging_buf);
                mem.freeOp(s, op);
                mem.releaseHandle(s, he);
                mem.completeInline(ov, win.mapWinError(err), 0, 0);
            }
        }
        return;
    }
    if (len == 0) {
        mem.releaseHandle(s, he);
        mem.completeInline(ov, 0, 0, 0);
        return;
    }
    if (!he.is_socket and he.access_mode == 0) {
        mem.releaseHandle(s, he);
        mem.completeInline(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    }
    if (he.is_socket) {
        const p_wsa_send = mem.resolveDll(s, &s.ws2_32, "ws2_32.dll", "WSASend") orelse {
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
            return;
        };
        const p_gle = mem.resolveDll(s, &s.ws2_32, "ws2_32.dll", "WSAGetLastError");
        const op = mem.allocOp(s) orelse {
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
            return;
        };
        op.kind = .write;
        op.guest_ov = ov;
        op.handle_token = handle;
        op.held_handle = he;
        op.sock_fd = @intFromPtr(he.handle);
        op.is_udp = he.is_udp;
        op.buf = @ptrCast(@constCast(buf));
        op.len = len;
        if (allocStagingBuf(s, len)) |sb| {
            @memcpy(sb[0..len], buf[0..len]);
            op.staging_buf = sb;
            op.staging_len = len;
        }
        const WsaSendFn = *const fn (usize, *mem.WSABuf, u32, ?*u32, u32, *win.WinOverlapped, ?*anyopaque) callconv(win.win_cc) i32;
        const wsa_send: WsaSendFn = @ptrCast(@alignCast(p_wsa_send));
        op.native_io = true;
        op.wsa_buf = .{
            .len = @intCast(@min(len, 0x7fff_ffff)),
            .buf = op.staging_buf orelse @ptrCast(@constCast(buf)),
        };
        const rc = wsa_send(op.sock_fd, &op.wsa_buf, 1, null, 0, &op.win_ov, null);
        if (rc == 0) return;
        const raw_err: i32 = if (p_gle) |pg| @as(WsaGleFn, @ptrCast(@alignCast(pg)))() else 0;
        if (raw_err == 997) return; // WSA_IO_PENDING
        freeStagingBuf(s, op.staging_buf);
        mem.freeOp(s, op);
        mem.releaseHandle(s, he);
        const mapped = if (raw_err > 0) win.mapWinError(@intCast(raw_err)) else pal_abi.ERROR_IO;
        mem.completeInline(ov, if (mapped == 0) pal_abi.ERROR_IO else mapped, 0, 0);
        return;
    }

    if (!he.is_overlapped) {
        mem.releaseHandle(s, he);
        mem.completeInline(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
        return;
    }
    const wf = s.p_write_file orelse {
        mem.releaseHandle(s, he);
        mem.completeInline(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
        return;
    };
    const op = mem.allocOp(s) orelse {
        mem.releaseHandle(s, he);
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .write;
    op.guest_ov = ov;
    op.handle_token = handle;
    op.held_handle = he;
    op.buf = @ptrCast(@constCast(buf));
    op.len = len;
    op.native_io = true;
    if (he.is_pipe) {
        op.file_offset = 0;
    } else if ((ov.flags & pal_abi.WRITE_FLAG_POSITIONAL) != 0) {
        const trailing: *const i64 = @ptrCast(@alignCast(@as([*]const u8, @ptrCast(ov)) + @sizeOf(pal_abi.Overlapped)));
        if (trailing.* < 0) {
            mem.freeOp(s, op);
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_INVALID, 0, 0);
            return;
        }
        op.file_offset = @intCast(trailing.*);
        op.advance_seq = false;
    } else {
        op.file_offset = he.seq_pos;
        op.advance_seq = true;
    }
    if (he.append_mode) {
        const get_size = s.p_get_file_size_ex orelse {
            mem.freeOp(s, op);
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
            return;
        };
        var append_offset: i64 = 0;
        if (get_size(he.handle, &append_offset) == 0) {
            mem.freeOp(s, op);
            mem.releaseHandle(s, he);
            const gle = s.p_get_last_error orelse {
                mem.completeInline(ov, pal_abi.ERROR_IO, 0, 0);
                return;
            };
            mem.completeInline(ov, win.mapWinError(gle()), 0, 0);
            return;
        }
        op.file_offset = @intCast(@max(append_offset, 0));
        op.append_write = true;
        op.win_ov.offset = 0xffff_ffff;
        op.win_ov.offset_high = 0xffff_ffff;
    } else {
        op.win_ov.offset = @truncate(op.file_offset);
        op.win_ov.offset_high = @truncate(op.file_offset >> 32);
    }
    if (allocStagingBuf(s, len)) |sb| {
        @memcpy(sb[0..len], buf[0..len]);
        op.staging_buf = sb;
        op.staging_len = len;
    }
    const io_buf: [*]const u8 = if (op.staging_buf) |sb| sb else buf;
    if (wf(he.handle, io_buf, @intCast(@min(len, 0x7fff_ffff)), null, &op.win_ov) == 0) {
        const err = if (s.p_get_last_error) |gle| gle() else 5;
        if (err != 997) {
            freeStagingBuf(s, op.staging_buf);
            mem.freeOp(s, op);
            mem.releaseHandle(s, he);
            mem.completeInline(ov, win.mapWinError(err), 0, 0);
        }
    }
}

fn executeWinWorkItem(ctx: *anyopaque, op_ptr: usize) void {
    const s: *PalState = @ptrCast(@alignCast(ctx));
    const op: *mem.PendingOp = @ptrFromInt(op_ptr);
    op.res_ov = .{};
    switch (op.work_kind) {
        .path_open => @call(.never_inline, fs_ops.pathOpen, .{ s, &op.res_ov, op.buf.?, op.len, op.flags }),
        .dir_read => @call(.never_inline, fs_ops.dirRead, .{ s, &op.res_ov, op.handle_token, op.buf.?, op.len }),
        .path_stat => @call(.never_inline, fs_ops.pathStat, .{ s, &op.res_ov, op.buf2.?, op.len2, op.flags, op.buf.?, op.len }),
        .path_link => @call(.never_inline, fs_ops.pathLink, .{ s, &op.res_ov, op.buf.?, op.len, op.buf2.?, op.len2, op.flags }),
        .path_symlink => @call(.never_inline, fs_ops.pathSymlink, .{ s, &op.res_ov, op.buf.?, op.len, op.buf2.?, op.len2, op.flags }),
        .path_readlink => @call(.never_inline, fs_ops.pathReadlink, .{ s, &op.res_ov, op.buf2.?, op.len2, op.buf.?, op.len }),
        .path_chmod => @call(.never_inline, fs_ops.pathChmod, .{ s, &op.res_ov, op.buf.?, op.len, op.flags }),
        .path_set_times => @call(.never_inline, fs_ops.pathSetTimes, .{ s, &op.res_ov, op.buf.?, op.len, op.arg_i64_a, op.arg_u32_a, op.arg_i64_b, op.arg_u32_b, op.flags }),
        .path_remove => @call(.never_inline, fs_ops.pathRemove, .{ s, &op.res_ov, op.buf.?, op.len, op.flags }),
        .path_mkdir => @call(.never_inline, fs_ops.pathMkdir, .{ s, &op.res_ov, op.buf.?, op.len, op.flags }),
        .path_rename => @call(.never_inline, fs_ops.pathRename, .{ s, &op.res_ov, op.buf.?, op.len, op.buf2.?, op.len2 }),
        .handle_truncate => @call(.never_inline, fs_ops.handleTruncate, .{ s, &op.res_ov, op.handle_token, op.arg_i64_a }),
        .seek => @call(.never_inline, fs_ops.seek, .{ s, &op.res_ov, op.handle_token, op.arg_i64_a, op.flags }),
        .net_cert_verify => @call(.never_inline, net_ops.netCertVerify, .{ s, &op.res_ov, op.buf.?, op.len, op.buf2.?, op.len2 }),
        .net_open => @call(.never_inline, net_ops.netOpen, .{ s, &op.res_ov, op.buf2.?, op.len2, op.arg_u32_a, op.flags }),
        .net_lookup => @call(.never_inline, net_ops.netLookup, .{ s, &op.res_ov, op.buf2.?, op.len2, op.staging_buf orelse op.buf.?, op.len }),
        .none => {},
    }
}

fn postWinWorkDone(ctx: *anyopaque, op_ptr: usize) void {
    const s: *PalState = @ptrCast(@alignCast(ctx));
    const op: *mem.PendingOp = @ptrFromInt(op_ptr);
    if (s.p_post_queued) |pq| {
        _ = pq(s.iocp, 0, @intFromPtr(op), &op.win_ov);
    }
}

fn submitWorkToPool(s: *PalState, op: *mem.PendingOp, pool_opt: ?*worker_pool.WinWorkerPool) void {
    if (pool_opt) |pool| {
        if (pool.submit(@intFromPtr(op))) return;
    }
    executeWinWorkItem(s, @intFromPtr(op));
    const gov = op.guest_ov.?;
    const res_ov = op.res_ov;
    const staging = op.staging_buf;
    if (staging) |sb| {
        if (op.work_kind == .net_lookup and res_ov.@"error" == 0 and op.buf != null) {
            const copy_len = @min(op.len, op.staging_len);
            @memcpy(op.buf.?[0..copy_len], sb[0..copy_len]);
        }
        freeStagingBuf(s, sb);
    }
    mem.freeOp(s, op);
    mem.completeInline(gov, res_ov.@"error", res_ov.continued, res_ov.result_ext);
}

fn submitWinWork(s: *PalState, op: *mem.PendingOp) void {
    submitWorkToPool(s, op, s.pool_ptr);
}

fn submitNetWork(s: *PalState, op: *mem.PendingOp) void {
    submitWorkToPool(s, op, s.net_pool_ptr orelse s.pool_ptr);
}

fn abiSeek(ov: *pal_abi.Overlapped, handle: u64, off: i64, whence: u32) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .seek;
    op.guest_ov = ov;
    op.handle_token = handle;
    op.arg_i64_a = off;
    op.flags = whence;
    submitWinWork(s, op);
}

fn abiHandleTruncate(ov: *pal_abi.Overlapped, handle: u64, size: i64) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .handle_truncate;
    op.guest_ov = ov;
    op.handle_token = handle;
    op.arg_i64_a = size;
    submitWinWork(s, op);
}

fn abiHandleClose(handle: u64) callconv(win.win_cc) void {
    const s = statePtr();
    if (handle < 3) return;
    var snap: ?mem.ClosedHandleSnapshot = null;
    mem.lockHandles(s);
    if (mem.findHandleLocked(s, handle)) |he| {
        he.closing = true;
        if (he.ref_count == 0) {
            snap = mem.snapshotHandleLocked(he);
            mem.freeHandleLocked(s, he);
        }
    }
    mem.unlockHandles(s);
    if (snap) |closed| {
        mem.closeHandleSnapshot(s, closed);
    }
}

fn abiPathOpen(ov: *pal_abi.Overlapped, path: [*]const u8, len: usize, flags: u32) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .path_open;
    op.guest_ov = ov;
    op.buf = @constCast(path);
    op.len = len;
    op.flags = flags;
    submitWinWork(s, op);
}

fn abiDirRead(ov: *pal_abi.Overlapped, handle: u64, buf: [*]u8, len: usize) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .dir_read;
    op.guest_ov = ov;
    op.handle_token = handle;
    op.buf = buf;
    op.len = len;
    submitWinWork(s, op);
}

fn abiPathStat(ov: *pal_abi.Overlapped, path: [*]const u8, len: usize, flags: u32, out: [*]u8, cap: usize) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .path_stat;
    op.guest_ov = ov;
    op.buf2 = path;
    op.len2 = len;
    op.buf = out;
    op.len = cap;
    op.flags = flags;
    submitWinWork(s, op);
}

fn abiPathLink(ov: *pal_abi.Overlapped, src: [*]const u8, s_len: usize, dst: [*]const u8, d_len: usize, flags: u32) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .path_link;
    op.guest_ov = ov;
    op.buf = @constCast(src);
    op.len = s_len;
    op.buf2 = dst;
    op.len2 = d_len;
    op.flags = flags;
    submitWinWork(s, op);
}

fn abiPathSymlink(ov: *pal_abi.Overlapped, target: [*]const u8, t_len: usize, link: [*]const u8, l_len: usize, kind: u32) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .path_symlink;
    op.guest_ov = ov;
    op.buf = @constCast(target);
    op.len = t_len;
    op.buf2 = link;
    op.len2 = l_len;
    op.flags = kind;
    submitWinWork(s, op);
}

fn abiPathReadlink(ov: *pal_abi.Overlapped, path: [*]const u8, len: usize, out: [*]u8, cap: usize) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .path_readlink;
    op.guest_ov = ov;
    op.buf2 = path;
    op.len2 = len;
    op.buf = out;
    op.len = cap;
    submitWinWork(s, op);
}

fn abiPathChmod(ov: *pal_abi.Overlapped, path: [*]const u8, len: usize, mode: u32) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .path_chmod;
    op.guest_ov = ov;
    op.buf = @constCast(path);
    op.len = len;
    op.flags = mode;
    submitWinWork(s, op);
}

fn abiPathSetTimes(ov: *pal_abi.Overlapped, path: [*]const u8, len: usize, at_sec: i64, at_nsec: u32, mt_sec: i64, mt_nsec: u32, flags: u32) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .path_set_times;
    op.guest_ov = ov;
    op.buf = @constCast(path);
    op.len = len;
    op.arg_i64_a = at_sec;
    op.arg_u32_a = at_nsec;
    op.arg_i64_b = mt_sec;
    op.arg_u32_b = mt_nsec;
    op.flags = flags;
    submitWinWork(s, op);
}

fn abiPathRemove(ov: *pal_abi.Overlapped, path: [*]const u8, len: usize, flags: u32) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .path_remove;
    op.guest_ov = ov;
    op.buf = @constCast(path);
    op.len = len;
    op.flags = flags;
    submitWinWork(s, op);
}

fn abiPathMkdir(ov: *pal_abi.Overlapped, path: [*]const u8, len: usize, mode: u32) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .path_mkdir;
    op.guest_ov = ov;
    op.buf = @constCast(path);
    op.len = len;
    op.flags = mode;
    submitWinWork(s, op);
}

fn abiPathRename(ov: *pal_abi.Overlapped, old_p: [*]const u8, o_len: usize, new_p: [*]const u8, n_len: usize) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .path_rename;
    op.guest_ov = ov;
    op.buf = @constCast(old_p);
    op.len = o_len;
    op.buf2 = new_p;
    op.len2 = n_len;
    submitWinWork(s, op);
}

fn abiNetOpen(ov: *pal_abi.Overlapped, addr: [*]const u8, len: usize, port: u32, flags: u32) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .net_open;
    op.guest_ov = ov;
    op.buf2 = addr;
    op.len2 = len;
    op.arg_u32_a = port;
    op.flags = flags;
    submitNetWork(s, op);
}

fn abiNetAccept(ov: *pal_abi.Overlapped, listener: u64) callconv(win.win_cc) void {
    net_ops.netAccept(statePtr(), ov, listener);
}

fn abiNetLookup(ov: *pal_abi.Overlapped, name: [*]const u8, len: usize, out: [*]u8, cap: usize) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .net_lookup;
    op.guest_ov = ov;
    op.buf2 = name;
    op.len2 = len;
    op.buf = out;
    op.len = cap;
    if (allocStagingBuf(s, cap)) |sb| {
        op.staging_buf = sb;
        op.staging_len = cap;
    }
    submitNetWork(s, op);
}

fn abiNetCertVerify(ov: *pal_abi.Overlapped, name: [*]const u8, n_len: usize, chain: [*]const u8, c_len: usize) callconv(win.win_cc) void {
    const s = statePtr();
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .worker_op;
    op.work_kind = .net_cert_verify;
    op.guest_ov = ov;
    op.buf = @constCast(name);
    op.len = n_len;
    op.buf2 = chain;
    op.len2 = c_len;
    submitNetWork(s, op);
}

fn abiProcessSpawn(ov: *pal_abi.Overlapped, cfg: [*]const u8, len: usize) callconv(win.win_cc) void {
    proc_tty.processSpawn(statePtr(), ov, cfg, len);
}

fn abiProcessPipe(ov: *pal_abi.Overlapped) callconv(win.win_cc) void {
    proc_tty.processPipe(statePtr(), ov);
}

fn abiProcessWait(ov: *pal_abi.Overlapped, proc_handle: u64) callconv(win.win_cc) void {
    proc_tty.processWait(statePtr(), ov, proc_handle);
}

fn abiProcessSignal(proc_handle: u64, signum: u32) callconv(win.win_cc) void {
    proc_tty.processSignal(statePtr(), proc_handle, signum);
}

fn abiSignalWait(ov: *pal_abi.Overlapped, sig: u32) callconv(win.win_cc) void {
    proc_tty.signalWait(statePtr(), ov, sig);
}

fn abiTtySetMode(handle: u64, raw_mode: u32) callconv(win.win_cc) void {
    proc_tty.ttySetMode(statePtr(), handle, raw_mode);
}

fn abiTtyGetSize(handle: u64) callconv(win.win_cc) u32 {
    return proc_tty.ttyGetSize(statePtr(), handle);
}

fn abiTtySetSize(handle: u64, cols: u32, rows: u32) callconv(win.win_cc) u32 {
    return proc_tty.ttySetSize(statePtr(), handle, cols, rows);
}

fn abiFdIsatty(handle: u32) callconv(win.win_cc) u32 {
    return proc_tty.fdIsatty(statePtr(), handle);
}

const SYSTEM_INFO_POLL_MS: u64 = 250;

fn armSystemInfoWait(s: *PalState, ov: *pal_abi.Overlapped) void {
    // Capture baseline hash when the first waiter arms so changes are relative to registration.
    var has_waiter = false;
    var cur = s.active_ops_head;
    while (cur) |existing| : (cur = existing.next) {
        if (existing.used and existing.kind == .system_info_wait) {
            has_waiter = true;
            break;
        }
    }
    if (!has_waiter or !s.has_system_info_hash) {
        s.system_info_hash = env_time.captureSystemContextHash(s);
        s.has_system_info_hash = true;
    }
    const op = mem.allocOp(s) orelse {
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    const now = if (s.p_get_tick_count64) |gtc| gtc() else 0;
    op.kind = .system_info_wait;
    op.guest_ov = ov;
    op.deadline_ms = now + SYSTEM_INFO_POLL_MS;
}

fn processSystemInfoTimers(s: *PalState, now: u64) bool {
    var due = false;
    var cur = s.active_ops_head;
    while (cur) |op| : (cur = op.next) {
        if (op.used and op.kind == .system_info_wait and op.deadline_ms <= now) {
            due = true;
            break;
        }
    }
    if (!due) return false;

    if (env_time.pollSystemContextChanged(s)) {
        cur = s.active_ops_head;
        while (cur) |op| {
            const nxt = op.next;
            if (op.used and op.kind == .system_info_wait) {
                const gov = op.guest_ov.?;
                mem.freeOp(s, op);
                mem.completeInline(gov, 0, 0, 0);
            }
            cur = nxt;
        }
        return true;
    }

    cur = s.active_ops_head;
    while (cur) |op| : (cur = op.next) {
        if (op.used and op.kind == .system_info_wait and op.deadline_ms <= now) {
            op.deadline_ms = now + SYSTEM_INFO_POLL_MS;
        }
    }
    return false;
}

fn abiSystemInfoWait(ov: *pal_abi.Overlapped) callconv(win.win_cc) void {
    armSystemInfoWait(statePtr(), ov);
}

const WATCH_STAGING_SIZE: usize = 16 * 1024;

fn writeWatchRescan(dst: []u8) usize {
    if (dst.len < @sizeOf(pal_abi.AbiWatchEvent)) return 0;
    const ev = pal_abi.AbiWatchEvent{
        .events = pal_abi.WATCH_EVENT_RESCAN,
        .cookie = 0,
        .path_len = 0,
        ._pad = 0,
    };
    @memcpy(dst[0..@sizeOf(pal_abi.AbiWatchEvent)], std.mem.asBytes(&ev));
    return @sizeOf(pal_abi.AbiWatchEvent);
}

fn mapWinNotifyAction(action: u32) u32 {
    return switch (action) {
        1 => pal_abi.WATCH_EVENT_CREATE, // FILE_ACTION_ADDED
        2 => pal_abi.WATCH_EVENT_REMOVE, // FILE_ACTION_REMOVED
        3 => pal_abi.WATCH_EVENT_MODIFY, // FILE_ACTION_MODIFIED
        4 => pal_abi.WATCH_EVENT_RENAME_FROM, // FILE_ACTION_RENAMED_OLD_NAME
        5 => pal_abi.WATCH_EVENT_RENAME_TO, // FILE_ACTION_RENAMED_NEW_NAME
        else => pal_abi.WATCH_EVENT_MODIFY,
    };
}

fn packWinWatchEvents(s: *PalState, src: []const u8, dst: []u8) usize {
    if (dst.len < @sizeOf(pal_abi.AbiWatchEvent)) return 0;
    if (src.len < 12) return writeWatchRescan(dst);

    var written: usize = 0;
    var off: usize = 0;
    while (off + 12 <= src.len) {
        const next_entry_off = std.mem.readInt(u32, src[off..][0..4], .little);
        const action = std.mem.readInt(u32, src[off + 4 ..][0..4], .little);
        const name_bytes = std.mem.readInt(u32, src[off + 8 ..][0..4], .little);
        if (off + 12 + name_bytes > src.len) break;

        const wlen: usize = name_bytes / 2;
        var wtmp: [512]u16 = undefined;
        const copy_w = @min(wlen, wtmp.len);
        for (0..copy_w) |i| {
            const bi = off + 12 + i * 2;
            wtmp[i] = std.mem.readInt(u16, src[bi..][0..2], .little);
        }
        var utf8_buf: [1024]u8 = undefined;
        const n = std.unicode.utf16LeToUtf8(&utf8_buf, wtmp[0..copy_w]) catch
            mem.wideToUtf8(s, &wtmp, @intCast(copy_w), &utf8_buf, utf8_buf.len);
        for (utf8_buf[0..n]) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
        const ev_bits = mapWinNotifyAction(action);

        // Coalesce into an already-written record with the same path.
        var merged = false;
        var scan: usize = 0;
        while (scan + @sizeOf(pal_abi.AbiWatchEvent) <= written) {
            var existing: pal_abi.AbiWatchEvent = undefined;
            @memcpy(std.mem.asBytes(&existing), dst[scan..][0..@sizeOf(pal_abi.AbiWatchEvent)]);
            const rec_size = (@sizeOf(pal_abi.AbiWatchEvent) + existing.path_len + 3) & ~@as(usize, 3);
            if (scan + rec_size > written) break;
            const existing_path = dst[scan + @sizeOf(pal_abi.AbiWatchEvent) ..][0..existing.path_len];
            if (std.mem.eql(u8, existing_path, utf8_buf[0..n])) {
                existing.events |= ev_bits;
                @memcpy(dst[scan..][0..@sizeOf(pal_abi.AbiWatchEvent)], std.mem.asBytes(&existing));
                merged = true;
                break;
            }
            scan += rec_size;
        }

        if (!merged) {
            const rec_size = (@sizeOf(pal_abi.AbiWatchEvent) + n + 3) & ~@as(usize, 3);
            if (written + rec_size > dst.len) {
                return if (written > 0) written else writeWatchRescan(dst);
            }
            const hdr = pal_abi.AbiWatchEvent{
                .events = ev_bits,
                .cookie = 0,
                .path_len = @intCast(n),
                ._pad = 0,
            };
            @memcpy(dst[written..][0..@sizeOf(pal_abi.AbiWatchEvent)], std.mem.asBytes(&hdr));
            if (n > 0) @memcpy(dst[written + @sizeOf(pal_abi.AbiWatchEvent) ..][0..n], utf8_buf[0..n]);
            const pad_start = written + @sizeOf(pal_abi.AbiWatchEvent) + n;
            const pad_end = written + rec_size;
            if (pad_end > pad_start) @memset(dst[pad_start..pad_end], 0);
            written += rec_size;
        }

        if (next_entry_off == 0) break;
        off += next_entry_off;
    }
    if (written == 0) return writeWatchRescan(dst);
    return written;
}

fn abiWatchRead(ov: *pal_abi.Overlapped, handle: u64, buf: [*]u8, len: usize) callconv(win.win_cc) void {
    const s = statePtr();
    if (len < @sizeOf(pal_abi.AbiWatchEvent)) {
        mem.completeInline(ov, pal_abi.ERROR_INVALID, 0, 0);
        return;
    }
    const he = mem.acquireHandle(s, handle) orelse {
        mem.completeInline(ov, pal_abi.ERROR_BADF, 0, 0);
        return;
    };
    if (!he.is_dir or he.dir_path_w == null) {
        mem.releaseHandle(s, he);
        mem.completeInline(ov, pal_abi.ERROR_NOTDIR, 0, 0);
        return;
    }
    const ReadDirChangesFn = *const fn (
        win.HANDLE,
        [*]u8,
        u32,
        i32,
        u32,
        ?*u32,
        *win.WinOverlapped,
        ?*anyopaque,
    ) callconv(win.win_cc) i32;
    const p_rdc = mem.resolveKernel32(s, "ReadDirectoryChangesW") orelse {
        mem.releaseHandle(s, he);
        mem.completeInline(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
        return;
    };
    const rdc: ReadDirChangesFn = @ptrCast(@alignCast(p_rdc));

    if (he.watch_handle == null) {
        const cf = s.p_create_file_w orelse {
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
            return;
        };
        const ci = s.p_create_iocp orelse {
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
            return;
        };
        const dir_pat = he.dir_path_w.?;
        var wlen: usize = 0;
        while (dir_pat[wlen] != 0) : (wlen += 1) {}
        var clean_len = wlen;
        if (clean_len >= 2 and dir_pat[clean_len - 1] == '*' and dir_pat[clean_len - 2] == '\\') {
            clean_len -= 2;
            if (clean_len == 2 and dir_pat[1] == ':') clean_len = 3; // keep "C:\"
        }
        var dir_w: [1024]u16 = undefined;
        if (clean_len == 0 or clean_len >= dir_w.len) {
            mem.releaseHandle(s, he);
            mem.completeInline(ov, pal_abi.ERROR_INVALID, 0, 0);
            return;
        }
        @memcpy(dir_w[0..clean_len], dir_pat[0..clean_len]);
        dir_w[clean_len] = 0;
        // FILE_LIST_DIRECTORY (0x0001), FILE_SHARE_READ|WRITE|DELETE (0x7), OPEN_EXISTING (3),
        // FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED (0x4200_0000)
        const wh = cf(@ptrCast(&dir_w), 0x0000_0001, 0x7, null, 3, 0x4200_0000, null);
        if (wh == null or wh == win.INVALID_HANDLE_VALUE) {
            const err = if (s.p_get_last_error) |gle| win.mapWinError(gle()) else pal_abi.ERROR_IO;
            mem.releaseHandle(s, he);
            mem.completeInline(ov, err, 0, 0);
            return;
        }
        if (ci(wh, s.iocp, 0, 0) == null) {
            const err = if (s.p_get_last_error) |gle| win.mapWinError(gle()) else pal_abi.ERROR_IO;
            if (s.p_close_handle) |ch| _ = ch(wh);
            mem.releaseHandle(s, he);
            mem.completeInline(ov, err, 0, 0);
            return;
        }
        he.watch_handle = wh;
    }

    const sb = allocStagingBuf(s, WATCH_STAGING_SIZE) orelse {
        mem.releaseHandle(s, he);
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    const op = mem.allocOp(s) orelse {
        freeStagingBuf(s, sb);
        mem.releaseHandle(s, he);
        mem.completeInline(ov, pal_abi.ERROR_NOMEM, 0, 0);
        return;
    };
    op.kind = .watch_read;
    op.guest_ov = ov;
    op.handle_token = handle;
    op.held_handle = he;
    op.buf = buf;
    op.len = len;
    op.staging_buf = sb;
    op.staging_len = WATCH_STAGING_SIZE;
    op.native_io = true;

    // FILE_NOTIFY_CHANGE_FILE_NAME | DIR_NAME | ATTRIBUTES | SIZE | LAST_WRITE | CREATION
    const notify_filter: u32 = 0x0000_0001 | 0x0000_0002 | 0x0000_0004 | 0x0000_0008 | 0x0000_0010 | 0x0000_0040;
    const ok = rdc(he.watch_handle, sb, @intCast(WATCH_STAGING_SIZE), 0, notify_filter, null, &op.win_ov, null);
    if (ok == 0) {
        const err = if (s.p_get_last_error) |gle| gle() else 1;
        if (err != 997) {
            mem.freeOp(s, op);
            freeStagingBuf(s, sb);
            mem.releaseHandle(s, he);
            mem.completeInline(ov, win.mapWinError(err), 0, 0);
        }
    }
}

fn initializeAbiTable(table: *pal_abi.PalAbiTable, wasm_bytes: ?[*]const u8, wasm_len: usize) void {
    initializeAbiTableWithPayloads(table, wasm_bytes, wasm_len, null, 0, null, 0);
}

fn initializeAbiTableWithPayloads(
    table: *pal_abi.PalAbiTable,
    wasm_bytes: ?[*]const u8,
    wasm_len: usize,
    kwemu_bytes: ?[*]const u8,
    kwemu_len: usize,
    node_bytes: ?[*]const u8,
    node_len: usize,
) void {
    table.* = .{
        .wasm_bytes = wasm_bytes,
        .wasm_len = wasm_len,
        .kwemu_bytes = kwemu_bytes,
        .kwemu_len = kwemu_len,
        .alloc_mem = abiAllocMem,
        .protect_mem = abiProtectMem,
        .free_mem = abiFreeMem,
        .flush_icache = abiFlushIcache,
        .host_panic = abiHostPanic,
        .rusticated_debug = abiRusticatedDebug,
        .process_exit = abiProcessExit,
        .get_time = abiGetTime,
        .get_random = abiGetRandom,
        .get_args = abiGetArgs,
        .get_env = abiGetEnv,
        .get_cwd = abiGetCwd,
        .set_cwd = abiSetCwd,
        .get_platform_info = abiGetPlatformInfo,
        .timer_set = abiTimerSet,
        .cancel = abiCancel,
        .read = abiRead,
        .write = abiWrite,
        .seek = abiSeek,
        .handle_truncate = abiHandleTruncate,
        .handle_close = abiHandleClose,
        .path_open = abiPathOpen,
        .dir_read = abiDirRead,
        .path_stat = abiPathStat,
        .path_link = abiPathLink,
        .path_symlink = abiPathSymlink,
        .path_readlink = abiPathReadlink,
        .path_chmod = abiPathChmod,
        .path_set_times = abiPathSetTimes,
        .path_remove = abiPathRemove,
        .path_mkdir = abiPathMkdir,
        .path_rename = abiPathRename,
        .net_open = abiNetOpen,
        .net_accept = abiNetAccept,
        .net_lookup = abiNetLookup,
        .net_cert_verify = abiNetCertVerify,
        .process_spawn = abiProcessSpawn,
        .process_pipe = abiProcessPipe,
        .process_wait = abiProcessWait,
        .process_signal = abiProcessSignal,
        .signal_wait = abiSignalWait,
        .tty_set_mode = abiTtySetMode,
        .tty_get_size = abiTtyGetSize,
        .tty_set_size = abiTtySetSize,
        .fd_isatty = abiFdIsatty,
        .system_info_wait = abiSystemInfoWait,
        .watch_read = abiWatchRead,
        .node_bytes = node_bytes,
        .node_len = node_len,
    };
}

// ─── PAL Entry & IOCP Event Loop ─────────────────────────────────────────────

fn initKernel32(s: *PalState) bool {
    const ll = s.host.load_library orelse return false;
    s.kernel32 = ll("kernel32.dll") orelse return false;
    s.p_get_std_handle = @ptrCast(@alignCast(mem.resolveKernel32(s, "GetStdHandle") orelse return false));
    s.p_read_file = @ptrCast(@alignCast(mem.resolveKernel32(s, "ReadFile") orelse return false));
    s.p_write_file = @ptrCast(@alignCast(mem.resolveKernel32(s, "WriteFile") orelse return false));
    s.p_get_current_process = @ptrCast(@alignCast(mem.resolveKernel32(s, "GetCurrentProcess") orelse return false));
    s.p_get_last_error = @ptrCast(@alignCast(mem.resolveKernel32(s, "GetLastError") orelse return false));
    s.p_flush_icache = @ptrCast(@alignCast(mem.resolveKernel32(s, "FlushInstructionCache") orelse return false));
    s.p_exit_process = @ptrCast(@alignCast(mem.resolveKernel32(s, "ExitProcess") orelse return false));
    s.p_virtual_alloc = @ptrCast(@alignCast(mem.resolveKernel32(s, "VirtualAlloc") orelse return false));
    s.p_virtual_protect = @ptrCast(@alignCast(mem.resolveKernel32(s, "VirtualProtect") orelse return false));
    s.p_virtual_free = @ptrCast(@alignCast(mem.resolveKernel32(s, "VirtualFree") orelse return false));
    s.p_close_handle = @ptrCast(@alignCast(mem.resolveKernel32(s, "CloseHandle") orelse return false));
    s.p_create_file_w = @ptrCast(@alignCast(mem.resolveKernel32(s, "CreateFileW") orelse return false));
    s.p_create_named_pipe_w = @ptrCast(@alignCast(mem.resolveKernel32(s, "CreateNamedPipeW") orelse return false));
    s.p_connect_named_pipe = @ptrCast(@alignCast(mem.resolveKernel32(s, "ConnectNamedPipe") orelse return false));
    s.p_cancel_io_ex = @ptrCast(@alignCast(mem.resolveKernel32(s, "CancelIoEx") orelse return false));
    s.p_get_overlapped_result = @ptrCast(@alignCast(mem.resolveKernel32(s, "GetOverlappedResult") orelse return false));
    s.p_cancel_sync_io = @ptrCast(@alignCast(mem.resolveKernel32(s, "CancelSynchronousIo") orelse return false));
    s.p_wait_single = @ptrCast(@alignCast(mem.resolveKernel32(s, "WaitForSingleObject") orelse return false));
    s.p_set_file_pointer_ex = @ptrCast(@alignCast(mem.resolveKernel32(s, "SetFilePointerEx") orelse return false));
    s.p_set_end_of_file = @ptrCast(@alignCast(mem.resolveKernel32(s, "SetEndOfFile") orelse return false));
    s.p_get_file_size_ex = @ptrCast(@alignCast(mem.resolveKernel32(s, "GetFileSizeEx") orelse return false));
    s.p_mb_to_wide = @ptrCast(@alignCast(mem.resolveKernel32(s, "MultiByteToWideChar") orelse return false));
    s.p_wide_to_mb = @ptrCast(@alignCast(mem.resolveKernel32(s, "WideCharToMultiByte") orelse return false));
    s.p_get_tick_count64 = @ptrCast(@alignCast(mem.resolveKernel32(s, "GetTickCount64") orelse return false));
    s.p_get_system_time_ft = @ptrCast(@alignCast(mem.resolveKernel32(s, "GetSystemTimePreciseAsFileTime") orelse mem.resolveKernel32(s, "GetSystemTimeAsFileTime") orelse return false));
    s.p_sleep = @ptrCast(@alignCast(mem.resolveKernel32(s, "Sleep") orelse return false));
    s.p_create_iocp = @ptrCast(@alignCast(mem.resolveKernel32(s, "CreateIoCompletionPort") orelse return false));
    s.p_get_queued_ex = @ptrCast(@alignCast(mem.resolveKernel32(s, "GetQueuedCompletionStatusEx") orelse return false));
    s.p_post_queued = @ptrCast(@alignCast(mem.resolveKernel32(s, "PostQueuedCompletionStatus") orelse return false));
    s.p_create_thread = @ptrCast(@alignCast(mem.resolveKernel32(s, "CreateThread") orelse return false));
    s.p_create_event_w = @ptrCast(@alignCast(mem.resolveKernel32(s, "CreateEventW")));
    s.p_set_event = @ptrCast(@alignCast(mem.resolveKernel32(s, "SetEvent")));
    if (mem.resolveKernel32(s, "RegisterWaitForSingleObject")) |p| s.p_register_wait = @ptrCast(@alignCast(p));
    if (mem.resolveKernel32(s, "UnregisterWaitEx")) |p| s.p_unregister_wait_ex = @ptrCast(@alignCast(p));
    if (mem.resolveKernel32(s, "QueryPerformanceCounter")) |p| s.p_qpc = @ptrCast(@alignCast(p));
    if (mem.resolveKernel32(s, "QueryPerformanceFrequency")) |p| {
        s.p_qpf = @ptrCast(@alignCast(p));
        var freq: i64 = 0;
        if (s.p_qpf.?(&freq) != 0 and freq > 0) {
            s.qpc_freq = @intCast(freq);
        }
    }
    s.p_get_file_type = @ptrCast(@alignCast(mem.resolveKernel32(s, "GetFileType") orelse return false));
    s.p_acquire_srw = @ptrCast(@alignCast(mem.resolveKernel32(s, "AcquireSRWLockExclusive")));
    s.p_release_srw = @ptrCast(@alignCast(mem.resolveKernel32(s, "ReleaseSRWLockExclusive")));
    s.p_get_proc_address = @ptrCast(@alignCast(mem.resolveKernel32(s, "GetProcAddress")));
    s.p_load_library_a = @ptrCast(@alignCast(mem.resolveKernel32(s, "LoadLibraryA")));
    s.p_heap_create = @ptrCast(@alignCast(mem.resolveKernel32(s, "HeapCreate")));
    s.p_heap_alloc = @ptrCast(@alignCast(mem.resolveKernel32(s, "HeapAlloc")));
    s.p_heap_realloc = @ptrCast(@alignCast(mem.resolveKernel32(s, "HeapReAlloc")));
    s.p_heap_free = @ptrCast(@alignCast(mem.resolveKernel32(s, "HeapFree")));
    if (s.p_heap_create) |hc| {
        s.pal_heap = hc(0, 64 * 1024, 0);
    }
    if (mem.resolveKernel32(s, "GetFileAttributesExW")) |p| s.p_get_file_attributes_ex_w = @ptrCast(@alignCast(p));
    if (mem.resolveKernel32(s, "GetFileAttributesW")) |p| s.p_get_file_attributes_w = @ptrCast(@alignCast(p));
    if (mem.resolveKernel32(s, "FindFirstFileW")) |p| s.p_find_first_file_w = @ptrCast(@alignCast(p));
    if (mem.resolveKernel32(s, "FindNextFileW")) |p| s.p_find_next_file_w = @ptrCast(@alignCast(p));
    if (mem.resolveKernel32(s, "FindClose")) |p| s.p_find_close = @ptrCast(@alignCast(p));
    if (mem.resolveKernel32(s, "CreateDirectoryW")) |p| s.p_create_directory_w = @ptrCast(@alignCast(p));
    if (mem.resolveKernel32(s, "RemoveDirectoryW")) |p| s.p_remove_directory_w = @ptrCast(@alignCast(p));
    if (mem.resolveKernel32(s, "DeleteFileW")) |p| s.p_delete_file_w = @ptrCast(@alignCast(p));
    if (mem.resolveKernel32(s, "MoveFileExW")) |p| s.p_move_file_ex_w = @ptrCast(@alignCast(p));
    if (mem.resolveKernel32(s, "CreateHardLinkW")) |p| s.p_create_hard_link_w = @ptrCast(@alignCast(p));
    if (mem.resolveKernel32(s, "CreateSymbolicLinkW")) |p| s.p_create_symbolic_link_w = @ptrCast(@alignCast(p));
    s.p_get_file_info_by_handle = mem.resolveKernel32(s, "GetFileInformationByHandle");
    s.p_set_file_time = mem.resolveKernel32(s, "SetFileTime");

    const gsh = s.p_get_std_handle.?;
    s.stdin_h = gsh(@bitCast(@as(i32, -10)));
    s.stdout_h = gsh(@bitCast(@as(i32, -11)));
    s.stderr_h = gsh(@bitCast(@as(i32, -12)));
    proc_tty.enableVtOutput(s);
    s.iocp = s.p_create_iocp.?(win.INVALID_HANDLE_VALUE, null, 0, 1);
    if (s.iocp == null) return false;

    if (s.p_acquire_srw != null and s.p_release_srw != null) {
        const p_csem = mem.resolveKernel32(s, "CreateSemaphoreW");
        const p_rsem = mem.resolveKernel32(s, "ReleaseSemaphore");
        if (p_csem != null and p_rsem != null) {
            const CreateSemFn = *const fn (?*anyopaque, i32, i32, ?[*:0]const u16) callconv(win.win_cc) win.HANDLE;
            const csem: CreateSemFn = @ptrCast(@alignCast(p_csem.?));
            const va = s.p_virtual_alloc.?;
            const slots_to_init = [_]*?*worker_pool.WinWorkerPool{ &s.pool_ptr, &s.net_pool_ptr };
            for (slots_to_init) |target_slot| {
                const sem = csem(null, 0, 0x7fff_ffff, null);
                if (sem != null) {
                    if (va(null, pageAlign(@sizeOf(worker_pool.WinWorkerPool)), 0x3000, 0x04)) |pmem| {
                        const pool: *worker_pool.WinWorkerPool = @ptrCast(@alignCast(pmem));
                        pool.* = .{};
                        pool.semaphore = sem;
                        pool.ctx = s;
                        pool.exec_fn = executeWinWorkItem;
                        pool.post_fn = postWinWorkDone;
                        pool.p_acquire_srw = s.p_acquire_srw;
                        pool.p_release_srw = s.p_release_srw;
                        pool.p_release_sem = @ptrCast(@alignCast(p_rsem.?));
                        pool.p_wait_single = s.p_wait_single;
                        pool.p_create_thread = s.p_create_thread;
                        pool.p_close_handle = s.p_close_handle;
                        pool.p_get_tick_count64 = s.p_get_tick_count64;
                        pool.p_qpc = s.p_qpc;
                        pool.qpc_freq = s.qpc_freq;
                        pool.pal_heap = s.pal_heap;
                        pool.p_heap_alloc = s.p_heap_alloc;
                        pool.p_heap_free = s.p_heap_free;
                        pool.p_virtual_alloc = s.p_virtual_alloc;
                        pool.p_virtual_free = s.p_virtual_free;
                        target_slot.* = pool;
                    }
                }
            }
        }
    }
    return true;
}

pub fn windowsPlatformMain() callconv(win.win_cc) i32 {
    const s = statePtr();
    s.* = .{};
    s.host = hostPtr().*;
    if (!initKernel32(s)) return 10;

    // Pick up optional ReloadSharedHeader if entered via in-process PAL reload.
    if (!builtin.is_test) {
        const r_hdr: *pal_abi.ReloadSharedHeader = @ptrCast(@alignCast(sliceOrigin() - pal_abi.PREFIX_ABI_OFFSET + pal_abi.RELOAD_HEADER_OFFSET));
        if (r_hdr.magic == pal_abi.RELOAD_MAGIC and r_hdr.version == 1) {
            s.reload_state_ptr = @constCast(r_hdr.parked_state_ptr);
            s.reload_state_len = r_hdr.parked_state_len;
            r_hdr.magic = 0;
        }
    }

    const runtime_ptr = s.host.runtime_slice orelse return 11;
    const runtime_len = s.host.runtime_slice_size;
    if (runtime_len == 0 or s.host.wasm_payload == null or s.host.wasm_payload_size == 0) return 12;

    const va = s.p_virtual_alloc.?;
    const vp = s.p_virtual_protect.?;
    const code_aligned = pageAlign(runtime_len);
    const total_size = pal_abi.PREFIX_ABI_OFFSET + code_aligned;
    const mem_base = va(null, total_size, 0x3000, 0x04) orelse return 13; // PAGE_READWRITE
    s.rt_mem_base = mem_base;
    s.rt_mem_size = total_size;

    const table: *pal_abi.PalAbiTable = @ptrCast(@alignCast(mem_base));
    initializeAbiTableWithPayloads(
        table,
        s.host.wasm_payload,
        s.host.wasm_payload_size,
        s.host.kwemu_payload,
        s.host.kwemu_payload_size,
        s.host.node_payload,
        s.host.node_payload_size,
    );

    const code_ptr = mem_base + pal_abi.PREFIX_ABI_OFFSET;
    @memcpy(code_ptr[0..runtime_len], runtime_ptr[0..runtime_len]);
    var old_prot: u32 = 0;
    if (vp(code_ptr, code_aligned, 0x20, &old_prot) == 0) return 14; // PAGE_EXECUTE_READ
    abiFlushIcache(code_ptr, runtime_len);

    const rt_hdr: *RuntimeSharedHeader = @ptrCast(@alignCast(code_ptr - 0x0400));
    s.rt_header_addr = @intFromPtr(rt_hdr);
    if (mem.resolveKernel32(s, "AddVectoredExceptionHandler")) |p_aveh| {
        const AddVehFn = *const fn (u32, *const fn (*std.os.windows.EXCEPTION_POINTERS) callconv(win.win_cc) c_long) callconv(win.win_cc) ?*anyopaque;
        const aveh: AddVehFn = @ptrCast(@alignCast(p_aveh));
        if (aveh(1, &guardVehHandler)) |vh| {
            s.veh_handle = vh;
            rt_hdr.guard_fault_ready = 1;
        }
    }

    const RuntimeEntry = *const fn () callconv(win.win_cc) void;
    const entry: RuntimeEntry = @ptrCast(@alignCast(code_ptr));

    const prof_opt = profileHeader();
    const prof_enabled = if (prof_opt) |p| p.magic == PROFILE_MAGIC else false;
    if (prof_enabled) {
        const p = prof_opt.?;
        @atomicStore(u64, &p.runtime_code_base, @intFromPtr(code_ptr), .release);
        @atomicStore(u64, &p.runtime_code_size, runtime_len, .release);
    }

    while (true) {
        if (prof_enabled) {
            const p = prof_opt.?;
            const t0 = fileTimeNowUs(s);
            entry();
            const t1 = fileTimeNowUs(s);
            const dt_us: u64 = if (t1 > t0) t1 - t0 else 0;
            const tc = p.tick_count + 1;
            @atomicStore(u64, &p.tick_count, tc, .release);
            if (tc == 1) {
                p.first_entry_us = dt_us;
            } else {
                p.total_entry_us += dt_us;
                if (dt_us > p.max_tick_us) p.max_tick_us = dt_us;
                if (dt_us >= 5000) p.slow_ticks_5ms += 1;
            }
        } else {
            entry();
        }
        if (s.reload_pending) break;
        if (s.pending_count == 0) break;

        // Compute earliest timer / system-info poll deadline
        const now = if (s.p_get_tick_count64) |gtc| gtc() else 0;
        var timeout_ms: u32 = 0xffff_ffff;
        var fired_timer = processSystemInfoTimers(s, now);
        var cur_op = s.active_ops_head;
        while (cur_op) |op| {
            const nxt_op = op.next;
            if (op.used and (op.kind == .timer or op.kind == .system_info_wait)) {
                if (op.kind == .timer and op.deadline_ms <= now) {
                    const gov = op.guest_ov.?;
                    mem.freeOp(s, op);
                    mem.completeInline(gov, 0, 0, 0);
                    fired_timer = true;
                } else if (op.deadline_ms > now) {
                    const rem: u32 = @intCast(@min(op.deadline_ms - now, 0xffff_fffe));
                    if (rem < timeout_ms) timeout_ms = rem;
                }
            }
            cur_op = nxt_op;
        }
        if (fired_timer) continue;

        var entries: [32]win.OverlappedEntry = @splat(.{});
        var removed: u32 = 0;
        if (s.p_get_queued_ex.?(s.iocp, &entries, entries.len, &removed, timeout_ms, 0) != 0) {
            for (entries[0..removed]) |e| {
                const win_ov = e.overlapped orelse continue;
                var matched_op: ?*mem.PendingOp = null;
                var scan_op = s.active_ops_head;
                while (scan_op) |candidate| {
                    if (@intFromPtr(&candidate.win_ov) == @intFromPtr(win_ov)) {
                        matched_op = candidate;
                        break;
                    }
                    scan_op = candidate.next;
                }
                const op = matched_op orelse continue;
                if (!op.used) continue;

                var transferred = e.bytes_transferred;
                const held_he = op.held_handle;
                if (op.native_io) {
                    const he_opt = held_he orelse mem.findHandle(s, op.handle_token);
                    if (he_opt) |he| {
                        const io_h: win.HANDLE = if (op.kind == .watch_read)
                            he.watch_handle
                        else if (he.is_pty)
                            (if (op.kind == .read) he.pty_read else he.pty_write)
                        else
                            he.handle;
                        var actual: u32 = 0;
                        if (s.p_get_overlapped_result.?(io_h, &op.win_ov, &actual, 0) != 0) {
                            op.win_error = 0;
                            transferred = actual;
                        } else {
                            const err = s.p_get_last_error.?();
                            if ((op.kind == .read or op.kind == .sock_recv) and (err == 38 or err == 109 or err == 232)) {
                                op.win_error = 0;
                                transferred = 0;
                            } else if (op.kind == .watch_read and err == 1022) {
                                // ERROR_NOTIFY_ENUM_DIR -> emit WATCH_EVENT_RESCAN
                                op.win_error = 0;
                                transferred = 0;
                            } else {
                                op.win_error = win.mapWinError(err);
                            }
                        }
                    } else if (op.kind != .pipe_connect) {
                        op.win_error = pal_abi.ERROR_BADF;
                    }
                }

                const canceled = @atomicLoad(bool, &op.canceled, .acquire);
                const kind = op.kind;
                const wkind = op.work_kind;
                const res_ov = op.res_ov;
                const guest_ov = op.guest_ov;
                const guest_buf = op.buf;
                const guest_len = op.len;
                const staging_buf = op.staging_buf;
                const staging_len = op.staging_len;
                const raw_sock = if (kind == .accept and op.file_offset != 0) op.file_offset else op.win_ov.internal_high;
                const worker_handle = op.worker_handle;
                const wait_reg_handle = op.wait_reg_handle;
                if (op.advance_seq and !canceled) {
                    if (held_he orelse mem.findHandle(s, op.handle_token)) |he| {
                        if (op.append_write and op.win_error == 0) {
                            var end_offset: i64 = 0;
                            if (s.p_get_file_size_ex.?(he.handle, &end_offset) == 0) {
                                op.win_error = win.mapWinError(s.p_get_last_error.?());
                            } else {
                                he.seq_pos = @intCast(@max(end_offset, 0));
                            }
                        } else {
                            he.seq_pos = op.file_offset + transferred;
                        }
                    }
                }
                const completion_error = op.win_error;
                const listen_sock = op.sock_fd;
                const result_ext = if (kind == .proc_wait) op.win_ov.internal_high else transferred;
                mem.freeOp(s, op);
                if (wait_reg_handle != null) {
                    if (s.p_unregister_wait_ex) |unreg| _ = unreg(wait_reg_handle, null);
                }
                if (worker_handle != null) {
                    if (s.p_close_handle) |ch| _ = ch(worker_handle);
                }
                if (held_he) |he| {
                    mem.releaseHandle(s, he);
                }

                if (canceled) {
                    freeStagingBuf(s, staging_buf);
                    if (kind == .worker_op and (wkind == .path_open or wkind == .net_open) and res_ov.@"error" == 0 and res_ov.result_ext >= 3) {
                        abiHandleClose(res_ov.result_ext);
                    } else if (kind == .accept) {
                        if (mem.resolveDll(s, &s.ws2_32, "ws2_32.dll", "closesocket")) |p_cs| {
                            const CloseSockFn = *const fn (usize) callconv(win.win_cc) i32;
                            const cs: CloseSockFn = @ptrCast(@alignCast(p_cs));
                            _ = cs(raw_sock);
                        }
                    }
                    continue;
                }
                var watch_written: usize = 0;
                if (staging_buf) |sb| {
                    if (guest_buf) |gb| {
                        if (kind == .watch_read and completion_error == 0) {
                            const raw_n = @min(@as(usize, transferred), staging_len);
                            watch_written = packWinWatchEvents(s, sb[0..raw_n], gb[0..guest_len]);
                        } else if ((kind == .read or kind == .sock_recv) and completion_error == 0) {
                            const copy_n = @min(@as(usize, transferred), @min(guest_len, staging_len));
                            if (copy_n > 0) @memcpy(gb[0..copy_n], sb[0..copy_n]);
                        } else if (kind == .worker_op and wkind == .net_lookup and res_ov.@"error" == 0) {
                            const copy_n = @min(guest_len, staging_len);
                            if (copy_n > 0) @memcpy(gb[0..copy_n], sb[0..copy_n]);
                        }
                    }
                    freeStagingBuf(s, sb);
                }
                if (guest_ov == null or kind == .pipe_connect) continue;
                const gov = guest_ov.?;
                if (kind == .watch_read) {
                    mem.completeInline(gov, completion_error, 0, watch_written);
                } else if (kind == .worker_op) {
                    mem.completeInline(gov, res_ov.@"error", res_ov.continued, res_ov.result_ext);
                } else if (kind == .accept) {
                    if (completion_error != 0) {
                        if (mem.resolveDll(s, &s.ws2_32, "ws2_32.dll", "closesocket")) |p_cs| {
                            const CloseSockFn = *const fn (usize) callconv(win.win_cc) i32;
                            const cs: CloseSockFn = @ptrCast(@alignCast(p_cs));
                            _ = cs(raw_sock);
                        }
                        mem.completeInline(gov, completion_error, 0, 0);
                    } else if (mem.allocHandle(s)) |cli_he| {
                        if (mem.resolveDll(s, &s.ws2_32, "ws2_32.dll", "setsockopt")) |p_sso| {
                            const SetSockOptFn = *const fn (usize, i32, i32, *const usize, i32) callconv(win.win_cc) i32;
                            const sso: SetSockOptFn = @ptrCast(@alignCast(p_sso));
                            var ls = listen_sock;
                            _ = sso(raw_sock, 0xffff, 0x700B, &ls, @sizeOf(usize)); // SOL_SOCKET, SO_UPDATE_ACCEPT_CONTEXT
                        }
                        cli_he.handle = @ptrFromInt(raw_sock);
                        cli_he.is_socket = true;
                        if (s.p_create_iocp) |ciocp| {
                            cli_he.is_overlapped = ciocp(@ptrFromInt(raw_sock), s.iocp, 0, 0) != null;
                        }
                        mem.completeInline(gov, 0, 0, cli_he.token);
                    } else {
                        if (mem.resolveDll(s, &s.ws2_32, "ws2_32.dll", "closesocket")) |p_cs| {
                            const CloseSockFn = *const fn (usize) callconv(win.win_cc) i32;
                            const cs: CloseSockFn = @ptrCast(@alignCast(p_cs));
                            _ = cs(raw_sock);
                        }
                        mem.completeInline(gov, pal_abi.ERROR_NOMEM, 0, 0);
                    }
                } else {
                    mem.completeInline(gov, completion_error, 0, result_ext);
                }
            }
        }
    }
    if (s.reload_pending) {
        executeWindowsReload(s);
    }
    return 0;
}

comptime {
    if (@sizeOf(PalState) > pal_abi.PREFIX_GLOBALS_OFFSET) {
        @compileError("PalState exceeds PREFIX_GLOBALS_OFFSET (64 KiB)");
    }
    if (!builtin.is_test) {
        @export(&windowsPlatformMain, .{ .name = "windows_platform_main" });
        switch (builtin.cpu.arch) {
            .x86_64 => asm (
                \\.section .text.windows_platform_entry,"ax"
                \\.globl windows_platform_entry
                \\windows_platform_entry:
                \\jmp windows_platform_main
            ),
            .aarch64 => asm (
                \\.section .text.windows_platform_entry,"ax"
                \\.globl windows_platform_entry
                \\windows_platform_entry:
                \\b windows_platform_main
            ),
            else => @compileError("Unsupported arch"),
        }
        const Intrinsics = struct {
            fn _memcpy(dest: [*]u8, src: [*]const u8, len: usize) callconv(.c) [*]u8 {
                for (0..len) |i| dest[i] = src[i];
                return dest;
            }
            fn _memset(dest: [*]u8, value: c_int, len: usize) callconv(.c) [*]u8 {
                const b: u8 = @truncate(@as(c_uint, @bitCast(value)));
                for (0..len) |i| dest[i] = b;
                return dest;
            }
            fn _memmove(dest: [*]u8, src: [*]const u8, len: usize) callconv(.c) [*]u8 {
                const d = @intFromPtr(dest);
                const s = @intFromPtr(src);
                if (d <= s or d >= s + len) {
                    for (0..len) |i| dest[i] = src[i];
                } else {
                    var i = len;
                    while (i > 0) {
                        i -= 1;
                        dest[i] = src[i];
                    }
                }
                return dest;
            }
            fn _memcmp(left: [*]const u8, right: [*]const u8, len: usize) callconv(.c) c_int {
                for (0..len) |i| {
                    if (left[i] != right[i]) return @as(c_int, left[i]) - @as(c_int, right[i]);
                }
                return 0;
            }
            fn _strlen(str: [*:0]const u8) callconv(.c) usize {
                var i: usize = 0;
                while (str[i] != 0) : (i += 1) {}
                return i;
            }
        };
        @export(&Intrinsics._memcpy, .{ .name = "memcpy" });
        @export(&Intrinsics._memset, .{ .name = "memset" });
        @export(&Intrinsics._memmove, .{ .name = "memmove" });
        @export(&Intrinsics._memcmp, .{ .name = "memcmp" });
        @export(&Intrinsics._memcmp, .{ .name = "bcmp" });
        @export(&Intrinsics._strlen, .{ .name = "strlen" });
    }
}

test "windows PAL state and error mapping" {
    try std.testing.expectEqual(pal_abi.ERROR_NOENT, win.mapWinError(2));
    try std.testing.expectEqual(pal_abi.ERROR_CANCELED, win.mapWinError(995));
    try std.testing.expectEqual(@as(usize, 96), @sizeOf(win.WindowsPlatformHost));
}

test "Windows PAL maps native status and errno classes" {
    const Case = struct { native: u32, expected: u32 };
    const cases = [_]Case{
        .{ .native = 0, .expected = 0 },
        .{ .native = 2, .expected = pal_abi.ERROR_NOENT },
        .{ .native = 3, .expected = pal_abi.ERROR_NOENT },
        .{ .native = 5, .expected = pal_abi.ERROR_ACCES },
        .{ .native = 6, .expected = pal_abi.ERROR_BADF },
        .{ .native = 8, .expected = pal_abi.ERROR_NOMEM },
        .{ .native = 14, .expected = pal_abi.ERROR_NOMEM },
        .{ .native = 32, .expected = pal_abi.ERROR_EXIST },
        .{ .native = 33, .expected = pal_abi.ERROR_EXIST },
        .{ .native = 80, .expected = pal_abi.ERROR_EXIST },
        .{ .native = 87, .expected = pal_abi.ERROR_INVALID },
        .{ .native = 123, .expected = pal_abi.ERROR_INVALID },
        .{ .native = 131, .expected = pal_abi.ERROR_INVALID },
        .{ .native = 161, .expected = pal_abi.ERROR_INVALID },
        .{ .native = 109, .expected = pal_abi.ERROR_PIPE },
        .{ .native = 232, .expected = pal_abi.ERROR_PIPE },
        .{ .native = 145, .expected = pal_abi.ERROR_ISDIR },
        .{ .native = 267, .expected = pal_abi.ERROR_NOTDIR },
        .{ .native = 995, .expected = pal_abi.ERROR_CANCELED },
        .{ .native = 997, .expected = pal_abi.ERROR_AGAIN },
        .{ .native = 10035, .expected = pal_abi.ERROR_AGAIN },
        .{ .native = 10060, .expected = pal_abi.ERROR_TIMEDOUT },
        .{ .native = 10061, .expected = pal_abi.ERROR_CONNREFUSED },
        .{ .native = 12345, .expected = pal_abi.ERROR_IO },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, win.mapWinError(case.native));
    }
}

fn testAbiSystemTime(out: *win.FileTime) callconv(win.win_cc) void {
    out.* = .{ .low = 0x9f7b_7600, .high = 0x01dc_0000 };
}

test "Windows ABI table dispatches argument, time, and platform handlers" {
    const args = [_][*:0]const u8{ "C:\\app.exe", "--native-abi" };
    var state: PalState = .{};
    state.host.argv = &args;
    state.host.argc = args.len;
    state.p_get_system_time_ft = testAbiSystemTime;
    test_state = &state;
    defer test_state = null;

    var table: pal_abi.PalAbiTable = undefined;
    initializeAbiTable(&table, null, 0);

    var arg_buf: [24]u8 = undefined;
    const arg_result = table.get_args(&arg_buf, arg_buf.len);
    try std.testing.expectEqual(@as(u32, 2), @as(u32, @truncate(arg_result >> 32)));
    try std.testing.expectEqual(@as(u32, arg_buf.len), @as(u32, @truncate(arg_result)));
    try std.testing.expectEqualSlices(u8, "C:\\app.exe\x00--native-abi\x00", &arg_buf);

    const raw_time: u64 = (@as(u64, 0x01dc_0000) << 32) | 0x9f7b_7600;
    const expected_time = win.fileTimeToUnixNs(.{
        .low = @truncate(raw_time),
        .high = @truncate(raw_time >> 32),
    });
    try std.testing.expectEqual(@as(u64, @intCast(expected_time)), table.get_time());

    var platform: pal_abi.AbiPlatformInfo = .{};
    try std.testing.expectEqual(
        @as(u32, 0),
        table.get_platform_info(@ptrCast(&platform), @sizeOf(pal_abi.AbiPlatformInfo)),
    );
    try std.testing.expectEqual(pal_abi.OS_KIND_WINDOWS, platform.os_kind);
    try std.testing.expectEqual(@as(u8, '\\'), platform.path_separator);
    try std.testing.expectEqualSlices(u8, "windows", platform.os_name[0..7]);
}

test "Windows ABI table dispatches filesystem state and input validation" {
    var state: PalState = .{};
    const handle = mem.allocHandle(&state).?;
    handle.seq_pos = 10;
    test_state = &state;
    defer test_state = null;

    var table: pal_abi.PalAbiTable = undefined;
    initializeAbiTable(&table, null, 0);

    var ov: pal_abi.Overlapped = .{};
    table.seek(&ov, handle.token, 5, 1);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(@as(u32, 0), ov.@"error");
    try std.testing.expectEqual(@as(u64, 15), ov.result_ext);
    try std.testing.expectEqual(@as(u64, 15), handle.seq_pos);

    ov = .{};
    table.seek(&ov, handle.token, -20, 1);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_INVALID, ov.@"error");
    try std.testing.expectEqual(@as(u64, 15), handle.seq_pos);

    ov = .{ .flags = pal_abi.READ_FLAG_POSITIONAL };
    var read_buf: [1]u8 = .{0};
    table.read(&ov, 0xffff, &read_buf, read_buf.len);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_BADF, ov.@"error");
    try std.testing.expectEqual(@as(u64, 0), ov.continued);
    try std.testing.expectEqual(@as(u64, 0), ov.result_ext);

    ov = .{};
    var stat_buf: [1]u8 = .{0};
    table.path_stat(&ov, "missing", 7, 0, &stat_buf, stat_buf.len);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_INVALID, ov.@"error");
}

test "Windows ABI table cancellation completes an outstanding timer" {
    var state: PalState = .{};
    test_state = &state;
    defer test_state = null;

    var table: pal_abi.PalAbiTable = undefined;
    initializeAbiTable(&table, null, 0);

    var ov: pal_abi.Overlapped = .{};
    table.timer_set(&ov, 10);
    try std.testing.expectEqual(@as(usize, 1), state.pending_count);
    try std.testing.expectEqual(@as(u32, 0), ov.flags);

    table.cancel(&ov);
    try std.testing.expectEqual(@as(usize, 0), state.pending_count);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_CANCELED, ov.@"error");
    try std.testing.expectEqual(@as(u64, 0), ov.continued);
    try std.testing.expectEqual(@as(u64, 0), ov.result_ext);
}

test "Windows ABI table completes invalid handle operations" {
    var state: PalState = .{};
    test_state = &state;
    defer test_state = null;

    var table: pal_abi.PalAbiTable = undefined;
    initializeAbiTable(&table, null, 0);

    var ov: pal_abi.Overlapped = .{};
    var buf: [1]u8 = .{0};
    table.read(&ov, 0xffff, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_BADF, ov.@"error");

    ov = .{};
    table.write(&ov, 0xffff, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_BADF, ov.@"error");

    ov = .{};
    table.seek(&ov, 0xffff, 0, 0);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_BADF, ov.@"error");

    ov = .{};
    table.handle_truncate(&ov, 0xffff, 0);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_BADF, ov.@"error");

    table.handle_close(0xffff);

    ov = .{};
    table.dir_read(&ov, 0xffff, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_BADF, ov.@"error");

    ov = .{};
    table.net_accept(&ov, 0xffff);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_BADF, ov.@"error");

    ov = .{};
    table.process_wait(&ov, 0xffff);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_BADF, ov.@"error");
}

test "Windows ABI table returns explicit unsupported statuses" {
    var state: PalState = .{};
    test_state = &state;
    defer test_state = null;

    var table: pal_abi.PalAbiTable = undefined;
    initializeAbiTable(&table, null, 0);

    var ov: pal_abi.Overlapped = .{};
    var empty: [0]u8 = .{};
    table.net_open(&ov, "", 0, 0, 0);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_UNSUPPORTED, ov.@"error");

    ov = .{};
    table.net_lookup(&ov, "", 0, &empty, 0);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_UNSUPPORTED, ov.@"error");

    ov = .{};
    table.net_cert_verify(&ov, "", 0, "", 0);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_INVALID, ov.@"error");

    ov = .{};
    table.process_spawn(&ov, "", 0);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_UNSUPPORTED, ov.@"error");

    ov = .{};
    table.signal_wait(&ov, 0);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_INVALID, ov.@"error");
}

test "Windows ABI table preserves TTY fallback behavior" {
    var state: PalState = .{};
    test_state = &state;
    defer test_state = null;

    var table: pal_abi.PalAbiTable = undefined;
    initializeAbiTable(&table, null, 0);

    try std.testing.expectEqual(@as(u32, (80 << 16) | 24), table.tty_get_size(3));
    try std.testing.expectEqual(pal_abi.ERROR_NOTTY, table.tty_set_size(1, 120, 40));
    try std.testing.expectEqual(@as(u32, 0), table.fd_isatty(3));
    table.tty_set_mode(3, 1);
    table.process_signal(0xffff, 15);
}

test "Windows ABI table get_args validates capacities and preserves bounded writes" {
    var state: PalState = .{};
    state.host.argv = null;
    state.host.argc = 0;
    test_state = &state;
    defer test_state = null;

    var table: pal_abi.PalAbiTable = undefined;
    initializeAbiTable(&table, null, 0);

    var out: [16]u8 = @splat(0xcc);

    // Missing argv is distinct from an explicitly empty argument vector.
    var result = table.get_args(&out, out.len);
    try std.testing.expectEqual(@as(u64, 0), result);
    try std.testing.expectEqual(@as(u8, 0xcc), out[0]);

    const no_args = [_][*:0]const u8{};
    state.host.argv = &no_args;
    state.host.argc = no_args.len;
    result = table.get_args(&out, out.len);
    try std.testing.expectEqual(@as(u64, 0), result);
    try std.testing.expectEqual(@as(u8, 0xcc), out[0]);

    const one = [_][*:0]const u8{"app"};
    state.host.argv = &one;
    state.host.argc = one.len;
    result = table.get_args(&out, 4);
    try std.testing.expectEqual(@as(u32, 1), @as(u32, @truncate(result >> 32)));
    try std.testing.expectEqual(@as(u32, 4), @as(u32, @truncate(result)));
    try std.testing.expectEqualSlices(u8, "app\x00", out[0..4]);

    @memset(&out, 0xcc);
    result = table.get_args(&out, 3);
    try std.testing.expectEqual(@as(u32, 4), @as(u32, @truncate(result)));
    try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0xcc)), &out);

    const two = [_][*:0]const u8{ "a", "bc" };
    state.host.argv = &two;
    state.host.argc = two.len;
    result = table.get_args(&out, 5);
    try std.testing.expectEqual(@as(u32, 2), @as(u32, @truncate(result >> 32)));
    try std.testing.expectEqualSlices(u8, "a\x00bc\x00", out[0..5]);

    const with_empty = [_][*:0]const u8{ "a", "" };
    state.host.argv = &with_empty;
    state.host.argc = with_empty.len;
    @memset(&out, 0xcc);
    result = table.get_args(&out, 2);
    try std.testing.expectEqual(@as(u32, 3), @as(u32, @truncate(result)));
    try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0xcc)), &out);

    const empty_edges = [_][*:0]const u8{ "", "x", "" };
    state.host.argv = &empty_edges;
    state.host.argc = empty_edges.len;
    result = table.get_args(&out, 4);
    try std.testing.expectEqual(@as(u32, 3), @as(u32, @truncate(result >> 32)));
    try std.testing.expectEqualSlices(u8, "\x00x\x00\x00", out[0..4]);

    const cap_zero = [_][*:0]const u8{"x"};
    state.host.argv = &cap_zero;
    state.host.argc = cap_zero.len;
    @memset(&out, 0xcc);
    result = table.get_args(&out, 0);
    try std.testing.expectEqual(@as(u32, 2), @as(u32, @truncate(result)));
    try std.testing.expectEqual(@as(u8, 0xcc), out[0]);

    const utf8 = [_][*:0]const u8{"caf\xc3\xa9"};
    state.host.argv = &utf8;
    state.host.argc = utf8.len;
    result = table.get_args(&out, 6);
    try std.testing.expectEqual(@as(u32, 6), @as(u32, @truncate(result)));
    try std.testing.expectEqualSlices(u8, "caf\xc3\xa9\x00", out[0..6]);
    try std.testing.expectEqual(@as(u8, 0xcc), out[6]);

    const larger = [_][*:0]const u8{"z"};
    state.host.argv = &larger;
    state.host.argc = larger.len;
    @memset(&out, 0xcc);
    result = table.get_args(&out, out.len);
    try std.testing.expectEqual(@as(u32, 2), @as(u32, @truncate(result)));
    try std.testing.expectEqualSlices(u8, "z\x00", out[0..2]);
    try std.testing.expectEqualSlices(u8, &@as([14]u8, @splat(0xcc)), out[2..]);
}

test "Windows ABI table bounds platform info output" {
    var state: PalState = .{};
    test_state = &state;
    defer test_state = null;

    var table: pal_abi.PalAbiTable = undefined;
    initializeAbiTable(&table, null, 0);

    const size = @sizeOf(pal_abi.AbiPlatformInfo);
    var storage: [@sizeOf(pal_abi.AbiPlatformInfo) + 4]u8 align(@alignOf(pal_abi.AbiPlatformInfo)) = @splat(0xcc);
    for ([_]usize{ 0, 1, size - 1 }) |cap| {
        try std.testing.expectEqual(pal_abi.ERROR_INVALID, table.get_platform_info(&storage, cap));
        try std.testing.expectEqualSlices(u8, &@as([@sizeOf(pal_abi.AbiPlatformInfo) + 4]u8, @splat(0xcc)), &storage);
    }

    try std.testing.expectEqual(@as(u32, 0), table.get_platform_info(&storage, size));
    const info: *const pal_abi.AbiPlatformInfo = @ptrCast(@alignCast(&storage));
    try std.testing.expectEqual(pal_abi.OS_KIND_WINDOWS, info.os_kind);
    try std.testing.expectEqual(@as(u8, '\\'), info.path_separator);
    try std.testing.expectEqualSlices(u8, "windows", info.os_name[0..7]);

    @memset(&storage, 0xcc);
    try std.testing.expectEqual(@as(u32, 0), table.get_platform_info(&storage, storage.len));
    try std.testing.expectEqualSlices(u8, &@as([4]u8, @splat(0xcc)), storage[size..]);
}

var test_virtual_alloc_size: usize = 0;
var test_virtual_alloc_protection: u32 = 0;
var test_virtual_alloc_success = true;
var test_virtual_alloc_calls: usize = 0;
var test_virtual_protect_size: usize = 0;
var test_virtual_protect_protection: u32 = 0;
var test_virtual_protect_success = true;
var test_virtual_protect_calls: usize = 0;
var test_memory_storage: [8192]u8 align(4096) = undefined;

fn testVirtualAlloc(_: ?*anyopaque, size: usize, _: u32, protection: u32) callconv(win.win_cc) ?[*]u8 {
    test_virtual_alloc_calls += 1;
    test_virtual_alloc_size = size;
    test_virtual_alloc_protection = protection;
    return if (test_virtual_alloc_success) test_memory_storage[0..].ptr else null;
}

fn testVirtualProtect(_: ?*anyopaque, size: usize, protection: u32, old: *u32) callconv(win.win_cc) i32 {
    test_virtual_protect_calls += 1;
    test_virtual_protect_size = size;
    test_virtual_protect_protection = protection;
    old.* = 0x40;
    return @intFromBool(test_virtual_protect_success);
}

test "Windows ABI table alloc_mem rounds page sizes and selects protection" {
    var state: PalState = .{};
    state.p_virtual_alloc = testVirtualAlloc;
    test_state = &state;
    defer test_state = null;

    var table: pal_abi.PalAbiTable = undefined;
    initializeAbiTable(&table, null, 0);

    const Case = struct { size: usize, flags: u32, rounded: usize, protection: u32 };
    const cases = [_]Case{
        .{ .size = 0, .flags = 0, .rounded = 4096, .protection = 0x04 },
        .{ .size = 1, .flags = 0, .rounded = 4096, .protection = 0x04 },
        .{ .size = 4095, .flags = 0, .rounded = 4096, .protection = 0x04 },
        .{ .size = 4096, .flags = 0, .rounded = 4096, .protection = 0x04 },
        .{ .size = 4097, .flags = 0, .rounded = 8192, .protection = 0x04 },
        .{ .size = 8191, .flags = 0, .rounded = 8192, .protection = 0x04 },
        .{ .size = 8192, .flags = 0, .rounded = 8192, .protection = 0x04 },
        .{ .size = 64, .flags = pal_abi.MEM_CODE_EXEC_RX, .rounded = 4096, .protection = 0x20 },
        .{ .size = 64, .flags = pal_abi.MEM_CODE_JIT_RW, .rounded = 4096, .protection = 0x04 },
        .{ .size = 64, .flags = 0xffff_ffff, .rounded = 4096, .protection = 0x04 },
    };
    test_virtual_alloc_calls = 0;
    test_virtual_alloc_success = true;
    for (cases) |case| {
        const ptr = table.alloc_mem(case.size, 0, case.flags);
        try std.testing.expect(ptr != null);
        try std.testing.expectEqual(case.rounded, test_virtual_alloc_size);
        try std.testing.expectEqual(case.protection, test_virtual_alloc_protection);
    }

    test_virtual_alloc_success = false;
    try std.testing.expect(table.alloc_mem(1, 0, 0) == null);
    try std.testing.expectEqual(@as(usize, 11), test_virtual_alloc_calls);

    state.p_virtual_alloc = null;
    try std.testing.expect(table.alloc_mem(1, 0, 0) == null);
    try std.testing.expectEqual(@as(usize, 11), test_virtual_alloc_calls);
}

test "Windows ABI table protect_mem rounds sizes and reports API failures" {
    var state: PalState = .{};
    state.p_virtual_protect = testVirtualProtect;
    test_state = &state;
    defer test_state = null;

    var table: pal_abi.PalAbiTable = undefined;
    initializeAbiTable(&table, null, 0);

    const Case = struct { size: usize, flags: u32, rounded: usize, protection: u32 };
    const cases = [_]Case{
        .{ .size = 0, .flags = 0, .rounded = 4096, .protection = 0x04 },
        .{ .size = 1, .flags = 0, .rounded = 4096, .protection = 0x04 },
        .{ .size = 4095, .flags = 0, .rounded = 4096, .protection = 0x04 },
        .{ .size = 4096, .flags = 0, .rounded = 4096, .protection = 0x04 },
        .{ .size = 4097, .flags = 0, .rounded = 8192, .protection = 0x04 },
        .{ .size = 8192, .flags = 0, .rounded = 8192, .protection = 0x04 },
        .{ .size = 128, .flags = pal_abi.MEM_CODE_EXEC_RX, .rounded = 4096, .protection = 0x20 },
        .{ .size = 128, .flags = pal_abi.MEM_CODE_JIT_RW, .rounded = 4096, .protection = 0x04 },
        .{ .size = 128, .flags = 0xffff_ffff, .rounded = 4096, .protection = 0x04 },
    };
    test_virtual_protect_calls = 0;
    test_virtual_protect_success = true;
    const target: [*]u8 = test_memory_storage[0..].ptr;
    for (cases) |case| {
        try std.testing.expectEqual(@as(i32, 0), table.protect_mem(target, case.size, case.flags));
        try std.testing.expectEqual(case.rounded, test_virtual_protect_size);
        try std.testing.expectEqual(case.protection, test_virtual_protect_protection);
    }

    test_virtual_protect_success = false;
    try std.testing.expectEqual(@as(i32, -1), table.protect_mem(target, 1, 0));
    state.p_virtual_protect = null;
    try std.testing.expectEqual(@as(i32, -1), table.protect_mem(target, 1, 0));
    try std.testing.expectEqual(@as(usize, 10), test_virtual_protect_calls);
}

test "Windows ABI table read and write validate handle classes and zero lengths" {
    var state: PalState = .{};
    test_state = &state;
    defer test_state = null;

    var table: pal_abi.PalAbiTable = undefined;
    initializeAbiTable(&table, null, 0);
    var ov: pal_abi.Overlapped = .{};
    var buf: [1]u8 = .{0};

    table.read(&ov, 0, &buf, 0);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(@as(u32, 0), ov.@"error");

    ov = .{};
    table.read(&ov, 0, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_IO, ov.@"error");

    ov = .{};
    table.read(&ov, 0xffff, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_BADF, ov.@"error");

    const write_only = mem.allocHandle(&state).?;
    write_only.access_mode = 1;
    ov = .{};
    table.read(&ov, write_only.token, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_BADF, ov.@"error");

    const ordinary = mem.allocHandle(&state).?;
    ov = .{};
    table.read(&ov, ordinary.token, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_UNSUPPORTED, ov.@"error");

    const pty = mem.allocHandle(&state).?;
    pty.is_pty = true;
    ov = .{};
    table.read(&ov, pty.token, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_UNSUPPORTED, ov.@"error");

    const read_only = mem.allocHandle(&state).?;
    read_only.access_mode = 0;
    ov = .{};
    table.write(&ov, read_only.token, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_BADF, ov.@"error");

    const non_overlapped_write = mem.allocHandle(&state).?;
    non_overlapped_write.access_mode = 1;
    ov = .{};
    table.write(&ov, non_overlapped_write.token, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_UNSUPPORTED, ov.@"error");

    const socket = mem.allocHandle(&state).?;
    socket.is_socket = true;
    socket.handle = @ptrFromInt(0x10);
    ov = .{};
    table.read(&ov, socket.token, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_UNSUPPORTED, ov.@"error");

    ov = .{};
    table.write(&ov, socket.token, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_UNSUPPORTED, ov.@"error");

    ov = .{};
    table.write(&ov, non_overlapped_write.token, &buf, 0);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(@as(u32, 0), ov.@"error");
}

var abi_test_write_calls: usize = 0;
var abi_test_write_handle: win.HANDLE = null;
var abi_test_write_buffer: ?[*]const u8 = null;
var abi_test_write_len: u32 = 0;
var abi_test_write_result: i32 = 1;
var abi_test_write_transferred: u32 = 0;
var abi_test_write_offset: u32 = 0;
var abi_test_write_offset_high: u32 = 0;

fn abiTestWriteFile(
    handle: win.HANDLE,
    buffer: ?[*]const u8,
    len: u32,
    written: ?*u32,
    overlapped: ?*win.WinOverlapped,
) callconv(win.win_cc) i32 {
    abi_test_write_calls += 1;
    abi_test_write_handle = handle;
    abi_test_write_buffer = buffer;
    abi_test_write_len = len;
    if (overlapped) |ov| {
        abi_test_write_offset = ov.offset;
        abi_test_write_offset_high = ov.offset_high;
    }
    if (written) |out| out.* = abi_test_write_transferred;
    return abi_test_write_result;
}

var abi_test_read_calls: usize = 0;
var abi_test_read_handle: win.HANDLE = null;
var abi_test_read_len: u32 = 0;
var abi_test_read_offset: u32 = 0;
var abi_test_read_offset_high: u32 = 0;

fn abiTestReadFile(
    handle: win.HANDLE,
    _: ?[*]u8,
    len: u32,
    _: ?*u32,
    overlapped: ?*win.WinOverlapped,
) callconv(win.win_cc) i32 {
    abi_test_read_calls += 1;
    abi_test_read_handle = handle;
    abi_test_read_len = len;
    if (overlapped) |ov| {
        abi_test_read_offset = ov.offset;
        abi_test_read_offset_high = ov.offset_high;
    }
    return 1;
}

var abi_test_file_size: i64 = 0;

fn abiTestGetFileSize(_: win.HANDLE, size: *i64) callconv(win.win_cc) i32 {
    size.* = abi_test_file_size;
    return 1;
}

var abi_test_exit_mode: u32 = 0;
var abi_test_exit_set_mode: u32 = 0;
var abi_test_exit_get_calls: usize = 0;
var abi_test_exit_set_calls: usize = 0;

fn abiTestGetConsoleMode(_: win.HANDLE, mode: *u32) callconv(win.win_cc) i32 {
    abi_test_exit_get_calls += 1;
    mode.* = abi_test_exit_mode;
    return 1;
}

fn abiTestSetConsoleMode(_: win.HANDLE, mode: u32) callconv(win.win_cc) i32 {
    abi_test_exit_set_calls += 1;
    abi_test_exit_set_mode = mode;
    return 1;
}

fn abiTestProcessExitLookup(_: ?*anyopaque, name: [*:0]const u8) callconv(win.win_cc) ?*anyopaque {
    if (std.mem.eql(u8, std.mem.span(name), "GetConsoleMode")) {
        return @ptrCast(@constCast(&abiTestGetConsoleMode));
    }
    if (std.mem.eql(u8, std.mem.span(name), "SetConsoleMode")) {
        return @ptrCast(@constCast(&abiTestSetConsoleMode));
    }
    return null;
}

var abi_test_tick_now: u64 = 0;

fn abiTestTickCount() callconv(win.win_cc) u64 {
    return abi_test_tick_now;
}

var abi_test_close_calls: usize = 0;
var abi_test_closed_handles: [8]win.HANDLE = @splat(null);

fn abiTestCloseHandle(handle: win.HANDLE) callconv(win.win_cc) i32 {
    if (abi_test_close_calls < abi_test_closed_handles.len) {
        abi_test_closed_handles[abi_test_close_calls] = handle;
    }
    abi_test_close_calls += 1;
    return 1;
}

var abi_test_free_calls: usize = 0;
var abi_test_free_address: ?*anyopaque = null;
var abi_test_free_size: usize = 0;
var abi_test_free_flags: u32 = 0;
var abi_test_free_result: i32 = 1;

fn abiTestVirtualFree(address: ?*anyopaque, size: usize, flags: u32) callconv(win.win_cc) i32 {
    abi_test_free_calls += 1;
    abi_test_free_address = address;
    abi_test_free_size = size;
    abi_test_free_flags = flags;
    return abi_test_free_result;
}

var abi_test_flush_calls: usize = 0;
var abi_test_flush_process: win.HANDLE = null;
var abi_test_flush_address: ?*const anyopaque = null;
var abi_test_flush_size: usize = 0;
var abi_test_flush_result: i32 = 1;

fn abiTestCurrentProcess() callconv(win.win_cc) win.HANDLE {
    return @ptrFromInt(0x44);
}

fn abiTestFlushInstructionCache(
    process: win.HANDLE,
    address: ?*const anyopaque,
    size: usize,
) callconv(win.win_cc) i32 {
    abi_test_flush_calls += 1;
    abi_test_flush_process = process;
    abi_test_flush_address = address;
    abi_test_flush_size = size;
    return abi_test_flush_result;
}

fn testAbiTable(
    state: *PalState,
    wasm_bytes: ?[*]const u8,
    wasm_len: usize,
) pal_abi.PalAbiTable {
    test_state = state;
    var table: pal_abi.PalAbiTable = undefined;
    initializeAbiTable(&table, wasm_bytes, wasm_len);
    return table;
}

test "Windows ABI host_panic forwards message lengths and ignores write failures" {
    var state: PalState = .{};
    state.stderr_h = @ptrFromInt(0x101);
    state.p_write_file = abiTestWriteFile;
    const table = testAbiTable(&state, null, 0);
    const message = "panic";
    const Case = struct { len: usize, expected: u32, write_result: i32 };
    const cases = [_]Case{
        .{ .len = 0, .expected = 0, .write_result = 1 },
        .{ .len = 1, .expected = 1, .write_result = 1 },
        .{ .len = 2, .expected = 2, .write_result = 0 },
        .{ .len = 3, .expected = 3, .write_result = 1 },
        .{ .len = 4, .expected = 4, .write_result = 0 },
        .{ .len = 5, .expected = 5, .write_result = 1 },
        .{ .len = 16, .expected = 16, .write_result = 1 },
        .{ .len = 4096, .expected = 4096, .write_result = 0 },
        .{ .len = 0x7fff_ffff, .expected = 0x7fff_ffff, .write_result = 1 },
        .{ .len = 0x8000_0000, .expected = 0x7fff_ffff, .write_result = 0 },
        .{ .len = std.math.maxInt(usize), .expected = 0x7fff_ffff, .write_result = 1 },
    };

    try std.testing.expectEqual(@as(i32, 99), HOST_PANIC_EXIT_CODE);
    try std.testing.expect(@intFromPtr(table.host_panic) == @intFromPtr(&abiHostPanic));
    for (cases) |case| {
        abi_test_write_calls = 0;
        abi_test_write_result = case.write_result;
        abi_test_write_transferred = 17;
        writeHostPanicMessage(&state, message.ptr, case.len);
        try std.testing.expectEqual(@as(usize, 1), abi_test_write_calls);
        try std.testing.expectEqual(state.stderr_h, abi_test_write_handle);
        try std.testing.expectEqual(@as(u32, case.expected), abi_test_write_len);
        try std.testing.expectEqual(@intFromPtr(message.ptr), @intFromPtr(abi_test_write_buffer.?));
    }
}

test "Windows ABI rusticated_debug preserves PAL state for signed boundary values" {
    var state: PalState = .{};
    state.next_token = 91;
    const table = testAbiTable(&state, null, 0);
    const values = [_]i32{
        std.math.minInt(i32),
        -1_000_000,
        -65_536,
        -256,
        -2,
        -1,
        0,
        1,
        2,
        65_536,
        std.math.maxInt(i32),
    };

    for (values) |value| {
        table.rusticated_debug(value);
        try std.testing.expectEqual(@as(usize, 0), state.pending_count);
        try std.testing.expectEqual(@as(u64, 91), state.next_token);
        try std.testing.expect(!state.initialized);
    }
}

test "Windows ABI process_exit restores console mode and preserves exit codes" {
    const Case = struct { code: i32, saved_mode: u32 };
    const cases = [_]Case{
        .{ .code = std.math.minInt(i32), .saved_mode = 0 },
        .{ .code = -1024, .saved_mode = 1 },
        .{ .code = -128, .saved_mode = 2 },
        .{ .code = -1, .saved_mode = 4 },
        .{ .code = 0, .saved_mode = 7 },
        .{ .code = 1, .saved_mode = 0x10 },
        .{ .code = 2, .saved_mode = 0x20 },
        .{ .code = 127, .saved_mode = 0x80 },
        .{ .code = 255, .saved_mode = 0x100 },
        .{ .code = 256, .saved_mode = 0x200 },
        .{ .code = std.math.maxInt(i32), .saved_mode = 0xffff },
    };

    for (cases) |case| {
        var state: PalState = .{};
        state.kernel32 = @ptrFromInt(1);
        state.host = .{
            .load_library = null,
            .get_proc_address = abiTestProcessExitLookup,
            .alloc = null,
            .free = null,
            .runtime_slice = null,
            .runtime_slice_size = 0,
            .argv = null,
            .argc = 0,
            .wasm_payload = null,
            .wasm_payload_size = 0,
            .kwemu_payload = null,
            .kwemu_payload_size = 0,
        };
        state.stdin_h = @ptrFromInt(0x22);
        state.saved_in_mode = case.saved_mode;
        state.has_saved_in_mode = true;
        abi_test_exit_mode = 0x207;
        abi_test_exit_get_calls = 0;
        abi_test_exit_set_calls = 0;

        try std.testing.expectEqual(case.code, prepareProcessExit(&state, case.code));
        try std.testing.expectEqual(@as(usize, 1), abi_test_exit_get_calls);
        try std.testing.expectEqual(@as(usize, 1), abi_test_exit_set_calls);
        try std.testing.expectEqual(case.saved_mode, abi_test_exit_set_mode);
    }
}

test "Windows ABI timer_set records each nonzero delay against the host clock" {
    const delays = [_]u32{ 1, 2, 3, 7, 10, 16, 100, 1000, 65_535, 0x7fff_ffff };
    abi_test_tick_now = 500;

    for (delays) |delay| {
        var state: PalState = .{};
        state.p_get_tick_count64 = abiTestTickCount;
        const table = testAbiTable(&state, null, 0);
        var ov: pal_abi.Overlapped = .{};

        table.timer_set(&ov, delay);
        try std.testing.expectEqual(@as(u32, 0), ov.flags);
        try std.testing.expectEqual(@as(usize, 1), state.pending_count);
        const first_op = state.active_ops_head.?;
        try std.testing.expectEqual(mem.OpKind.timer, first_op.kind);
        try std.testing.expectEqual(@as(u64, 500) + delay, first_op.deadline_ms);
        try std.testing.expect(first_op.guest_ov.? == &ov);
    }

    var full_state: PalState = .{};
    full_state.fail_alloc = true;
    const full_table = testAbiTable(&full_state, null, 0);
    var full_ov: pal_abi.Overlapped = .{};
    full_table.timer_set(&full_ov, 1);
    try std.testing.expectEqual(pal_abi.ERROR_NOMEM, full_ov.@"error");
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, full_ov.flags);
}

test "Windows ABI cancel handles timer matching and nonmatching cases" {
    const delays = [_]u32{ 1, 2, 10, 100, 1000, 60_000, 0x7fff_ffff, 0xffff_ffff };
    for (delays) |delay| {
        var state: PalState = .{};
        const table = testAbiTable(&state, null, 0);
        var ov: pal_abi.Overlapped = .{};

        table.timer_set(&ov, delay);
        table.cancel(&ov);
        try std.testing.expectEqual(@as(usize, 0), state.pending_count);
        try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
        try std.testing.expectEqual(pal_abi.ERROR_CANCELED, ov.@"error");
    }

    var state: PalState = .{};
    const table = testAbiTable(&state, null, 0);
    var first: pal_abi.Overlapped = .{};
    var second: pal_abi.Overlapped = .{};
    table.timer_set(&first, 1);
    table.timer_set(&second, 2);
    table.cancel(&first);
    try std.testing.expectEqual(@as(usize, 1), state.pending_count);
    try std.testing.expectEqual(pal_abi.ERROR_CANCELED, first.@"error");
    try std.testing.expectEqual(@as(u32, 0), second.flags);
    table.cancel(&first);
    try std.testing.expectEqual(@as(usize, 1), state.pending_count);
    table.cancel(&second);
    try std.testing.expectEqual(@as(usize, 0), state.pending_count);
}

test "Windows ABI watch_read validates args and packs coalesced events" {
    var state: PalState = .{};
    const table = testAbiTable(&state, null, 0);

    var small_buf: [8]u8 = undefined;
    var ov_small: pal_abi.Overlapped = .{};
    table.watch_read(&ov_small, 3, &small_buf, small_buf.len);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov_small.flags);
    try std.testing.expectEqual(pal_abi.ERROR_INVALID, ov_small.@"error");

    var ok_buf: [128]u8 = undefined;
    var ov_badf: pal_abi.Overlapped = .{};
    table.watch_read(&ov_badf, 999, &ok_buf, ok_buf.len);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov_badf.flags);
    try std.testing.expectEqual(pal_abi.ERROR_BADF, ov_badf.@"error");

    // Empty notify payload -> WATCH_EVENT_RESCAN
    var out: [128]u8 = @splat(0);
    const rescan_n = packWinWatchEvents(&state, &.{}, &out);
    try std.testing.expectEqual(@as(usize, 16), rescan_n);
    try std.testing.expectEqual(pal_abi.WATCH_EVENT_RESCAN, std.mem.readInt(u32, out[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, out[8..12], .little));

    // Coalesce two events for the same file ("a.txt": ADDED + MODIFIED)
    var raw: [64]u8 = @splat(0);
    std.mem.writeInt(u32, raw[0..4], 24, .little);
    std.mem.writeInt(u32, raw[4..8], 1, .little);
    std.mem.writeInt(u32, raw[8..12], 10, .little);
    const name_w = [_]u16{ 'a', '.', 't', 'x', 't' };
    for (name_w, 0..) |ch, idx| std.mem.writeInt(u16, raw[12 + idx * 2 ..][0..2], ch, .little);
    std.mem.writeInt(u32, raw[24..28], 0, .little);
    std.mem.writeInt(u32, raw[28..32], 3, .little);
    std.mem.writeInt(u32, raw[32..36], 10, .little);
    for (name_w, 0..) |ch, idx| std.mem.writeInt(u16, raw[36 + idx * 2 ..][0..2], ch, .little);

    const packed_n = packWinWatchEvents(&state, raw[0..48], &out);
    try std.testing.expectEqual(@as(usize, 24), packed_n);
    try std.testing.expectEqual(pal_abi.WATCH_EVENT_CREATE | pal_abi.WATCH_EVENT_MODIFY, std.mem.readInt(u32, out[0..4], .little));
    try std.testing.expectEqual(@as(u32, 5), std.mem.readInt(u32, out[8..12], .little));
    try std.testing.expectEqualStrings("a.txt", out[16..21]);
}

test "Windows ABI handle_close releases and clears handle variants" {
    const invalid_tokens = [_]u64{ 0, 1, 2, 0xffff };
    for (invalid_tokens) |token| {
        var state: PalState = .{};
        state.p_close_handle = abiTestCloseHandle;
        const table = testAbiTable(&state, null, 0);
        abi_test_close_calls = 0;
        abi_test_closed_handles = @splat(null);
        table.handle_close(token);
        try std.testing.expectEqual(@as(usize, 0), abi_test_close_calls);
    }

    const RegularCase = struct {
        handle: win.HANDLE,
        install_close: bool,
        expected_close_calls: usize,
    };
    const regular_cases = [_]RegularCase{
        .{ .handle = @ptrFromInt(0x10), .install_close = true, .expected_close_calls = 1 },
        .{ .handle = null, .install_close = true, .expected_close_calls = 0 },
        .{ .handle = win.INVALID_HANDLE_VALUE, .install_close = true, .expected_close_calls = 0 },
        .{ .handle = @ptrFromInt(0x20), .install_close = false, .expected_close_calls = 0 },
    };
    for (regular_cases) |case| {
        var state: PalState = .{};
        if (case.install_close) state.p_close_handle = abiTestCloseHandle;
        const entry = mem.allocHandle(&state).?;
        entry.handle = case.handle;
        const token = entry.token;
        const table = testAbiTable(&state, null, 0);
        abi_test_close_calls = 0;
        abi_test_closed_handles = @splat(null);
        table.handle_close(token);
        try std.testing.expectEqual(case.expected_close_calls, abi_test_close_calls);
        try std.testing.expect(mem.findHandle(&state, token) == null);
    }

    const PtyCase = struct { read: win.HANDLE, write: win.HANDLE, expected: usize };
    const pty_cases = [_]PtyCase{
        .{ .read = @ptrFromInt(0x31), .write = @ptrFromInt(0x32), .expected = 2 },
        .{ .read = @ptrFromInt(0x41), .write = null, .expected = 1 },
        .{ .read = null, .write = @ptrFromInt(0x52), .expected = 1 },
    };
    for (pty_cases) |case| {
        var state: PalState = .{};
        state.p_close_handle = abiTestCloseHandle;
        const entry = mem.allocHandle(&state).?;
        entry.is_pty = true;
        entry.pty_read = case.read;
        entry.pty_write = case.write;
        const token = entry.token;
        const table = testAbiTable(&state, null, 0);
        abi_test_close_calls = 0;
        abi_test_closed_handles = @splat(null);
        table.handle_close(token);
        try std.testing.expectEqual(case.expected, abi_test_close_calls);
        try std.testing.expect(mem.findHandle(&state, token) == null);
    }
}

test "Windows ABI signal_wait registers, replaces same-signal waiters, dispatches, and cancels" {
    var state: PalState = .{};
    const table = testAbiTable(&state, null, 0);

    // Signal 0 is invalid.
    var bad_ov: pal_abi.Overlapped = .{};
    table.signal_wait(&bad_ov, 0);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, bad_ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_INVALID, bad_ov.@"error");
    try std.testing.expectEqual(@as(usize, 0), state.pending_count);

    // Register SIGINT (2) and SIGWINCH (28).
    var ov_int_1: pal_abi.Overlapped = .{};
    var ov_winch: pal_abi.Overlapped = .{};
    table.signal_wait(&ov_int_1, 2);
    table.signal_wait(&ov_winch, 28);
    try std.testing.expectEqual(@as(usize, 2), state.pending_count);
    try std.testing.expectEqual(@as(u32, 0), ov_int_1.flags);
    try std.testing.expectEqual(@as(u32, 0), ov_winch.flags);

    // Re-registering SIGINT cancels the prior waiter for SIGINT without touching SIGWINCH.
    var ov_int_2: pal_abi.Overlapped = .{};
    table.signal_wait(&ov_int_2, 2);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov_int_1.flags);
    try std.testing.expectEqual(pal_abi.ERROR_CANCELED, ov_int_1.@"error");
    try std.testing.expectEqual(@as(u32, 0), ov_int_2.flags);
    try std.testing.expectEqual(@as(usize, 2), state.pending_count);

    // Dispatching SIGINT completes only the active SIGINT waiter with 0.
    proc_tty.dispatchSignal(&state, 2);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov_int_2.flags);
    try std.testing.expectEqual(@as(u32, 0), ov_int_2.@"error");
    try std.testing.expectEqual(@as(u32, 0), ov_winch.flags);
    try std.testing.expectEqual(@as(usize, 1), state.pending_count);

    // Explicit cancel completes the remaining SIGWINCH waiter.
    table.cancel(&ov_winch);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov_winch.flags);
    try std.testing.expectEqual(pal_abi.ERROR_CANCELED, ov_winch.@"error");
    try std.testing.expectEqual(@as(usize, 0), state.pending_count);
}

const TtySizeTestState = struct {
    var resize_calls: usize = 0;
    var last_cols: i16 = 0;
    var last_rows: i16 = 0;
    var resize_hr: i32 = 0;
    var console_mode_ok: i32 = 0;

    fn resizePseudoConsole(_: win.HANDLE, size: win.Coord) callconv(win.win_cc) i32 {
        resize_calls += 1;
        last_cols = size.x;
        last_rows = size.y;
        return resize_hr;
    }

    fn getConsoleMode(_: win.HANDLE, mode: *u32) callconv(win.win_cc) i32 {
        mode.* = 7;
        return console_mode_ok;
    }

    fn getProc(_: ?*anyopaque, name: [*:0]const u8) callconv(win.win_cc) ?*anyopaque {
        const sym = std.mem.sliceTo(name, 0);
        if (std.mem.eql(u8, sym, "ResizePseudoConsole")) return @ptrCast(@constCast(&resizePseudoConsole));
        if (std.mem.eql(u8, sym, "GetConsoleMode")) return @ptrCast(@constCast(&getConsoleMode));
        return null;
    }
};

test "Windows ABI tty_set_size validates bounds, handles, non-TTYs, and PTY resize" {
    TtySizeTestState.resize_calls = 0;
    TtySizeTestState.resize_hr = 0;
    TtySizeTestState.console_mode_ok = 0;

    var state: PalState = .{};
    state.kernel32 = @ptrFromInt(0x1000);
    state.host.get_proc_address = TtySizeTestState.getProc;
    const table = testAbiTable(&state, null, 0);

    // Invalid dimensions.
    try std.testing.expectEqual(pal_abi.ERROR_INVALID, table.tty_set_size(1, 0, 24));
    try std.testing.expectEqual(pal_abi.ERROR_INVALID, table.tty_set_size(1, 80, 0));
    try std.testing.expectEqual(pal_abi.ERROR_INVALID, table.tty_set_size(1, 32768, 24));
    try std.testing.expectEqual(pal_abi.ERROR_INVALID, table.tty_set_size(1, 80, 32768));

    // Unknown handle >= 3 returns ERROR_BADF.
    try std.testing.expectEqual(pal_abi.ERROR_BADF, table.tty_set_size(99, 80, 24));

    // Stdio non-TTY returns ERROR_NOTTY; stdio TTY returns 0.
    try std.testing.expectEqual(pal_abi.ERROR_NOTTY, table.tty_set_size(1, 80, 24));
    TtySizeTestState.console_mode_ok = 1;
    try std.testing.expectEqual(@as(u32, 0), table.tty_set_size(1, 120, 40));

    // Non-PTY file handle returns ERROR_NOTTY.
    const file_he = mem.allocHandle(&state).?;
    file_he.is_pty = false;
    try std.testing.expectEqual(pal_abi.ERROR_NOTTY, table.tty_set_size(file_he.token, 80, 24));

    // PTY handle invokes ResizePseudoConsole and maps HRESULT.
    const pty_he = mem.allocHandle(&state).?;
    pty_he.is_pty = true;
    pty_he.handle = @ptrFromInt(0x2000);
    try std.testing.expectEqual(@as(u32, 0), table.tty_set_size(pty_he.token, 132, 43));
    try std.testing.expectEqual(@as(usize, 1), TtySizeTestState.resize_calls);
    try std.testing.expectEqual(@as(i16, 132), TtySizeTestState.last_cols);
    try std.testing.expectEqual(@as(i16, 43), TtySizeTestState.last_rows);

    TtySizeTestState.resize_hr = -1;
    try std.testing.expectEqual(pal_abi.ERROR_IO, table.tty_set_size(pty_he.token, 100, 30));
}

const SysInfoTestState = struct {
    var locale: []const u8 = "en-US";
    var appearance: []const u8 = "light";

    fn fillContext(info: *pal_abi.AbiPlatformInfo) void {
        @memcpy(info.locale[0..locale.len], locale);
        @memcpy(info.appearance[0..appearance.len], appearance);
    }
};

test "Windows ABI system_info_wait polls, completes on context change, and cancels cleanly" {
    SysInfoTestState.locale = "en-US";
    SysInfoTestState.appearance = "light";
    env_time.setTestSystemContextOverride(SysInfoTestState.fillContext);
    defer env_time.setTestSystemContextOverride(null);

    var state: PalState = .{};
    const table = testAbiTable(&state, null, 0);

    var ov1: pal_abi.Overlapped = .{};
    var ov2: pal_abi.Overlapped = .{};
    table.system_info_wait(&ov1);
    table.system_info_wait(&ov2);
    try std.testing.expectEqual(@as(usize, 2), state.pending_count);
    try std.testing.expectEqual(@as(u32, 0), ov1.flags);
    try std.testing.expectEqual(@as(u32, 0), ov2.flags);

    // Unchanged context re-arms deadline without completing waiters.
    try std.testing.expect(!processSystemInfoTimers(&state, SYSTEM_INFO_POLL_MS + 10));
    try std.testing.expectEqual(@as(u32, 0), ov1.flags);
    try std.testing.expectEqual(@as(u32, 0), ov2.flags);
    try std.testing.expectEqual(@as(usize, 2), state.pending_count);

    // Context change completes all active waiters and bumps system_context_version.
    const prev_version = state.system_info_version;
    SysInfoTestState.appearance = "dark";
    try std.testing.expect(processSystemInfoTimers(&state, 2 * SYSTEM_INFO_POLL_MS + 20));
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov1.flags);
    try std.testing.expectEqual(@as(u32, 0), ov1.@"error");
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov2.flags);
    try std.testing.expectEqual(@as(u32, 0), ov2.@"error");
    try std.testing.expectEqual(@as(usize, 0), state.pending_count);
    try std.testing.expectEqual(prev_version + 1, state.system_info_version);

    // Cancellation removes a pending waiter with ERROR_CANCELED.
    var ov3: pal_abi.Overlapped = .{};
    table.system_info_wait(&ov3);
    try std.testing.expectEqual(@as(usize, 1), state.pending_count);
    table.cancel(&ov3);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov3.flags);
    try std.testing.expectEqual(pal_abi.ERROR_CANCELED, ov3.@"error");
    try std.testing.expectEqual(@as(usize, 0), state.pending_count);
}

test "Windows ABI free_mem releases every supplied range with MEM_RELEASE" {
    const Case = struct { offset: usize, requested_size: usize, result: i32 };
    const cases = [_]Case{
        .{ .offset = 0, .requested_size = 0, .result = 1 },
        .{ .offset = 1, .requested_size = 1, .result = 1 },
        .{ .offset = 2, .requested_size = 4095, .result = 0 },
        .{ .offset = 3, .requested_size = 4096, .result = 1 },
        .{ .offset = 4, .requested_size = 4097, .result = 0 },
        .{ .offset = 5, .requested_size = 8192, .result = 1 },
        .{ .offset = 6, .requested_size = 65_535, .result = 1 },
        .{ .offset = 7, .requested_size = 1 << 20, .result = 0 },
        .{ .offset = 8, .requested_size = std.math.maxInt(u32), .result = 1 },
        .{ .offset = 9, .requested_size = std.math.maxInt(usize), .result = 1 },
    };
    var state: PalState = .{};
    state.p_virtual_free = abiTestVirtualFree;
    const table = testAbiTable(&state, null, 0);

    for (cases) |case| {
        abi_test_free_calls = 0;
        abi_test_free_result = case.result;
        const ptr = test_memory_storage[case.offset..].ptr;
        table.free_mem(ptr, case.requested_size);
        try std.testing.expectEqual(@as(usize, 1), abi_test_free_calls);
        try std.testing.expectEqual(@intFromPtr(ptr), @intFromPtr(abi_test_free_address.?));
        try std.testing.expectEqual(@as(usize, 0), abi_test_free_size);
        try std.testing.expectEqual(@as(u32, 0x8000), abi_test_free_flags);
    }

    abi_test_free_calls = 0;
    state.p_virtual_free = null;
    table.free_mem(test_memory_storage[0..].ptr, 0);
    try std.testing.expectEqual(@as(usize, 0), abi_test_free_calls);
}

test "Windows ABI flush_icache forwards ranges and tolerates missing host APIs" {
    const Case = struct { offset: usize, size: usize, result: i32 };
    const cases = [_]Case{
        .{ .offset = 0, .size = 0, .result = 1 },
        .{ .offset = 1, .size = 1, .result = 1 },
        .{ .offset = 2, .size = 7, .result = 0 },
        .{ .offset = 3, .size = 8, .result = 1 },
        .{ .offset = 4, .size = 15, .result = 0 },
        .{ .offset = 5, .size = 4095, .result = 1 },
        .{ .offset = 6, .size = 4096, .result = 0 },
        .{ .offset = 7, .size = 8192, .result = 1 },
        .{ .offset = 8, .size = std.math.maxInt(u32), .result = 0 },
    };
    var state: PalState = .{};
    state.p_get_current_process = abiTestCurrentProcess;
    state.p_flush_icache = abiTestFlushInstructionCache;
    const table = testAbiTable(&state, null, 0);

    for (cases) |case| {
        abi_test_flush_calls = 0;
        abi_test_flush_result = case.result;
        const ptr = test_memory_storage[case.offset..].ptr;
        table.flush_icache(ptr, case.size);
        try std.testing.expectEqual(@as(usize, 1), abi_test_flush_calls);
        try std.testing.expectEqual(@as(usize, 0x44), @intFromPtr(abi_test_flush_process.?));
        try std.testing.expectEqual(@intFromPtr(ptr), @intFromPtr(abi_test_flush_address.?));
        try std.testing.expectEqual(case.size, abi_test_flush_size);
    }

    abi_test_flush_calls = 0;
    state.p_get_current_process = null;
    table.flush_icache(test_memory_storage[0..].ptr, 1);
    try std.testing.expectEqual(@as(usize, 0), abi_test_flush_calls);

    state.p_get_current_process = abiTestCurrentProcess;
    state.p_flush_icache = null;
    table.flush_icache(test_memory_storage[0..].ptr, 1);
    try std.testing.expectEqual(@as(usize, 0), abi_test_flush_calls);
}

test "Windows ABI wasm_bytes preserves optional payload pointers" {
    const payload = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };
    const pointers = [_]?[*]const u8{
        null,
        payload[0..].ptr,
        payload[1..].ptr,
        payload[2..].ptr,
        payload[3..].ptr,
        payload[4..].ptr,
        payload[5..].ptr,
        payload[6..].ptr,
        payload[7..].ptr,
        payload[8..].ptr,
        payload[9..].ptr,
    };
    var state: PalState = .{};

    for (pointers) |expected| {
        const table = testAbiTable(&state, expected, 0);
        try std.testing.expect(table.wasm_bytes == expected);
    }
}

test "Windows ABI wasm_len preserves payload lengths" {
    const payload = [_]u8{ 0, 1, 2, 3 };
    const lengths = [_]usize{
        0,
        1,
        2,
        3,
        4,
        7,
        8,
        15,
        16,
        65_536,
        std.math.maxInt(usize),
    };
    var state: PalState = .{};

    for (lengths) |expected| {
        const table = testAbiTable(&state, payload[0..].ptr, expected);
        try std.testing.expectEqual(expected, table.wasm_len);
    }
}

test "Windows ABI read covers zero-length handle classes and positional errors" {
    var buf: [1]u8 = .{0};

    var pty_state: PalState = .{};
    const pty = mem.allocHandle(&pty_state).?;
    pty.is_pty = true;
    const pty_table = testAbiTable(&pty_state, null, 0);
    var ov: pal_abi.Overlapped = .{};
    pty_table.read(&ov, pty.token, &buf, 0);
    try std.testing.expectEqual(@as(u32, 0), ov.@"error");
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);

    var socket_state: PalState = .{};
    const socket = mem.allocHandle(&socket_state).?;
    socket.is_socket = true;
    const socket_table = testAbiTable(&socket_state, null, 0);
    ov = .{};
    socket_table.read(&ov, socket.token, &buf, 0);
    try std.testing.expectEqual(@as(u32, 0), ov.@"error");
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);

    var missing_read_state: PalState = .{};
    const missing_read_handle = mem.allocHandle(&missing_read_state).?;
    missing_read_handle.is_overlapped = true;
    const missing_read_table = testAbiTable(&missing_read_state, null, 0);
    ov = .{};
    missing_read_table.read(&ov, missing_read_handle.token, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_UNSUPPORTED, ov.@"error");

    var positional_state: PalState = .{};
    positional_state.p_read_file = abiTestReadFile;
    const positional_handle = mem.allocHandle(&positional_state).?;
    positional_handle.is_overlapped = true;
    const positional_table = testAbiTable(&positional_state, null, 0);
    var storage: [@sizeOf(pal_abi.Overlapped) + @sizeOf(i64)]u8 align(@alignOf(pal_abi.Overlapped)) = @splat(0);
    const positional_ov: *pal_abi.Overlapped = @ptrCast(@alignCast(&storage));
    positional_ov.flags = pal_abi.READ_FLAG_POSITIONAL;
    const offset: *i64 = @ptrCast(@alignCast(storage[@sizeOf(pal_abi.Overlapped)..].ptr));
    offset.* = -1;
    positional_table.read(positional_ov, positional_handle.token, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_INVALID, positional_ov.@"error");
    try std.testing.expectEqual(@as(usize, 0), positional_state.pending_count);
}

test "Windows ABI write covers stream, pty, handle, and positional cases" {
    var buf: [1]u8 = .{0};

    var stdout_state: PalState = .{};
    const stdout_table = testAbiTable(&stdout_state, null, 0);
    var ov: pal_abi.Overlapped = .{};
    stdout_table.write(&ov, 1, &buf, 0);
    try std.testing.expectEqual(@as(u32, 0), ov.@"error");
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);

    ov = .{};
    stdout_table.write(&ov, 2, &buf, 0);
    try std.testing.expectEqual(@as(u32, 0), ov.@"error");
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);

    var pty_state: PalState = .{};
    const pty = mem.allocHandle(&pty_state).?;
    pty.is_pty = true;
    const pty_table = testAbiTable(&pty_state, null, 0);
    ov = .{};
    pty_table.write(&ov, pty.token, &buf, 0);
    try std.testing.expectEqual(@as(u32, 0), ov.@"error");

    var invalid_state: PalState = .{};
    const invalid_table = testAbiTable(&invalid_state, null, 0);
    ov = .{};
    invalid_table.write(&ov, 0xffff, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_BADF, ov.@"error");

    var missing_write_state: PalState = .{};
    const missing_write_handle = mem.allocHandle(&missing_write_state).?;
    missing_write_handle.is_overlapped = true;
    missing_write_handle.access_mode = 1;
    const missing_write_table = testAbiTable(&missing_write_state, null, 0);
    ov = .{};
    missing_write_table.write(&ov, missing_write_handle.token, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_UNSUPPORTED, ov.@"error");

    var positional_state: PalState = .{};
    positional_state.p_write_file = abiTestWriteFile;
    const positional_handle = mem.allocHandle(&positional_state).?;
    positional_handle.is_overlapped = true;
    positional_handle.access_mode = 1;
    const positional_table = testAbiTable(&positional_state, null, 0);
    var storage: [@sizeOf(pal_abi.Overlapped) + @sizeOf(i64)]u8 align(@alignOf(pal_abi.Overlapped)) = @splat(0);
    const positional_ov: *pal_abi.Overlapped = @ptrCast(@alignCast(&storage));
    positional_ov.flags = pal_abi.WRITE_FLAG_POSITIONAL;
    const offset: *i64 = @ptrCast(@alignCast(storage[@sizeOf(pal_abi.Overlapped)..].ptr));
    offset.* = -1;
    positional_table.write(positional_ov, positional_handle.token, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_INVALID, positional_ov.@"error");
    try std.testing.expectEqual(@as(usize, 0), positional_state.pending_count);

    var unavailable_worker_state: PalState = .{};
    const unavailable_worker_table = testAbiTable(&unavailable_worker_state, null, 0);
    ov = .{};
    unavailable_worker_table.write(&ov, 1, &buf, buf.len);
    try std.testing.expectEqual(pal_abi.ERROR_IO, ov.@"error");
    try std.testing.expectEqual(@as(usize, 0), unavailable_worker_state.pending_count);

    var pipe_state: PalState = .{};
    const pipe = mem.allocHandle(&pipe_state).?;
    pipe.is_pipe = true;
    pipe.is_overlapped = true;
    pipe.access_mode = 1;
    pipe_state.p_write_file = null;
    const pipe_table = testAbiTable(&pipe_state, null, 0);
    ov = .{};
    pipe_table.write(&ov, pipe.token, &buf, 0);
    try std.testing.expectEqual(@as(u32, 0), ov.@"error");
}

test "Windows ABI read submits sequential and positional offsets" {
    const Case = struct { offset: u64, positional: bool };
    const cases = [_]Case{
        .{ .offset = 0, .positional = false },
        .{ .offset = 1, .positional = false },
        .{ .offset = 0xffff, .positional = false },
        .{ .offset = 0x1_0000, .positional = false },
        .{ .offset = 0x1_0000_0001, .positional = false },
        .{ .offset = 0, .positional = true },
        .{ .offset = 1, .positional = true },
        .{ .offset = 0x1_0000, .positional = true },
        .{ .offset = 0x1_0000_0001, .positional = true },
    };
    var buf: [4]u8 = .{ 1, 2, 3, 4 };

    for (cases) |case| {
        var state: PalState = .{};
        state.p_read_file = abiTestReadFile;
        const handle = mem.allocHandle(&state).?;
        handle.handle = @ptrFromInt(0x71);
        handle.is_overlapped = true;
        handle.seq_pos = case.offset;
        const table = testAbiTable(&state, null, 0);
        var storage: [@sizeOf(pal_abi.Overlapped) + @sizeOf(i64)]u8 align(@alignOf(pal_abi.Overlapped)) = @splat(0);
        const ov: *pal_abi.Overlapped = @ptrCast(@alignCast(&storage));
        if (case.positional) {
            ov.flags = pal_abi.READ_FLAG_POSITIONAL;
            const offset: *i64 = @ptrCast(@alignCast(storage[@sizeOf(pal_abi.Overlapped)..].ptr));
            offset.* = @intCast(case.offset);
        }

        abi_test_read_calls = 0;
        table.read(ov, handle.token, &buf, buf.len);
        try std.testing.expectEqual(@as(usize, 1), abi_test_read_calls);
        try std.testing.expectEqual(handle.handle, abi_test_read_handle);
        try std.testing.expectEqual(@as(u32, buf.len), abi_test_read_len);
        try std.testing.expectEqual(@as(u32, @truncate(case.offset)), abi_test_read_offset);
        try std.testing.expectEqual(@as(u32, @truncate(case.offset >> 32)), abi_test_read_offset_high);
        try std.testing.expectEqual(@as(usize, 1), state.pending_count);
        const op0 = state.active_ops_head.?;
        try std.testing.expectEqual(case.offset, op0.file_offset);
        try std.testing.expectEqual(!case.positional, op0.advance_seq);
    }
}

test "Windows ABI write submits sequential positional pipe and append requests" {
    const Case = struct {
        offset: u64,
        positional: bool = false,
        pipe: bool = false,
        append: bool = false,
    };
    const cases = [_]Case{
        .{ .offset = 0 },
        .{ .offset = 1 },
        .{ .offset = 0xffff },
        .{ .offset = 0x1_0000_0001 },
        .{ .offset = 0, .positional = true },
        .{ .offset = 0x1_0000_0001, .positional = true },
        .{ .offset = 0x1_0000_0001, .pipe = true },
        .{ .offset = 0x1_0000_0001, .append = true },
    };
    var buf: [4]u8 = .{ 4, 3, 2, 1 };

    for (cases) |case| {
        var state: PalState = .{};
        state.p_write_file = abiTestWriteFile;
        state.p_get_file_size_ex = abiTestGetFileSize;
        abi_test_file_size = @intCast(case.offset);
        const handle = mem.allocHandle(&state).?;
        handle.handle = @ptrFromInt(0x72);
        handle.is_overlapped = true;
        handle.access_mode = 1;
        handle.seq_pos = case.offset;
        handle.is_pipe = case.pipe;
        handle.append_mode = case.append;
        const table = testAbiTable(&state, null, 0);
        var storage: [@sizeOf(pal_abi.Overlapped) + @sizeOf(i64)]u8 align(@alignOf(pal_abi.Overlapped)) = @splat(0);
        const ov: *pal_abi.Overlapped = @ptrCast(@alignCast(&storage));
        if (case.positional) {
            ov.flags = pal_abi.WRITE_FLAG_POSITIONAL;
            const offset: *i64 = @ptrCast(@alignCast(storage[@sizeOf(pal_abi.Overlapped)..].ptr));
            offset.* = @intCast(case.offset);
        }

        abi_test_write_calls = 0;
        table.write(ov, handle.token, &buf, buf.len);
        try std.testing.expectEqual(@as(usize, 1), abi_test_write_calls);
        try std.testing.expectEqual(handle.handle, abi_test_write_handle);
        try std.testing.expectEqual(@as(u32, buf.len), abi_test_write_len);
        try std.testing.expectEqual(@as(usize, 1), state.pending_count);
        const op0 = state.active_ops_head.?;
        try std.testing.expectEqual(mem.OpKind.write, op0.kind);
        try std.testing.expectEqual(if (case.pipe) @as(u64, 0) else case.offset, op0.file_offset);
        try std.testing.expectEqual(case.append, op0.append_write);
        if (case.append) {
            try std.testing.expectEqual(@as(u32, 0xffff_ffff), abi_test_write_offset);
            try std.testing.expectEqual(@as(u32, 0xffff_ffff), abi_test_write_offset_high);
        } else if (case.pipe) {
            try std.testing.expectEqual(@as(u32, 0), abi_test_write_offset);
            try std.testing.expectEqual(@as(u32, 0), abi_test_write_offset_high);
        } else {
            try std.testing.expectEqual(@as(u32, @truncate(case.offset)), abi_test_write_offset);
            try std.testing.expectEqual(@as(u32, @truncate(case.offset >> 32)), abi_test_write_offset_high);
        }
    }
}

test "Windows ABI cancel completes worker_op inline and detaches guest_ov" {
    var state: PalState = .{};
    test_state = &state;
    defer test_state = null;

    var ov: pal_abi.Overlapped = .{};
    const op = mem.allocOp(&state).?;
    op.kind = .worker_op;
    op.work_kind = .net_lookup;
    op.guest_ov = &ov;

    const table = testAbiTable(&state, null, 0);
    table.cancel(&ov);
    try std.testing.expect(op.canceled);
    try std.testing.expectEqual(@as(?*pal_abi.Overlapped, null), op.guest_ov);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(pal_abi.ERROR_CANCELED, ov.@"error");
    try std.testing.expectEqual(@as(usize, 1), state.pending_count);
    mem.freeOp(&state, op);
}

test "Windows ABI handle close defers OS close while handle refcount is held" {
    var state: PalState = .{};
    test_state = &state;
    defer test_state = null;

    abi_test_close_calls = 0;
    state.p_close_handle = abiTestCloseHandle;
    const he = mem.allocHandle(&state).?;
    he.handle = @ptrFromInt(0x901);
    const held = mem.acquireHandle(&state, he.token).?;
    try std.testing.expectEqual(@as(u32, 1), held.ref_count);

    const table = testAbiTable(&state, null, 0);
    table.handle_close(he.token);
    try std.testing.expect(held.closing);
    try std.testing.expectEqual(@as(usize, 0), abi_test_close_calls);
    try std.testing.expectEqual(@as(?*mem.HandleEntry, null), mem.findHandle(&state, he.token));

    mem.releaseHandle(&state, held);
    try std.testing.expectEqual(@as(usize, 1), abi_test_close_calls);
}

test "Windows ABI overlapped ConPTY read and write use native_io without spawning threads" {
    var state: PalState = .{};
    test_state = &state;
    defer test_state = null;

    state.p_read_file = abiTestReadFile;
    state.p_write_file = abiTestWriteFile;
    state.p_get_last_error = struct {
        fn gle() callconv(win.win_cc) u32 {
            return 997; // ERROR_IO_PENDING
        }
    }.gle;
    abi_test_read_calls = 0;
    abi_test_write_calls = 0;

    const pty = mem.allocHandle(&state).?;
    pty.is_pty = true;
    pty.is_overlapped = true;
    pty.pty_read = @ptrFromInt(0x301);
    pty.pty_write = @ptrFromInt(0x302);

    const table = testAbiTable(&state, null, 0);
    var rbuf: [8]u8 = @splat(0);
    var ov_r: pal_abi.Overlapped = .{};
    table.read(&ov_r, pty.token, &rbuf, rbuf.len);
    try std.testing.expectEqual(@as(usize, 1), abi_test_read_calls);
    try std.testing.expectEqual(@as(u32, 0), ov_r.flags);
    try std.testing.expectEqual(@as(usize, 1), state.pending_count);

    const wbuf = "hi";
    var ov_w: pal_abi.Overlapped = .{};
    table.write(&ov_w, pty.token, wbuf.ptr, wbuf.len);
    try std.testing.expectEqual(@as(usize, 1), abi_test_write_calls);
    try std.testing.expectEqual(@as(u32, 0), ov_w.flags);
    try std.testing.expectEqual(@as(usize, 2), state.pending_count);

    while (state.active_ops_head) |op| {
        const held = op.held_handle;
        mem.freeOp(&state, op);
        if (held) |h| mem.releaseHandle(&state, h);
    }
}

test "Windows ABI mapWsaErrorFromFn never turns error 0 into fake EOF" {
    const ZeroGle = struct {
        fn gle() callconv(win.win_cc) i32 {
            return 0;
        }
    };
    const RefusedGle = struct {
        fn gle() callconv(win.win_cc) i32 {
            return 10061;
        }
    };
    try std.testing.expectEqual(pal_abi.ERROR_IO, mapWsaErrorFromFn(@ptrCast(@constCast(&ZeroGle.gle))));
    try std.testing.expectEqual(pal_abi.ERROR_CONNREFUSED, mapWsaErrorFromFn(@ptrCast(@constCast(&RefusedGle.gle))));
}

test "Windows ABI net_lookup and net_open isolate into net_pool_ptr when configured" {
    var state: PalState = .{};
    test_state = &state;
    defer test_state = null;

    var fs_pool: worker_pool.WinWorkerPool = .{};
    var net_pool: worker_pool.WinWorkerPool = .{};
    const PoolHooks = struct {
        fn acq(_: *usize) callconv(win.win_cc) void {}
        fn rel(_: *usize) callconv(win.win_cc) void {}
        fn rsem(_: win.HANDLE, _: i32, _: ?*i32) callconv(win.win_cc) i32 {
            return 1;
        }
        fn cth(_: ?*anyopaque, _: usize, _: *const fn (?*anyopaque) callconv(win.win_cc) u32, _: ?*anyopaque, _: u32, _: ?*u32) callconv(win.win_cc) win.HANDLE {
            return @ptrFromInt(0x202);
        }
    };
    for ([_]*worker_pool.WinWorkerPool{ &fs_pool, &net_pool }) |p| {
        p.semaphore = @ptrFromInt(0x201);
        p.p_acquire_srw = PoolHooks.acq;
        p.p_release_srw = PoolHooks.rel;
        p.p_release_sem = PoolHooks.rsem;
        p.p_create_thread = PoolHooks.cth;
    }
    state.pool_ptr = &fs_pool;
    state.net_pool_ptr = &net_pool;

    const table = testAbiTable(&state, null, 0);
    var ov_lookup: pal_abi.Overlapped = .{};
    var out_buf: [64]u8 = @splat(0);
    const host = "localhost";
    table.net_lookup(&ov_lookup, host.ptr, host.len, &out_buf, out_buf.len);
    try std.testing.expectEqual(@as(usize, 0), fs_pool.policy.queued_items);
    try std.testing.expectEqual(@as(usize, 1), net_pool.policy.queued_items);

    var ov_open: pal_abi.Overlapped = .{};
    const ip = "127.0.0.1";
    table.net_open(&ov_open, ip.ptr, ip.len, 8080, 1);
    try std.testing.expectEqual(@as(usize, 0), fs_pool.policy.queued_items);
    try std.testing.expectEqual(@as(usize, 2), net_pool.policy.queued_items);

    while (state.active_ops_head) |op| {
        mem.freeOp(&state, op);
    }
}

test "Windows ABI write on non-char stdout pipe completes inline" {
    var state: PalState = .{};
    test_state = &state;
    defer test_state = null;

    state.stdout_h = @ptrFromInt(0x101);
    state.p_get_file_type = struct {
        fn getType(_: win.HANDLE) callconv(win.win_cc) u32 {
            return 3; // FILE_TYPE_PIPE
        }
    }.getType;
    state.p_write_file = abiTestWriteFile;
    abi_test_write_calls = 0;

    const table = testAbiTable(&state, null, 0);
    var ov: pal_abi.Overlapped = .{};
    const msg = "hello";
    table.write(&ov, 1, msg.ptr, msg.len);
    try std.testing.expectEqual(@as(usize, 1), abi_test_write_calls);
    try std.testing.expectEqual(pal_abi.FLAG_COMPLETED, ov.flags);
    try std.testing.expectEqual(@as(u32, 0), ov.@"error");
    try std.testing.expectEqual(@as(u64, 17), ov.result_ext);
}

test "Windows ABI net_lookup and net_open route through worker pool when available" {
    var state: PalState = .{};
    test_state = &state;
    defer test_state = null;

    var pool: worker_pool.WinWorkerPool = .{};
    pool.semaphore = @ptrFromInt(0x201);
    pool.p_acquire_srw = struct {
        fn acq(_: *usize) callconv(win.win_cc) void {}
    }.acq;
    pool.p_release_srw = struct {
        fn rel(_: *usize) callconv(win.win_cc) void {}
    }.rel;
    pool.p_release_sem = struct {
        fn rsem(_: win.HANDLE, _: i32, _: ?*i32) callconv(win.win_cc) i32 {
            return 1;
        }
    }.rsem;
    pool.p_create_thread = struct {
        fn cth(_: ?*anyopaque, _: usize, _: *const fn (?*anyopaque) callconv(win.win_cc) u32, _: ?*anyopaque, _: u32, _: ?*u32) callconv(win.win_cc) win.HANDLE {
            return @ptrFromInt(0x202);
        }
    }.cth;
    state.pool_ptr = &pool;

    const table = testAbiTable(&state, null, 0);
    var ov_lookup: pal_abi.Overlapped = .{};
    var out_buf: [64]u8 = @splat(0);
    const host = "localhost";
    table.net_lookup(&ov_lookup, host.ptr, host.len, &out_buf, out_buf.len);
    try std.testing.expectEqual(@as(u32, 0), ov_lookup.flags);
    try std.testing.expectEqual(@as(usize, 1), pool.policy.queued_items);

    var ov_open: pal_abi.Overlapped = .{};
    const ip = "127.0.0.1";
    table.net_open(&ov_open, ip.ptr, ip.len, 8080, 1);
    try std.testing.expectEqual(@as(u32, 0), ov_open.flags);
    try std.testing.expectEqual(@as(usize, 2), pool.policy.queued_items);

    while (state.active_ops_head) |op| {
        mem.freeOp(&state, op);
    }
}
