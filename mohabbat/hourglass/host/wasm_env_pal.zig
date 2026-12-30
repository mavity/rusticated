//! Rusticated `"env"` WASM import bridge exposing a `PalAbiTable` and a
//! `@wasmMemoryGrow`-backed `BackingVtable` so `LinuxGuest` + `Sv48Mmu` +
//! `SoftTlb` run identically inside `hourglass-wasm32.wasm` (browser & Node.js)
//! with zero JSPI and zero Asyncify.

const std = @import("std");
const pal_abi = @import("pal_abi");
const hg = @import("hourglass");

pub const env = struct {
    pub extern "env" fn host_panic(msg_ptr: [*]const u8, msg_len: u32) void;
    pub extern "env" fn rusticated_debug(val: i32) void;
    pub extern "env" fn process_exit(code: i32, req_ptr: usize) u32;
    pub extern "env" fn get_time() i64;
    pub extern "env" fn get_random(buf_ptr: [*]u8, buf_len: u32) void;
    pub extern "env" fn get_args(buf_ptr: ?[*]u8, buf_cap: u32) i64;
    pub extern "env" fn get_env(buf_ptr: ?[*]u8, buf_cap: u32) i64;
    pub extern "env" fn get_cwd(buf_ptr: ?[*]u8, buf_cap: u32) i64;
    pub extern "env" fn set_cwd(path_ptr: [*]const u8, path_len: u32) u32;
    pub extern "env" fn get_platform_info(out_ptr: [*]u8, out_cap: u32) u32;
    pub extern "env" fn timer_set(ov: *pal_abi.Overlapped, delay_ms: u32) void;
    pub extern "env" fn cancel(ov: *pal_abi.Overlapped) void;
    pub extern "env" fn read(ov: *pal_abi.Overlapped, handle: u64, buf_ptr: [*]u8, buf_len: u32) void;
    pub extern "env" fn write(ov: *pal_abi.Overlapped, handle: u64, buf_ptr: [*]const u8, buf_len: u32) void;
    pub extern "env" fn seek(ov: *pal_abi.Overlapped, handle: u64, offset: i64, whence: u32) void;
    pub extern "env" fn handle_truncate(ov: *pal_abi.Overlapped, handle: u64, size: i64) void;
    pub extern "env" fn handle_close(handle: u64) void;
    pub extern "env" fn path_open(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, path_len: u32, flags: u32) void;
    pub extern "env" fn dir_read(ov: *pal_abi.Overlapped, handle: u64, buf_ptr: [*]u8, buf_len: u32) void;
    pub extern "env" fn path_stat(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, path_len: u32, flags: u32, out_ptr: [*]u8, out_len: u32) void;
    pub extern "env" fn path_link(ov: *pal_abi.Overlapped, src_ptr: [*]const u8, src_len: u32, dst_ptr: [*]const u8, dst_len: u32, flags: u32) void;
    pub extern "env" fn path_symlink(ov: *pal_abi.Overlapped, target_ptr: [*]const u8, target_len: u32, link_ptr: [*]const u8, link_len: u32, kind: u32) void;
    pub extern "env" fn path_readlink(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, path_len: u32, out_ptr: [*]u8, out_len: u32) void;
    pub extern "env" fn path_chmod(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, path_len: u32, mode: u32) void;
    pub extern "env" fn path_set_times(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, path_len: u32, atime_sec: i64, atime_nsec: u32, mtime_sec: i64, mtime_nsec: u32, flags: u32) void;
    pub extern "env" fn path_remove(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, path_len: u32, flags: u32) void;
    pub extern "env" fn path_mkdir(ov: *pal_abi.Overlapped, path_ptr: [*]const u8, path_len: u32, mode: u32) void;
    pub extern "env" fn path_rename(ov: *pal_abi.Overlapped, old_ptr: [*]const u8, old_len: u32, new_ptr: [*]const u8, new_len: u32) void;
    pub extern "env" fn net_open(ov: *pal_abi.Overlapped, addr_ptr: [*]const u8, addr_len: u32, port: u32, flags: u32) void;
    pub extern "env" fn net_accept(ov: *pal_abi.Overlapped, listener_handle: u64) void;
    pub extern "env" fn net_lookup(ov: *pal_abi.Overlapped, host_ptr: [*]const u8, host_len: u32, out_ptr: [*]u8, out_len: u32) void;
    pub extern "env" fn net_cert_verify(ov: *pal_abi.Overlapped, host_ptr: [*]const u8, host_len: u32, chain_ptr: [*]const u8, chain_len: u32) void;
    pub extern "env" fn kw_host_jit_caps() u32;
    pub extern "env" fn kw_host_jit_compile(wasm_ptr: [*]const u8, wasm_len: u32, slot: u32, flags: u32) i32;
    pub extern "env" fn kw_host_jit_free(slot: u32) void;
    pub extern "env" fn process_spawn(ov: *pal_abi.Overlapped, cfg_ptr: [*]const u8, cfg_len: u32) void;
    pub extern "env" fn process_pipe(ov: *pal_abi.Overlapped) void;
    pub extern "env" fn process_wait(ov: *pal_abi.Overlapped, proc_handle: u64) void;
    pub extern "env" fn process_signal(proc_handle: u64, signum: u32) void;
    pub extern "env" fn signal_wait(ov: *pal_abi.Overlapped, signum: u32) void;
    pub extern "env" fn tty_set_mode(handle: u64, mode: u32) void;
    pub extern "env" fn tty_get_size(handle: u64) u32;
    pub extern "env" fn tty_set_size(handle: u64, cols: u32, rows: u32) u32;
    pub extern "env" fn fd_isatty(fd: u32) u32;
    pub extern "env" fn watch_read(ov: *pal_abi.Overlapped, handle: u64, buf_ptr: [*]u8, buf_len: u32) void;
};

