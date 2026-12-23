//! Rusticated WASM ABI (`env.*`) bindings for wasm32 guests.

const std = @import("std");

pub const FLAG_COMPLETED: u32 = 1 << 0;
pub const READ_FLAG_POSITIONAL: u32 = 1 << 24;
pub const WRITE_FLAG_POSITIONAL: u32 = 1 << 25;

pub const Overlapped = extern struct {
    flags: u32 = 0,
    err: u32 = 0,
    continued: u64 = 0,
    result_ext: u64 = 0,

    pub fn isComplete(self: *const Overlapped) bool {
        return (@as(*const volatile u32, &self.flags).* & FLAG_COMPLETED) != 0;
    }

    pub fn reset(self: *Overlapped) void {
        self.* = .{};
    }
};

pub const PositionalOverlapped = extern struct {
    base: Overlapped = .{},
    offset: u64 = 0,
};

pub const ProcessSpawnOverlapped = extern struct {
    base: Overlapped = .{},
    child_handle: u64 = 0,
    pty_handle: u64 = 0,
    in_handle: u64 = 0,
    out_handle: u64 = 0,
    err_handle: u64 = 0,
};

/// 112-byte little-endian layout matching `marshalAbiStat` in `washmhost/env_fs.go`.
pub const AbiStat = extern struct {
    kind: u32 = 0,
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    size: u64 = 0,
    modified_ns: i64 = 0,
    accessed_ns: i64 = 0,
    changed_ns: i64 = 0,
    created_ns: i64 = 0,
    nlink: u64 = 0,
    inode: u64 = 0,
    dev: u64 = 0,
    rdev: u64 = 0,
    blksize: i64 = 0,
    blocks: i64 = 0,
    valid_mask: u64 = 0,
};

pub const AbiMemorySlot = extern struct {
    kind: u8 = 0,
    flags: u8 = 0,
    _pad: [6]u8 = @splat(0),
    bytes: u64 = 0,
};

/// Host platform descriptor returned by `env.get_platform_info`.
pub const AbiPlatformInfo = extern struct {
    flags: u32 = 0,
    path_separator: u8 = '/',
    path_list_separator: u8 = ':',
    os_kind: u16 = 0,
    os_version: [4]u16 = @splat(0),
    cpu_type: u16 = 0,
    cpu_bitness: u8 = 0,
    _pad0: u8 = 0,
    os_name: [64]u8 = @splat(0),
    wasm_platform: [64]u8 = @splat(0),
    wasm_version: [4]u16 = @splat(0),
    wasm_version_str: [64]u8 = @splat(0),
    rusticated_name: [64]u8 = @splat(0),
    rusticated_version: [4]u16 = @splat(0),
    rusticated_version_str: [64]u8 = @splat(0),
    build_version: [64]u8 = @splat(0),
    build_time: [64]u8 = @splat(0),
    build_platform: [64]u8 = @splat(0),
    user_home_dir: [64]u8 = @splat(0),
    temp_dir: [64]u8 = @splat(0),
    _pad1: [4]u8 = @splat(0),
    memory_slots: [16]AbiMemorySlot = @splat(.{}),
    system_context_version: u32 = 0,
    locale: [64]u8 = @splat(0),
    time_zone: [64]u8 = @splat(0),
    keyboard_layout_id: [128]u8 = @splat(0),
    appearance: [32]u8 = @splat(0),
    power_source: [32]u8 = @splat(0),
    _pad2: [4]u8 = @splat(0),
    hostname: [64]u8 = @splat(0),

    pub fn cstr(field: []const u8) []const u8 {
        const end = std.mem.indexOfScalar(u8, field, 0) orelse field.len;
        return field[0..end];
    }
};

pub const STAT_FLAG_NOFOLLOW: u32 = 1;
pub const STAT_KIND_FILE: u32 = 1;
pub const STAT_KIND_DIR: u32 = 2;
pub const STAT_KIND_SYMLINK: u32 = 3;
pub const STAT_KIND_CHAR: u32 = 4;

// POSIX/Rusticated path_open flags (matching washmhost/env_fs.go)
pub const O_RDONLY: u32 = 0;
pub const O_WRONLY: u32 = 1;
pub const O_RDWR: u32 = 2;
pub const O_CREAT: u32 = 0x40;
pub const O_EXCL: u32 = 0x80;
pub const O_TRUNC: u32 = 0x200;
pub const O_APPEND: u32 = 0x400;
pub const O_DIRECTORY: u32 = 0x2000;

/// Map WASI/Rusticated errno to Linux aarch64 errno.
pub fn wasiToLinuxErrno(e: u32) i64 {
    return switch (e) {
        0 => 0,
        2 => 13, // EACCES
        8 => 9, // EBADF
        10 => 16, // EBUSY
        11 => 125, // ECANCELED
        20 => 17, // EEXIST
        21 => 14, // EFAULT
        28 => 22, // EINVAL
        29 => 5, // EIO
        31 => 21, // EISDIR
        32 => 40, // ELOOP
        33 => 24, // EMFILE
        37 => 36, // ENAMETOOLONG
        44 => 2, // ENOENT
        48 => 12, // ENOMEM
        51 => 28, // ENOSPC
        52 => 38, // ENOSYS
        54 => 20, // ENOTDIR
        55 => 39, // ENOTEMPTY
        58 => 95, // ENOTSUP
        63 => 1, // EPERM
        64 => 32, // EPIPE
        69 => 30, // EROFS
        70 => 29, // ESPIPE
        73 => 110, // ETIMEDOUT
        75 => 18, // EXDEV
        else => 5, // EIO
    };
}

