const std = @import("std");
const pal_abi = @import("pal_abi");
const win = @import("win_ffi.zig");
const worker_pool = @import("worker_pool.zig");

pub const HandleEntry = struct {
    used: bool = false,
    closing: bool = false,
    ref_count: u32 = 0,
    token: u64 = 0,
    prev: ?*HandleEntry = null,
    next: ?*HandleEntry = null,
    handle: win.HANDLE = null,
    is_socket: bool = false,
    is_udp: bool = false,
    is_listener: bool = false,
    is_pty: bool = false,
    pty_read: win.HANDLE = null,
    pty_write: win.HANDLE = null,
    pty_token: u64 = 0,
    is_process: bool = false,
    is_dir: bool = false,
    is_pipe: bool = false,
    is_overlapped: bool = false,
    append_mode: bool = false,
    access_mode: u8 = 2,
    dir_path_w: ?[*:0]u16 = null,
    dir_find: win.HANDLE = win.INVALID_HANDLE_VALUE,
    dir_done: bool = false,
    dir_first: bool = false,
    dir_find_data: win.Win32FindDataW = .{},
    watch_handle: win.HANDLE = null,
    seq_pos: u64 = 0,
};

pub const WSABuf = extern struct {
    len: u32 = 0,
    buf: ?[*]u8 = null,
};

pub const OpKind = enum(u8) {
    none = 0,
    read = 1,
    write = 2,
    timer = 3,
    accept = 4,
    proc_wait = 5,
    sock_recv = 6,
    pipe_connect = 7,
    signal_wait = 8,
    system_info_wait = 9,
    worker_op = 10,
    watch_read = 11,
};

pub const WorkOpKind = enum(u8) {
    none = 0,
    path_open = 1,
    dir_read = 2,
    path_stat = 3,
    path_link = 4,
    path_symlink = 5,
    path_readlink = 6,
    path_chmod = 7,
    path_set_times = 8,
    path_remove = 9,
    path_mkdir = 10,
    path_rename = 11,
    handle_truncate = 12,
    seek = 13,
    net_cert_verify = 14,
    net_open = 15,
    net_lookup = 16,
};

pub const ModeOverrideEntry = struct {
    next: ?*ModeOverrideEntry = null,
    key_len: usize = 0,
    mode: u32 = 0,
};

pub const PendingOp = struct {
    used: bool = false,
    prev: ?*PendingOp = null,
    next: ?*PendingOp = null,
    kind: OpKind = .none,
    work_kind: WorkOpKind = .none,
    guest_ov: ?*pal_abi.Overlapped = null,
    handle_token: u64 = 0,
    held_handle: ?*HandleEntry = null,
    sock_fd: usize = 0,
    pal_state: ?*anyopaque = null,
    buf: ?[*]u8 = null,
    len: usize = 0,
    staging_buf: ?[*]u8 = null,
    staging_len: usize = 0,
    buf2: ?[*]const u8 = null,
    len2: usize = 0,
    flags: u32 = 0,
    arg_i64_a: i64 = 0,
    arg_u32_a: u32 = 0,
    arg_i64_b: i64 = 0,
    arg_u32_b: u32 = 0,
    positional: bool = false,
    offset: i64 = 0,
    deadline_ms: u64 = 0,
    canceled: bool = false,
    posted: bool = false,
    native_io: bool = false,
    is_udp: bool = false,
    file_offset: u64 = 0,
    advance_seq: bool = false,
    append_write: bool = false,
    worker_handle: win.HANDLE = null,
    wait_reg_handle: win.HANDLE = null,
    wsa_buf: WSABuf = .{},
    wsa_flags: u32 = 0,
    win_error: u32 = 0,
    win_ov: win.WinOverlapped = .{},
    res_ov: pal_abi.Overlapped = .{},
};

pub const AllocTrackEntry = struct {
    ptr: ?[*]u8 = null,
    size: usize = 0,
};