/// Size-classed free-list + `@wasmMemoryGrow`-backed allocator for `wasm32-freestanding`.
/// Reclaims freed slabs, `IrFunc` buffers, and temporary allocations cleanly.
pub const WasmLinearAlloc = struct {
    const FreeNode = struct {
        next: ?*FreeNode,
        size: usize,
    };

    var cur_ptr: usize = 0;
    var end_ptr: usize = 0;
    var free_list: ?*FreeNode = null;

    pub fn alloc(_: ?*anyopaque, size: usize, alignment: usize) ?[*]u8 {
        const align_b = @max(alignment, 16);
        const want = std.mem.alignForward(usize, @max(size, @sizeOf(FreeNode)), 16);

        // First-fit reuse from freed blocks (exact alignment check).
        var prev: ?*FreeNode = null;
        var cur = free_list;
        while (cur) |node| {
            const addr = @intFromPtr(node);
            if (node.size >= want and (addr & (align_b - 1)) == 0) {
                if (prev) |p| p.next = node.next else free_list = node.next;
                return @ptrFromInt(addr);
            }
            prev = node;
            cur = node.next;
        }

        if (cur_ptr != 0) {
            const aligned = std.mem.alignForward(usize, cur_ptr, align_b);
            if (aligned + want <= end_ptr) {
                cur_ptr = aligned + want;
                return @ptrFromInt(aligned);
            }
        }
        const need = want + align_b;
        const pages = (need + 65535) / 65536;
        const prev_pages = @wasmMemoryGrow(0, pages);
        if (prev_pages < 0) return null;
        const base: usize = @as(usize, @intCast(prev_pages)) * 65536;
        const aligned = std.mem.alignForward(usize, base, align_b);
        cur_ptr = aligned + want;
        end_ptr = base + pages * 65536;
        return @ptrFromInt(aligned);
    }

    pub fn free(_: ?*anyopaque, ptr: [*]u8, size: usize) void {
        if (size < @sizeOf(FreeNode)) return;
        const addr = @intFromPtr(ptr);
        if ((addr & (@alignOf(FreeNode) - 1)) != 0) return;
        const node: *FreeNode = @ptrCast(@alignCast(ptr));
        node.* = .{ .next = free_list, .size = size };
        free_list = node;
    }

    pub fn vtable() hg.arena.BackingVtable {
        return .{ .ctx = null, .alloc_fn = alloc, .free_fn = free };
    }
};