// Synchronous env.* imports
pub extern "env" fn host_panic(msg_ptr: [*]const u8, msg_len: u32) void;
pub extern "env" fn get_time() i64;
pub extern "env" fn get_random(buf_ptr: [*]u8, buf_len: u32) void;
pub extern "env" fn get_args(buf_ptr: ?[*]u8, buf_cap: u32) i64;
pub extern "env" fn get_env(buf_ptr: ?[*]u8, buf_cap: u32) i64;
pub extern "env" fn get_cwd(buf_ptr: ?[*]u8, buf_cap: u32) i64;
pub extern "env" fn set_cwd(path_ptr: [*]const u8, path_len: u32) i32;
pub extern "env" fn get_platform_info(out_ptr: [*]u8, out_cap: u32) i32;
pub extern "env" fn handle_close(handle: u64) void;
pub extern "env" fn process_signal(proc_handle: u64, signum: u32) void;
pub extern "env" fn process_exit(code: i32, req_ptr: usize) i32;
pub extern "env" fn tty_set_mode(handle: u64, mode: u32) void;
pub extern "env" fn tty_get_size(handle: u64) i32;
pub extern "env" fn tty_set_size(handle: u64, cols: u32, rows: u32) i32;
pub extern "env" fn fd_isatty(fd: i32) i32;
pub extern "env" fn rusticated_debug(val: i32) void;

// Async Overlapped env.* imports
pub extern "env" fn timer_set(ov: *Overlapped, delay_ms: u32) void;
pub extern "env" fn cancel(ov: *Overlapped) void;
pub extern "env" fn read(ov: *Overlapped, handle: u64, buf_ptr: [*]u8, buf_len: u32) void;
pub extern "env" fn write(ov: *Overlapped, handle: u64, buf_ptr: [*]const u8, buf_len: u32) void;
pub extern "env" fn seek(ov: *Overlapped, handle: u64, offset: i64, whence: u32) void;
pub extern "env" fn handle_truncate(ov: *Overlapped, handle: u64, size: i64) void;
pub extern "env" fn path_open(ov: *Overlapped, path_ptr: [*]const u8, path_len: u32, flags: u32) void;
pub extern "env" fn dir_read(ov: *Overlapped, handle: u64, buf_ptr: [*]u8, buf_len: u32) void;
pub extern "env" fn path_stat(ov: *Overlapped, path_ptr: [*]const u8, path_len: u32, flags: u32, out_ptr: [*]u8, out_len: u32) void;
pub extern "env" fn path_link(ov: *Overlapped, src_ptr: [*]const u8, src_len: u32, dst_ptr: [*]const u8, dst_len: u32, flags: u32) void;
pub extern "env" fn path_symlink(ov: *Overlapped, target_ptr: [*]const u8, target_len: u32, link_ptr: [*]const u8, link_len: u32, kind: u32) void;
pub extern "env" fn path_readlink(ov: *Overlapped, path_ptr: [*]const u8, path_len: u32, out_ptr: [*]u8, out_len: u32) void;
pub extern "env" fn path_chmod(ov: *Overlapped, path_ptr: [*]const u8, path_len: u32, mode: u32) void;
pub extern "env" fn path_remove(ov: *Overlapped, path_ptr: [*]const u8, path_len: u32, flags: u32) void;
pub extern "env" fn path_mkdir(ov: *Overlapped, path_ptr: [*]const u8, path_len: u32, mode: u32) void;
pub extern "env" fn path_rename(ov: *Overlapped, old_ptr: [*]const u8, old_len: u32, new_ptr: [*]const u8, new_len: u32) void;
pub extern "env" fn net_open(ov: *Overlapped, addr_ptr: [*]const u8, addr_len: u32, port: u32, flags: u32) void;
pub extern "env" fn net_accept(ov: *Overlapped, listener_handle: u64) void;
pub extern "env" fn net_lookup(ov: *Overlapped, host_ptr: [*]const u8, host_len: u32, out_ptr: [*]u8, out_len: u32) void;
pub extern "env" fn process_spawn(ov: *Overlapped, cfg_ptr: [*]const u8, cfg_len: u32) void;
pub extern "env" fn process_pipe(ov: *Overlapped) void;
pub extern "env" fn process_wait(ov: *Overlapped, proc_handle: u64) void;
pub const WATCH_EVENT_CREATE: u32 = 1 << 0;
pub const WATCH_EVENT_MODIFY: u32 = 1 << 1;
pub const WATCH_EVENT_REMOVE: u32 = 1 << 2;
pub const WATCH_EVENT_RENAME_FROM: u32 = 1 << 3;
pub const WATCH_EVENT_RENAME_TO: u32 = 1 << 4;
pub const WATCH_EVENT_ATTRIB: u32 = 1 << 5;
pub const WATCH_EVENT_IS_DIR: u32 = 1 << 6;
pub const WATCH_EVENT_RESCAN: u32 = 1 << 31;

pub const AbiWatchEvent = extern struct {
    events: u32,
    cookie: u32,
    path_len: u32,
    _pad: u32 = 0,
};

pub extern "env" fn signal_wait(ov: *Overlapped, signum: u32) void;
pub extern "env" fn watch_read(ov: *Overlapped, handle: u64, buf_ptr: [*]u8, buf_len: u32) void;