pub const AllocTrackNode = struct {
    next: ?*AllocTrackNode = null,
    entries: [64]AllocTrackEntry = @splat(.{}),
};

pub const PalState = struct {
    initialized: bool = false,
    shutting_down: u32 = 0,
    veh_handle: ?*anyopaque = null,
    alloc_track_inline: [64]AllocTrackEntry = @splat(.{}),
    alloc_track_head: ?*AllocTrackNode = null,
    rt_mem_base: ?[*]u8 = null,
    rt_mem_size: usize = 0,
    reload_pending: bool = false,
    reload_new_pal_base: ?[*]u8 = null,
    reload_new_pal_len: usize = 0,
    reload_new_pal_code_len: usize = 0,
    reload_payload_base: ?[*]u8 = null,
    reload_payload_len: usize = 0,
    reload_state_ptr: ?[*]u8 = null,
    reload_state_len: usize = 0,
    reload_state_consumed: bool = false,
    host: win.WindowsPlatformHost = undefined,
    kernel32: ?*anyopaque = null,
    ws2_32: ?*anyopaque = null,
    mswsock: ?*anyopaque = null,
    crypt32: ?*anyopaque = null,
    bcrypt: ?*anyopaque = null,
    user32: ?*anyopaque = null,
    advapi32: ?*anyopaque = null,
    iocp: win.HANDLE = null,
    stdin_h: win.HANDLE = null,
    stdout_h: win.HANDLE = null,
    stderr_h: win.HANDLE = null,
    stdin_thread: win.HANDLE = null,
    stdin_req_event: win.HANDLE = null,
    stdin_op: ?*PendingOp = null,
    p_create_event_w: ?*const fn (?*anyopaque, i32, i32, ?[*:0]const u16) callconv(win.win_cc) win.HANDLE = null,
    p_set_event: ?*const fn (win.HANDLE) callconv(win.win_cc) i32 = null,
    p_register_wait: ?*const fn (*win.HANDLE, win.HANDLE, *const fn (?*anyopaque, u8) callconv(win.win_cc) void, ?*anyopaque, u32, u32) callconv(win.win_cc) i32 = null,
    p_unregister_wait_ex: ?*const fn (win.HANDLE, win.HANDLE) callconv(win.win_cc) i32 = null,
    p_qpc: ?*const fn (*i64) callconv(win.win_cc) i32 = null,
    p_qpf: ?*const fn (*i64) callconv(win.win_cc) i32 = null,
    qpc_freq: u64 = 0,
    next_token: u64 = 3,
    pal_heap: win.HANDLE = null,
    fail_alloc: bool = false,
    fail_pool_alloc: bool = false,
    free_handles_head: ?*HandleEntry = null,
    free_ops_head: ?*PendingOp = null,
    active_handles_head: ?*HandleEntry = null,
    active_ops_head: ?*PendingOp = null,
    pending_count: usize = 0,
    next_pipe_id: u64 = 1,
    wsa_started: bool = false,
    saved_in_mode: u32 = 0,
    has_saved_in_mode: bool = false,
    saved_out_mode: u32 = 0,
    has_saved_out_mode: bool = false,
    system_info_hash: u64 = 0,
    has_system_info_hash: bool = false,
    system_info_version: u32 = 1,
    pool_ptr: ?*worker_pool.WinWorkerPool = null,
    net_pool_ptr: ?*worker_pool.WinWorkerPool = null,
    handles_srw: usize = 0,
    mode_srw: usize = 0,
    mode_overrides_head: ?*ModeOverrideEntry = null,
    ops_srw: usize = 0,
    dll_srw: usize = 0,
    p_acquire_srw: ?*const fn (*usize) callconv(win.win_cc) void = null,
    p_release_srw: ?*const fn (*usize) callconv(win.win_cc) void = null,
    p_heap_create: ?*const fn (u32, usize, usize) callconv(win.win_cc) win.HANDLE = null,
    p_heap_alloc: ?*const fn (win.HANDLE, u32, usize) callconv(win.win_cc) ?[*]u8 = null,
    p_heap_realloc: ?*const fn (win.HANDLE, u32, ?*anyopaque, usize) callconv(win.win_cc) ?[*]u8 = null,
    p_heap_free: ?*const fn (win.HANDLE, u32, ?*anyopaque) callconv(win.win_cc) i32 = null,

    // Resolved kernel32 functions
    p_get_std_handle: ?*const fn (u32) callconv(win.win_cc) win.HANDLE = null,
    p_read_file: ?*const fn (win.HANDLE, ?[*]u8, u32, ?*u32, ?*win.WinOverlapped) callconv(win.win_cc) i32 = null,
    p_write_file: ?*const fn (win.HANDLE, ?[*]const u8, u32, ?*u32, ?*win.WinOverlapped) callconv(win.win_cc) i32 = null,
    p_get_current_process: ?*const fn () callconv(win.win_cc) win.HANDLE = null,
    p_get_last_error: ?*const fn () callconv(win.win_cc) u32 = null,
    p_flush_icache: ?*const fn (win.HANDLE, ?*const anyopaque, usize) callconv(win.win_cc) i32 = null,
    p_exit_process: ?*const fn (i32) callconv(win.win_cc) noreturn = null,
    p_virtual_alloc: ?*const fn (?*anyopaque, usize, u32, u32) callconv(win.win_cc) ?[*]u8 = null,
    p_virtual_protect: ?*const fn (?*anyopaque, usize, u32, *u32) callconv(win.win_cc) i32 = null,
    p_virtual_free: ?*const fn (?*anyopaque, usize, u32) callconv(win.win_cc) i32 = null,
    p_close_handle: ?*const fn (win.HANDLE) callconv(win.win_cc) i32 = null,
    p_create_file_w: ?*const fn ([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, win.HANDLE) callconv(win.win_cc) win.HANDLE = null,
    p_create_named_pipe_w: ?*const fn ([*:0]const u16, u32, u32, u32, u32, u32, u32, ?*anyopaque) callconv(win.win_cc) win.HANDLE = null,
    p_connect_named_pipe: ?*const fn (win.HANDLE, *win.WinOverlapped) callconv(win.win_cc) i32 = null,
    p_cancel_io_ex: ?*const fn (win.HANDLE, ?*win.WinOverlapped) callconv(win.win_cc) i32 = null,
    p_get_overlapped_result: ?*const fn (win.HANDLE, *win.WinOverlapped, *u32, i32) callconv(win.win_cc) i32 = null,
    p_cancel_sync_io: ?*const fn (win.HANDLE) callconv(win.win_cc) i32 = null,
    p_wait_single: ?*const fn (win.HANDLE, u32) callconv(win.win_cc) u32 = null,
    p_set_file_pointer_ex: ?*const fn (win.HANDLE, i64, ?*i64, u32) callconv(win.win_cc) i32 = null,
    p_set_end_of_file: ?*const fn (win.HANDLE) callconv(win.win_cc) i32 = null,
    p_get_file_size_ex: ?*const fn (win.HANDLE, *i64) callconv(win.win_cc) i32 = null,
    p_mb_to_wide: ?*const fn (u32, u32, [*]const u8, i32, ?[*]u16, i32) callconv(win.win_cc) i32 = null,
    p_wide_to_mb: ?*const fn (u32, u32, [*]const u16, i32, ?[*]u8, i32, ?[*]const u8, ?*i32) callconv(win.win_cc) i32 = null,
    p_get_tick_count64: ?*const fn () callconv(win.win_cc) u64 = null,
    p_get_system_time_ft: ?*const fn (*win.FileTime) callconv(win.win_cc) void = null,
    p_sleep: ?*const fn (u32) callconv(win.win_cc) void = null,
    p_create_iocp: ?*const fn (win.HANDLE, win.HANDLE, usize, u32) callconv(win.win_cc) win.HANDLE = null,
    p_get_queued_ex: ?*const fn (win.HANDLE, [*]win.OverlappedEntry, u32, *u32, u32, i32) callconv(win.win_cc) i32 = null,
    p_post_queued: ?*const fn (win.HANDLE, u32, usize, ?*win.WinOverlapped) callconv(win.win_cc) i32 = null,
    p_create_thread: ?*const fn (?*anyopaque, usize, *const fn (?*anyopaque) callconv(win.win_cc) u32, ?*anyopaque, u32, ?*u32) callconv(win.win_cc) win.HANDLE = null,
    p_get_file_type: ?*const fn (win.HANDLE) callconv(win.win_cc) u32 = null,
    p_get_proc_address: ?*const fn (?*anyopaque, [*:0]const u8) callconv(win.win_cc) ?*anyopaque = null,
    p_load_library_a: ?*const fn ([*:0]const u8) callconv(win.win_cc) ?*anyopaque = null,
    p_get_file_attributes_ex_w: ?*const fn ([*:0]const u16, u32, *win.Win32FileAttributeData) callconv(win.win_cc) i32 = null,
    p_get_file_attributes_w: ?*const fn ([*:0]const u16) callconv(win.win_cc) u32 = null,
    p_find_first_file_w: ?*const fn ([*:0]const u16, *win.Win32FindDataW) callconv(win.win_cc) win.HANDLE = null,
    p_find_next_file_w: ?*const fn (win.HANDLE, *win.Win32FindDataW) callconv(win.win_cc) i32 = null,
    p_find_close: ?*const fn (win.HANDLE) callconv(win.win_cc) i32 = null,
    p_create_directory_w: ?*const fn ([*:0]const u16, ?*anyopaque) callconv(win.win_cc) i32 = null,
    p_remove_directory_w: ?*const fn ([*:0]const u16) callconv(win.win_cc) i32 = null,
    p_delete_file_w: ?*const fn ([*:0]const u16) callconv(win.win_cc) i32 = null,
    p_move_file_ex_w: ?*const fn ([*:0]const u16, [*:0]const u16, u32) callconv(win.win_cc) i32 = null,
    p_create_hard_link_w: ?*const fn ([*:0]const u16, [*:0]const u16, ?*anyopaque) callconv(win.win_cc) i32 = null,
    p_create_symbolic_link_w: ?*const fn ([*:0]const u16, [*:0]const u16, u32) callconv(win.win_cc) u8 = null,
    p_get_file_info_by_handle: ?*const anyopaque = null,
    p_set_file_time: ?*const anyopaque = null,
    rt_header_addr: usize = 0,
};

pub fn resolveKernel32(s: *PalState, name: [*:0]const u8) ?*anyopaque {
    const k32 = s.kernel32 orelse return null;
    if (s.p_get_proc_address) |gp| return gp(k32, name);
    const gp = s.host.get_proc_address orelse return null;
    return gp(k32, name);
}

pub fn resolveDll(s: *PalState, mod_slot: *?*anyopaque, dll: [*:0]const u8, name: [*:0]const u8) ?*anyopaque {
    if (s.p_get_proc_address == null and s.host.get_proc_address == null) return null;
    var m = @atomicLoad(?*anyopaque, mod_slot, .acquire);
    if (m == null) {
        if (s.p_acquire_srw) |acq| acq(&s.dll_srw);
        defer if (s.p_release_srw) |rel| rel(&s.dll_srw);
        m = @atomicLoad(?*anyopaque, mod_slot, .acquire);
        if (m == null) {
            const loaded = if (s.p_load_library_a) |lla|
                lla(dll)
            else if (s.host.load_library) |ll|
                ll(dll)
            else
                null;
            @atomicStore(?*anyopaque, mod_slot, loaded, .release);
            m = loaded;
        }
    }
    const mod = m orelse return null;
    if (s.p_get_proc_address) |gp| return gp(mod, name);
    const gp = s.host.get_proc_address orelse return null;
    return gp(mod, name);
}

pub fn completeInline(ov: *pal_abi.Overlapped, err: u32, continued: u64, result_ext: u64) void {
    ov.@"error" = err;
    ov.continued = continued;
    ov.result_ext = result_ext;
    @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
}

pub fn allocNative(s: *PalState, bytes_needed: usize) ?*anyopaque {
    if (s.fail_alloc) return null;
    if (s.pal_heap != null) {
        if (s.p_heap_alloc) |ha| {
            return @ptrCast(ha(s.pal_heap, 0, @max(bytes_needed, 1)));
        }
    }
    if (s.p_virtual_alloc) |va| {
        return va(null, bytes_needed, 0x3000, 0x04);
    } else if (s.host.alloc) |alloc| {
        return alloc(bytes_needed);
    }
    if (builtin.is_test) {
        const slice = std.heap.page_allocator.alloc(u8, @max(bytes_needed, 1)) catch return null;
        return slice.ptr;
    }
    return null;
}

pub fn freeWideAlloc(s: *PalState, raw: *anyopaque) void {
    if (s.pal_heap != null) {
        if (s.p_heap_free) |hf| {
            _ = hf(s.pal_heap, 0, raw);
            return;
        }
    }
    if (s.p_virtual_free) |vf| {
        _ = vf(raw, 0, 0x8000);
    } else if (s.host.free) |free| {
        free(raw);
    }
}

pub fn utf8ToWideAlloc(s: *PalState, ptr: [*]const u8, len: usize) ?[*:0]u16 {
    const mb = s.p_mb_to_wide orelse return null;
    if (len == 0 or len > 32767) return null;
    const wlen = mb(65001, 0, ptr, @intCast(len), null, 0);
    if (wlen <= 0) return null;
    const bytes_needed = @as(usize, @intCast(wlen + 1)) * 2;
    const raw = allocNative(s, bytes_needed) orelse return null;
    const wbuf: [*]u16 = @ptrCast(@alignCast(raw));
    const written = mb(65001, 0, ptr, @intCast(len), wbuf, wlen);
    if (written <= 0) {
        freeWideAlloc(s, raw);
        return null;
    }
    wbuf[@intCast(written)] = 0;
    return @ptrCast(wbuf);
}

pub fn utf8ToWideBuf(s: *PalState, ptr: [*]const u8, len: usize, stack: *[512]u16) ?[*:0]u16 {
    const mb = s.p_mb_to_wide orelse return null;
    if (len == 0 or len > 32767) return null;
    if (std.mem.indexOfScalar(u8, ptr[0..len], 0) != null) return null;
    if (len < 512) {
        const n = mb(65001, 0, ptr, @intCast(len), stack, 511);
        if (n > 0 and n < 512) {
            stack[@intCast(n)] = 0;
            return @ptrCast(stack);
        }
    }
    return utf8ToWideAlloc(s, ptr, len);
}

pub fn freeWideBuf(s: *PalState, stack: *const [512]u16, wpath: [*:0]const u16) void {
    if (@intFromPtr(wpath) != @intFromPtr(stack)) {
        freeWideAlloc(s, @ptrCast(@constCast(wpath)));
    }
}

const builtin = @import("builtin");

fn allocSlotBytes(s: *PalState, bytes: usize) ?*anyopaque {
    if (s.fail_alloc or s.fail_pool_alloc) return null;
    if (s.pal_heap != null) {
        if (s.p_heap_alloc) |ha| {
            return @ptrCast(ha(s.pal_heap, 0, bytes));
        }
    }
    if (s.p_virtual_alloc) |va| {
        return va(null, bytes, 0x3000, 0x04);
    }
    if (builtin.is_test) {
        const slice = std.heap.page_allocator.alloc(u8, bytes) catch return null;
        return slice.ptr;
    }
    return null;
}

pub fn wideToUtf8(s: *PalState, wptr: [*]const u16, wlen: i32, out: [*]u8, cap: usize) usize {
    const wb = s.p_wide_to_mb orelse return 0;
    if (cap == 0) return 0;
    const n = wb(65001, 0, wptr, wlen, out, @intCast(@min(cap, 0x7fff_ffff)), null, null);
    if (n <= 0) return 0;
    return @intCast(n);
}

pub fn lockHandles(s: *PalState) void {
    if (s.p_acquire_srw) |acq| acq(&s.handles_srw);
}

pub fn unlockHandles(s: *PalState) void {
    if (s.p_release_srw) |rel| rel(&s.handles_srw);
}

pub const ClosedHandleSnapshot = struct {
    is_pty: bool = false,
    pty_read: win.HANDLE = null,
    pty_write: win.HANDLE = null,
    is_dir: bool = false,
    dir_find: win.HANDLE = win.INVALID_HANDLE_VALUE,
    dir_path_w: ?[*:0]u16 = null,
    watch_handle: win.HANDLE = null,
    is_socket: bool = false,
    raw_handle: win.HANDLE = null,
};

pub fn closeHandleSnapshot(s: *PalState, snap: ClosedHandleSnapshot) void {
    if (snap.watch_handle != null and snap.watch_handle != win.INVALID_HANDLE_VALUE) {
        if (s.p_close_handle) |ch| _ = ch(snap.watch_handle);
    }
    if (snap.is_pty) {
        if (snap.raw_handle != null) {
            if (resolveKernel32(s, "ClosePseudoConsole")) |p_cpc| {
                const ClosePconFn = *const fn (win.HANDLE) callconv(win.win_cc) void;
                const cpc: ClosePconFn = @ptrCast(@alignCast(p_cpc));
                cpc(snap.raw_handle);
            }
        }
        if (s.p_close_handle) |ch| {
            if (snap.pty_read != null) _ = ch(snap.pty_read);
            if (snap.pty_write != null) _ = ch(snap.pty_write);
        }
    } else if (snap.is_dir) {
        if (snap.dir_find != win.INVALID_HANDLE_VALUE) {
            if (s.p_find_close) |fc| {
                _ = fc(snap.dir_find);
            } else if (resolveKernel32(s, "FindClose")) |p_fc| {
                const FindCloseFn = *const fn (win.HANDLE) callconv(win.win_cc) i32;
                const fc: FindCloseFn = @ptrCast(@alignCast(p_fc));
                _ = fc(snap.dir_find);
            }
        }
        if (snap.dir_path_w) |p| {
            freeWideAlloc(s, @ptrCast(@constCast(p)));
        }
    } else if (snap.is_socket) {
        if (resolveDll(s, &s.ws2_32, "ws2_32.dll", "closesocket")) |p_cs| {
            const CloseSockFn = *const fn (usize) callconv(win.win_cc) i32;
            const cs: CloseSockFn = @ptrCast(@alignCast(p_cs));
            _ = cs(@intFromPtr(snap.raw_handle));
        }
    } else if (snap.raw_handle != null and snap.raw_handle != win.INVALID_HANDLE_VALUE) {
        if (s.p_close_handle) |ch| _ = ch(snap.raw_handle);
    }
}

pub fn snapshotHandleLocked(h: *const HandleEntry) ClosedHandleSnapshot {
    return .{
        .is_pty = h.is_pty,
        .pty_read = h.pty_read,
        .pty_write = h.pty_write,
        .is_dir = h.is_dir,
        .dir_find = h.dir_find,
        .dir_path_w = h.dir_path_w,
        .watch_handle = h.watch_handle,
        .is_socket = h.is_socket,
        .raw_handle = h.handle,
    };
}

pub fn findHandleLocked(s: *PalState, token: u64) ?*HandleEntry {
    if (token < 3) return null;
    var cur = s.active_handles_head;
    while (cur) |h| : (cur = h.next) {
        if (h.used and !h.closing and h.token == token) return h;
    }
    return null;
}

pub fn findHandle(s: *PalState, token: u64) ?*HandleEntry {
    if (token < 3) return null;
    lockHandles(s);
    defer unlockHandles(s);
    return findHandleLocked(s, token);
}

pub fn acquireHandle(s: *PalState, token: u64) ?*HandleEntry {
    if (token < 3) return null;
    lockHandles(s);
    defer unlockHandles(s);
    const h = findHandleLocked(s, token) orelse return null;
    h.ref_count += 1;
    return h;
}

pub fn releaseHandle(s: *PalState, h: *HandleEntry) void {
    var snap: ?ClosedHandleSnapshot = null;
    lockHandles(s);
    if (h.ref_count > 0) {
        h.ref_count -= 1;
    }
    if (h.used and h.closing and h.ref_count == 0) {
        snap = snapshotHandleLocked(h);
        freeHandleLocked(s, h);
    }
    unlockHandles(s);
    if (snap) |closed| {
        closeHandleSnapshot(s, closed);
    }
}

pub fn allocHandleLocked(s: *PalState) ?*HandleEntry {
    const h: *HandleEntry = if (s.free_handles_head) |fh| blk: {
        s.free_handles_head = fh.next;
        break :blk fh;
    } else blk: {
        const raw = allocSlotBytes(s, @sizeOf(HandleEntry)) orelse return null;
        break :blk @ptrCast(@alignCast(raw));
    };
    h.* = .{ .used = true, .token = s.next_token, .next = s.active_handles_head };
    if (s.active_handles_head) |head| head.prev = h;
    s.active_handles_head = h;
    s.next_token += 1;
    return h;
}

pub fn allocHandle(s: *PalState) ?*HandleEntry {
    lockHandles(s);
    defer unlockHandles(s);
    return allocHandleLocked(s);
}

pub fn freeHandleLocked(s: *PalState, h: *HandleEntry) void {
    if (!h.used) return;
    if (h.prev) |p| p.next = h.next else s.active_handles_head = h.next;
    if (h.next) |n| n.prev = h.prev;
    h.* = .{ .next = s.free_handles_head };
    s.free_handles_head = h;
}

pub fn freeHandle(s: *PalState, h: *HandleEntry) void {
    lockHandles(s);
    defer unlockHandles(s);
    freeHandleLocked(s, h);
}

pub fn allocOp(s: *PalState) ?*PendingOp {
    if (s.p_acquire_srw) |acq| acq(&s.ops_srw);
    defer if (s.p_release_srw) |rel| rel(&s.ops_srw);
    const op: *PendingOp = if (s.free_ops_head) |fo| blk: {
        s.free_ops_head = fo.next;
        break :blk fo;
    } else blk: {
        const raw = allocSlotBytes(s, @sizeOf(PendingOp)) orelse return null;
        break :blk @ptrCast(@alignCast(raw));
    };
    op.* = .{ .used = true, .next = s.active_ops_head };
    if (s.active_ops_head) |head| head.prev = op;
    s.active_ops_head = op;
    s.pending_count += 1;
    return op;
}

pub fn freeOp(s: *PalState, op: *PendingOp) void {
    if (s.p_acquire_srw) |acq| acq(&s.ops_srw);
    defer if (s.p_release_srw) |rel| rel(&s.ops_srw);
    if (op.used) {
        if (op.prev) |p| p.next = op.next else s.active_ops_head = op.next;
        if (op.next) |n| n.prev = op.prev;
        if (s.pending_count > 0) s.pending_count -= 1;
        op.* = .{ .next = s.free_ops_head };
        s.free_ops_head = op;
    }
}