// Shared linear-memory allocator hooks called by Rust `brush_bridge` `#[global_allocator]`
// so Rust and Zig share one `@wasmMemoryGrow` arena inside `ddlj.wasm`.
export fn ddlj_rust_alloc(size: usize, align_bytes: usize) callconv(.c) ?[*]u8 {
    return WasmLinearAlloc.alloc(null, size, align_bytes);
}

export fn ddlj_rust_free(ptr: [*]u8, size: usize, _: usize) callconv(.c) void {
    WasmLinearAlloc.free(null, ptr, size);
}

export fn ddlj_rust_realloc(ptr: [*]u8, old_size: usize, align_bytes: usize, new_size: usize) callconv(.c) ?[*]u8 {
    const dst = WasmLinearAlloc.alloc(null, new_size, align_bytes) orelse return null;
    const copy_n = @min(old_size, new_size);
    if (copy_n > 0) @memcpy(dst[0..copy_n], ptr[0..copy_n]);
    WasmLinearAlloc.free(null, ptr, old_size);
    return dst;
}

fn palAlloc(size: usize, alignment: usize, _: u32) callconv(pal_abi.pal_cc) ?[*]u8 {
    return WasmLinearAlloc.alloc(null, size, alignment);
}
fn palProtect(_: [*]u8, _: usize, _: u32) callconv(pal_abi.pal_cc) i32 {
    return 0;
}
fn palFree(ptr: [*]u8, size: usize) callconv(pal_abi.pal_cc) void {
    WasmLinearAlloc.free(null, ptr, size);
}
fn palFlush(_: [*]const u8, _: usize) callconv(pal_abi.pal_cc) void {}
fn palPanic(p: [*]const u8, n: usize) callconv(pal_abi.pal_cc) noreturn {
    env.host_panic(p, @truncate(n));
    @trap();
}
fn palDebug(v: i32) callconv(pal_abi.pal_cc) void {
    env.rusticated_debug(v);
}
fn palExit(code: i32, req: ?*const pal_abi.ReloadRequest) callconv(pal_abi.pal_cc) u32 {
    return env.process_exit(code, if (req) |r| @intFromPtr(r) else 0);
}
fn palGetTime() callconv(pal_abi.pal_cc) u64 {
    return @bitCast(env.get_time());
}
fn palGetRandom(p: [*]u8, n: usize) callconv(pal_abi.pal_cc) void {
    env.get_random(p, @truncate(n));
}
fn palGetArgs(p: [*]u8, n: usize) callconv(pal_abi.pal_cc) u64 {
    return @bitCast(env.get_args(p, @truncate(n)));
}
fn palGetEnv(p: [*]u8, n: usize) callconv(pal_abi.pal_cc) u64 {
    return @bitCast(env.get_env(p, @truncate(n)));
}
fn palGetCwd(p: [*]u8, n: usize) callconv(pal_abi.pal_cc) u64 {
    return @bitCast(env.get_cwd(p, @truncate(n)));
}
fn palSetCwd(p: [*]const u8, n: usize) callconv(pal_abi.pal_cc) u32 {
    return env.set_cwd(p, @truncate(n));
}
fn palGetPlat(p: [*]u8, n: usize) callconv(pal_abi.pal_cc) u32 {
    return env.get_platform_info(p, @truncate(n));
}
fn palTimerSet(ov: *pal_abi.Overlapped, ms: u32) callconv(pal_abi.pal_cc) void {
    env.timer_set(ov, ms);
}
fn palCancel(ov: *pal_abi.Overlapped) callconv(pal_abi.pal_cc) void {
    env.cancel(ov);
}
fn palRead(ov: *pal_abi.Overlapped, h: u64, p: [*]u8, n: usize) callconv(pal_abi.pal_cc) void {
    env.read(ov, h, p, @truncate(n));
}
fn palWrite(ov: *pal_abi.Overlapped, h: u64, p: [*]const u8, n: usize) callconv(pal_abi.pal_cc) void {
    env.write(ov, h, p, @truncate(n));
}
fn palSeek(ov: *pal_abi.Overlapped, h: u64, off: i64, w: u32) callconv(pal_abi.pal_cc) void {
    env.seek(ov, h, off, w);
}
fn palTrunc(ov: *pal_abi.Overlapped, h: u64, sz: i64) callconv(pal_abi.pal_cc) void {
    env.handle_truncate(ov, h, sz);
}
fn palClose(h: u64) callconv(pal_abi.pal_cc) void {
    env.handle_close(h);
}
fn palPathOpen(ov: *pal_abi.Overlapped, p: [*]const u8, n: usize, fl: u32) callconv(pal_abi.pal_cc) void {
    env.path_open(ov, p, @truncate(n), fl);
}
fn palDirRead(ov: *pal_abi.Overlapped, h: u64, p: [*]u8, n: usize) callconv(pal_abi.pal_cc) void {
    env.dir_read(ov, h, p, @truncate(n));
}
fn palPathStat(ov: *pal_abi.Overlapped, p: [*]const u8, n: usize, fl: u32, o: [*]u8, ol: usize) callconv(pal_abi.pal_cc) void {
    env.path_stat(ov, p, @truncate(n), fl, o, @truncate(ol));
}
fn palPathLink(ov: *pal_abi.Overlapped, s: [*]const u8, sl: usize, d: [*]const u8, dl: usize, fl: u32) callconv(pal_abi.pal_cc) void {
    env.path_link(ov, s, @truncate(sl), d, @truncate(dl), fl);
}
fn palPathSymlink(ov: *pal_abi.Overlapped, t: [*]const u8, tl: usize, l: [*]const u8, ll: usize, k: u32) callconv(pal_abi.pal_cc) void {
    env.path_symlink(ov, t, @truncate(tl), l, @truncate(ll), k);
}
fn palPathReadlink(ov: *pal_abi.Overlapped, p: [*]const u8, n: usize, o: [*]u8, ol: usize) callconv(pal_abi.pal_cc) void {
    env.path_readlink(ov, p, @truncate(n), o, @truncate(ol));
}
fn palPathChmod(ov: *pal_abi.Overlapped, p: [*]const u8, n: usize, m: u32) callconv(pal_abi.pal_cc) void {
    env.path_chmod(ov, p, @truncate(n), m);
}
fn palPathSetTimes(ov: *pal_abi.Overlapped, p: [*]const u8, n: usize, a_s: i64, a_ns: u32, m_s: i64, m_ns: u32, fl: u32) callconv(pal_abi.pal_cc) void {
    env.path_set_times(ov, p, @truncate(n), a_s, a_ns, m_s, m_ns, fl);
}
fn palPathRemove(ov: *pal_abi.Overlapped, p: [*]const u8, n: usize, fl: u32) callconv(pal_abi.pal_cc) void {
    env.path_remove(ov, p, @truncate(n), fl);
}
fn palPathMkdir(ov: *pal_abi.Overlapped, p: [*]const u8, n: usize, m: u32) callconv(pal_abi.pal_cc) void {
    env.path_mkdir(ov, p, @truncate(n), m);
}
fn palPathRename(ov: *pal_abi.Overlapped, o: [*]const u8, ol: usize, n: [*]const u8, nl: usize) callconv(pal_abi.pal_cc) void {
    env.path_rename(ov, o, @truncate(ol), n, @truncate(nl));
}
fn palNetOpen(ov: *pal_abi.Overlapped, a: [*]const u8, al: usize, port: u32, fl: u32) callconv(pal_abi.pal_cc) void {
    env.net_open(ov, a, @truncate(al), port, fl);
}
fn palNetAccept(ov: *pal_abi.Overlapped, h: u64) callconv(pal_abi.pal_cc) void {
    env.net_accept(ov, h);
}
fn palNetLookup(ov: *pal_abi.Overlapped, h: [*]const u8, hl: usize, o: [*]u8, ol: usize) callconv(pal_abi.pal_cc) void {
    env.net_lookup(ov, h, @truncate(hl), o, @truncate(ol));
}
fn palNetCertVerify(ov: *pal_abi.Overlapped, h: [*]const u8, hl: usize, c: [*]const u8, cl: usize) callconv(pal_abi.pal_cc) void {
    env.net_cert_verify(ov, h, @truncate(hl), c, @truncate(cl));
}
fn palProcSpawn(ov: *pal_abi.Overlapped, c: [*]const u8, cl: usize) callconv(pal_abi.pal_cc) void {
    env.process_spawn(ov, c, @truncate(cl));
}
fn palProcPipe(ov: *pal_abi.Overlapped) callconv(pal_abi.pal_cc) void {
    env.process_pipe(ov);
}
fn palProcWait(ov: *pal_abi.Overlapped, h: u64) callconv(pal_abi.pal_cc) void {
    env.process_wait(ov, h);
}
fn palProcSignal(h: u64, sig: u32) callconv(pal_abi.pal_cc) void {
    env.process_signal(h, sig);
}
fn palSignalWait(ov: *pal_abi.Overlapped, sig: u32) callconv(pal_abi.pal_cc) void {
    env.signal_wait(ov, sig);
}
fn palTtySetMode(h: u64, m: u32) callconv(pal_abi.pal_cc) void {
    env.tty_set_mode(h, m);
}
fn palTtyGetSize(h: u64) callconv(pal_abi.pal_cc) u32 {
    return env.tty_get_size(h);
}
fn palTtySetSize(h: u64, c: u32, r: u32) callconv(pal_abi.pal_cc) u32 {
    return env.tty_set_size(h, c, r);
}
fn palFdIsatty(fd: u32) callconv(pal_abi.pal_cc) u32 {
    return env.fd_isatty(fd);
}
fn palSysInfoWait(ov: *pal_abi.Overlapped) callconv(pal_abi.pal_cc) void {
    hg.virtual_io.completeOverlapped(ov, pal_abi.ERROR_UNSUPPORTED, 0, 0);
}
fn palWatchRead(ov: *pal_abi.Overlapped, h: u64, p: [*]u8, n: usize) callconv(pal_abi.pal_cc) void {
    env.watch_read(ov, h, p, @truncate(n));
}

pub var table: pal_abi.PalAbiTable = .{
    .wasm_bytes = null,
    .wasm_len = 0,
    .kwemu_bytes = null,
    .kwemu_len = 0,
    .alloc_mem = palAlloc,
    .protect_mem = palProtect,
    .free_mem = palFree,
    .flush_icache = palFlush,
    .host_panic = palPanic,
    .rusticated_debug = palDebug,
    .process_exit = palExit,
    .get_time = palGetTime,
    .get_random = palGetRandom,
    .get_args = palGetArgs,
    .get_env = palGetEnv,
    .get_cwd = palGetCwd,
    .set_cwd = palSetCwd,
    .get_platform_info = palGetPlat,
    .timer_set = palTimerSet,
    .cancel = palCancel,
    .read = palRead,
    .write = palWrite,
    .seek = palSeek,
    .handle_truncate = palTrunc,
    .handle_close = palClose,
    .path_open = palPathOpen,
    .dir_read = palDirRead,
    .path_stat = palPathStat,
    .path_link = palPathLink,
    .path_symlink = palPathSymlink,
    .path_readlink = palPathReadlink,
    .path_chmod = palPathChmod,
    .path_set_times = palPathSetTimes,
    .path_remove = palPathRemove,
    .path_mkdir = palPathMkdir,
    .path_rename = palPathRename,
    .net_open = palNetOpen,
    .net_accept = palNetAccept,
    .net_lookup = palNetLookup,
    .net_cert_verify = palNetCertVerify,
    .process_spawn = palProcSpawn,
    .process_pipe = palProcPipe,
    .process_wait = palProcWait,
    .process_signal = palProcSignal,
    .signal_wait = palSignalWait,
    .tty_set_mode = palTtySetMode,
    .tty_get_size = palTtyGetSize,
    .tty_set_size = palTtySetSize,
    .fd_isatty = palFdIsatty,
    .system_info_wait = palSysInfoWait,
    .watch_read = palWatchRead,
};
