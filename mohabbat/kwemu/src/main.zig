//! kwemu.wasm: AArch64 ELF userland emulator bound directly to the Rusticated WASM ABI.
//! Zero JSPI, zero Asyncify: async host I/O and futex/epoll waits park individual emulated
//! threads in linear memory and return from `run()` only when all threads are parked.

const std = @import("std");
const kw = @import("kw_h");
const env = @import("rusticated.zig");
const mmu_mod = @import("mmu.zig");
const elf_mod = @import("elf.zig");
const signals = @import("signals.zig");
const Mmu = mmu_mod.Mmu;

pub const panic = std.debug.FullPanic(struct {
    fn f(msg: []const u8, _: ?usize) noreturn {
        env.host_panic(msg.ptr, @intCast(msg.len));
        @trap();
    }
}.f);

const INITIAL_PHYS_SIZE: usize = 64 << 20;
const MAX_ELF_SIZE: usize = 128 << 20;
const ELF_GROW_CHUNK: usize = 16 << 20;
const IO_CHUNK_SIZE: usize = 64 * 1024;
const MAX_FDS: usize = 256;
const MAX_THREADS: usize = 64;
const MAX_PIPES: usize = 32;
const PIPE_CAP: usize = 64 * 1024;
const MAX_EPOLLS: usize = 16;
const MAX_EPOLL_ITEMS: usize = 64;
const SLICE_BUDGET: u64 = 100_000;

const AT_FDCWD: i64 = -100;
const AT_EMPTY_PATH: u64 = 0x1000;
const AT_SYMLINK_NOFOLLOW: u64 = 0x100;

// Linux aarch64 errno
const EPERM: i64 = 1;
const ENOENT: i64 = 2;
const ESRCH: i64 = 3;
const EINTR: i64 = 4;
const EBADF: i64 = 9;
const ECHILD: i64 = 10;
const EAGAIN: i64 = 11;
const ENOMEM: i64 = 12;
const EFAULT: i64 = 14;
const EEXIST: i64 = 17;
const EINVAL: i64 = 22;
const EMFILE: i64 = 24;
const ENOTTY: i64 = 25;
const ESPIPE: i64 = 29;
const EPIPE: i64 = 32;
const ERANGE: i64 = 34;
const ENOSYS: i64 = 38;
const EAFNOSUPPORT: i64 = 97;

// Linux aarch64 syscall numbers (asm-generic)
const SYS_getcwd: u64 = 17;
const SYS_eventfd2: u64 = 19;
const SYS_epoll_create1: u64 = 20;
const SYS_epoll_ctl: u64 = 21;
const SYS_epoll_pwait: u64 = 22;
const SYS_dup: u64 = 23;
const SYS_dup3: u64 = 24;
const SYS_fcntl: u64 = 25;
const SYS_ioctl: u64 = 29;
const SYS_mkdirat: u64 = 34;
const SYS_unlinkat: u64 = 35;
const SYS_symlinkat: u64 = 36;
const SYS_linkat: u64 = 37;
const SYS_renameat: u64 = 38;
const SYS_ftruncate: u64 = 46;
const SYS_faccessat: u64 = 48;
const SYS_chdir: u64 = 49;
const SYS_fchmod: u64 = 52;
const SYS_fchmodat: u64 = 53;
const SYS_fchownat: u64 = 54;
const SYS_openat: u64 = 56;
const SYS_close: u64 = 57;
const SYS_pipe2: u64 = 59;
const SYS_getdents64: u64 = 61;
const SYS_lseek: u64 = 62;
const SYS_read: u64 = 63;
const SYS_write: u64 = 64;
const SYS_readv: u64 = 65;
const SYS_writev: u64 = 66;
const SYS_pread64: u64 = 67;
const SYS_pwrite64: u64 = 68;
const SYS_pselect6: u64 = 72;
const SYS_ppoll: u64 = 73;
const SYS_readlinkat: u64 = 78;
const SYS_newfstatat: u64 = 79;
const SYS_fstat: u64 = 80;
const SYS_fsync: u64 = 82;
const SYS_fdatasync: u64 = 83;
const SYS_utimensat: u64 = 88;
const SYS_personality: u64 = 92;
const SYS_exit: u64 = 93;
const SYS_exit_group: u64 = 94;
const SYS_set_tid_address: u64 = 96;
const SYS_futex: u64 = 98;
const SYS_set_robust_list: u64 = 99;
const SYS_nanosleep: u64 = 101;
const SYS_clock_gettime: u64 = 113;
const SYS_clock_getres: u64 = 114;
const SYS_sched_setaffinity: u64 = 122;
const SYS_sched_getaffinity: u64 = 123;
const SYS_sched_yield: u64 = 124;
const SYS_kill: u64 = 129;
const SYS_tkill: u64 = 130;
const SYS_tgkill: u64 = 131;
const SYS_sigaltstack: u64 = 132;
const SYS_rt_sigaction: u64 = 134;
const SYS_rt_sigprocmask: u64 = 135;
const SYS_rt_sigpending: u64 = 136;
const SYS_rt_sigreturn: u64 = 139;
const SYS_uname: u64 = 160;
const SYS_getrlimit: u64 = 163;
const SYS_setrlimit: u64 = 164;
const SYS_prctl: u64 = 167;
const SYS_gettimeofday: u64 = 169;
const SYS_getpid: u64 = 172;
const SYS_getppid: u64 = 173;
const SYS_getuid: u64 = 174;
const SYS_geteuid: u64 = 175;
const SYS_getgid: u64 = 176;
const SYS_getegid: u64 = 177;
const SYS_gettid: u64 = 178;
const SYS_sysinfo: u64 = 179;
const SYS_socket: u64 = 198;
const SYS_socketpair: u64 = 199;
const SYS_bind: u64 = 200;
const SYS_listen: u64 = 201;
const SYS_accept: u64 = 202;
const SYS_connect: u64 = 203;
const SYS_getsockname: u64 = 204;
const SYS_getpeername: u64 = 205;
const SYS_sendto: u64 = 206;
const SYS_recvfrom: u64 = 207;
const SYS_setsockopt: u64 = 208;
const SYS_getsockopt: u64 = 209;
const SYS_shutdown: u64 = 210;
const SYS_brk: u64 = 214;
const SYS_munmap: u64 = 215;
const SYS_mremap: u64 = 216;
const SYS_clone: u64 = 220;
const SYS_execve: u64 = 221;
const SYS_mmap: u64 = 222;
const SYS_mprotect: u64 = 226;
const SYS_mincore: u64 = 232;
const SYS_madvise: u64 = 233;
const SYS_accept4: u64 = 242;
const SYS_prlimit64: u64 = 261;
const SYS_renameat2: u64 = 276;
const SYS_getrandom: u64 = 278;
const SYS_memfd_create: u64 = 279;
const SYS_statx: u64 = 291;
const SYS_faccessat2: u64 = 439;

const FdKind = enum {
    none,
    host,
    dev_null,
    dev_zero,
    dev_urandom,
    pipe_read,
    pipe_write,
    eventfd,
    epoll,
    socket_tcp,
};

const FdEntry = struct {
    kind: FdKind = .none,
    host_handle: u64 = 0,
    is_stdio: bool = false,
    cloexec: bool = false,
    nonblock: bool = false,
    sub_idx: usize = 0, // pipe index, eventfd index, or epoll index
    path_len: usize = 0,
    path: [512]u8 = undefined,
    synthetic_off: usize = 0,
    net_ip: [4]u8 = .{ 0, 0, 0, 0 },
    net_port: u16 = 0,
};

const Pipe = struct {
    used: bool = false,
    readers: u32 = 0,
    writers: u32 = 0,
    r_pos: usize = 0,
    w_pos: usize = 0,
    len: usize = 0,
    buf: [PIPE_CAP]u8 = undefined,
};

const EpollItem = struct {
    used: bool = false,
    fd: i32 = -1,
    events: u32 = 0,
    data: u64 = 0,
};

const Epoll = struct {
    used: bool = false,
    items: [MAX_EPOLL_ITEMS]EpollItem = std.mem.zeroes([MAX_EPOLL_ITEMS]EpollItem),
};

const ThreadState = enum {
    free,
    ready,
    wait_ov,
    wait_futex,
    wait_pipe,
    wait_epoll,
    exited,
};

const WaitKind = enum {
    none,
    read,
    write,
    writev,
    openat,
    lseek,
    stat,
    simple_errno,
    readlink,
    getdents,
    sleep,
    mmap_read,
    exec_open,
    exec_read,
    exec_spawn,
    exec_wait,
    net_connect,
    net_accept,
    fault_exit,
};

const Thread = struct {
    state: ThreadState = .free,
    wait_kind: WaitKind = .none,
    tid: i32 = 0,
    regs: kw.struct_kw_regs = std.mem.zeroes(kw.struct_kw_regs),
    pgd: u64 = 0,
    clear_child_tid: u64 = 0,
    robust_list: u64 = 0,
    sigmask: u64 = 0,
    pending_sigs: u64 = 0,
    altstack: signals.SigAltStack = .{},
    fault_addr: u64 = 0,
    last_nr: u64 = 0,
    last_ret: i64 = 0,

    ov: env.PositionalOverlapped = .{},
    ov_timer: env.Overlapped = .{},
    timer_armed: bool = false,

    futex_va: u64 = 0,
    pipe_idx: usize = 0,
    epoll_idx: usize = 0,
    epoll_events_va: u64 = 0,
    epoll_maxevents: usize = 0,

    pending_va: u64 = 0,
    pending_len: usize = 0,
    pending_fd: usize = 0,
    pending_iov_va: u64 = 0,
    pending_iov_cnt: usize = 0,
    pending_iov_idx: usize = 0,
    pending_total: usize = 0,
    pending_statx: bool = false,
    pending_open_cloexec: bool = false,
    pending_open_nonblock: bool = false,
    pending_open_path_len: usize = 0,
    pending_mmap_va: u64 = 0,
    pending_mmap_off: u64 = 0,
    pending_mmap_rem: usize = 0,
    pending_mmap_prot: u64 = 0,
    pending_exec_proc: u64 = 0,

    io_buf: [IO_CHUNK_SIZE]u8 = undefined,
    path_buf1: [2048]u8 = undefined,
    path_buf2: [2048]u8 = undefined,
    stat_out: env.AbiStat = .{},
};

const BootPhase = enum {
    uninit,
    loading_open,
    loading_read,
    loading_interp_open,
    loading_interp_read,
    loading_err_write,
    running,
    exited,
};

var cpu_block: [kw.KW_CPU_SIZE]u8 align(8) = undefined;
var args_buf: [32 * 1024]u8 = undefined;
var env_buf: [64 * 1024]u8 = undefined;
var argv_slices: [256][]const u8 = undefined;
var argv_count: usize = 0;
var envp_slices: [256][]const u8 = undefined;
var envp_count: usize = 0;

// Growable ELF load buffer allocated via @wasmMemoryGrow before initPhysMem()
var elf_buf_ptr: [*]u8 = undefined;
var elf_buf_cap: usize = 0;
var elf_len: usize = 0;
var elf_handle: u64 = 0;
var interp_off: usize = 0;
var interp_len: usize = 0;
var interp_path_buf: [256]u8 = undefined;
var interp_path_len: usize = 0;
var boot_err_code: i32 = 127;

var spawn_cfg_buf: [16 * 1024]u8 = undefined;
var ov_boot: env.PositionalOverlapped = .{};
var ov_spawn: env.ProcessSpawnOverlapped = .{};

var boot_phase: BootPhase = .uninit;
var phys_initialized: bool = false;
var mmu: Mmu = undefined;
var hwcap: u64 = 0;
const EventFd = struct {
    used: bool = false,
    val: u64 = 0,
    semaphore: bool = false,
};

var fds: [MAX_FDS]FdEntry = std.mem.zeroes([MAX_FDS]FdEntry);
var pipes: [MAX_PIPES]Pipe = std.mem.zeroes([MAX_PIPES]Pipe);
var eventfds: [16]EventFd = std.mem.zeroes([16]EventFd);
var epolls: [MAX_EPOLLS]Epoll = std.mem.zeroes([MAX_EPOLLS]Epoll);
var threads: [MAX_THREADS]Thread = std.mem.zeroes([MAX_THREADS]Thread);
var sigactions: [signals.NSIG]signals.SigAction = std.mem.zeroes([signals.NSIG]signals.SigAction);
var next_tid: i32 = 100;
var current_tid_idx: usize = 0;
var exit_code: i32 = 0;

fn ensureElfBufCap(needed: usize) bool {
    if (needed <= elf_buf_cap) return true;
    if (needed > MAX_ELF_SIZE) return false;
    if (elf_buf_cap == 0) {
        const pages = ELF_GROW_CHUNK / 65536;
        const old = @wasmMemoryGrow(0, pages);
        if (old < 0) return false;
        elf_buf_ptr = @ptrFromInt(@as(usize, @intCast(old)) * 65536);
        elf_buf_cap = pages * 65536;
        return needed <= elf_buf_cap;
    }
    if (phys_initialized) return false; // cannot grow elf_buf after phys mem starts
    const add_bytes = std.mem.alignForward(usize, needed - elf_buf_cap, ELF_GROW_CHUNK);
    const pages = add_bytes / 65536;
    if (@wasmMemoryGrow(0, pages) < 0) return false;
    elf_buf_cap += pages * 65536;
    return true;
}

fn initPhysMem() []align(4096) u8 {
    if (phys_initialized) return mmu.mem;
    const pages = INITIAL_PHYS_SIZE / 65536;
    const old = @wasmMemoryGrow(0, pages + 1);
    if (old < 0) @panic("kwemu: wasmMemoryGrow failed");
    const start = std.mem.alignForward(usize, @as(usize, @intCast(old)) * 65536, 4096);
    phys_initialized = true;
    return @as([*]align(4096) u8, @ptrFromInt(start))[0..INITIAL_PHYS_SIZE];
}

fn parseArgsAndEnv() void {
    const a_info = env.get_args(&args_buf, args_buf.len);
    const a_bytes: usize = @intCast(@as(u64, @bitCast(a_info)) & 0xFFFF_FFFF);
    argv_count = 0;
    var start: usize = 0;
    for (args_buf[0..@min(a_bytes, args_buf.len)], 0..) |b, i| {
        if (b == 0) {
            if (argv_count < argv_slices.len) {
                argv_slices[argv_count] = args_buf[start..i];
                argv_count += 1;
            }
            start = i + 1;
        }
    }

    const e_info = env.get_env(&env_buf, env_buf.len);
    const e_bytes: usize = @intCast(@as(u64, @bitCast(e_info)) & 0xFFFF_FFFF);
    envp_count = 0;
    start = 0;
    for (env_buf[0..@min(e_bytes, env_buf.len)], 0..) |b, i| {
        if (b == 0) {
            if (envp_count < envp_slices.len and i > start) {
                envp_slices[envp_count] = env_buf[start..i];
                envp_count += 1;
            }
            start = i + 1;
        }
    }
}

fn initFds() void {
    for (&fds) |*f| f.* = .{};
    fds[0] = .{ .kind = .host, .host_handle = 0, .is_stdio = true };
    fds[1] = .{ .kind = .host, .host_handle = 1, .is_stdio = true };
    fds[2] = .{ .kind = .host, .host_handle = 2, .is_stdio = true };
}

fn allocFd(min_fd: usize) ?usize {
    for (fds[min_fd..], min_fd..) |f, i| {
        if (f.kind == .none) return i;
    }
    return null;
}

fn closeFd(fd: usize) void {
    const f = &fds[fd];
    switch (f.kind) {
        .none => {},
        .host, .socket_tcp => {
            if (!f.is_stdio and f.host_handle != std.math.maxInt(u64)) {
                env.handle_close(f.host_handle);
            }
        },
        .pipe_read => {
            const p = &pipes[f.sub_idx];
            if (p.readers > 0) p.readers -= 1;
            if (p.readers == 0 and p.writers == 0) p.used = false;
            wakePipeWaiters(f.sub_idx);
        },
        .pipe_write => {
            const p = &pipes[f.sub_idx];
            if (p.writers > 0) p.writers -= 1;
            if (p.readers == 0 and p.writers == 0) p.used = false;
            wakePipeWaiters(f.sub_idx);
        },
        .eventfd => {
            eventfds[f.sub_idx].used = false;
        },
        .epoll => {
            epolls[f.sub_idx].used = false;
        },
        .dev_null, .dev_zero, .dev_urandom => {},
    }
    f.* = .{};
}

fn finishProcess(code: i32) i32 {
    exit_code = code;
    boot_phase = .exited;
    for (&threads) |*t| {
        if (t.state != .free) t.state = .exited;
    }
    env.process_exit(code);
    return code;
}

fn wakePipeWaiters(pidx: usize) void {
    for (&threads) |*t| {
        if (t.state == .wait_pipe and t.pipe_idx == pidx) {
            t.state = .ready;
        }
        if (t.state == .wait_epoll) {
            t.state = .ready;
        }
    }
}

fn wakeFutexWaiters(va: u64, max_wake: u32) u32 {
    var woken: u32 = 0;
    for (&threads) |*t| {
        if (woken >= max_wake) break;
        if (t.state == .wait_futex and t.futex_va == va) {
            if (t.timer_armed) {
                env.cancel(&t.ov_timer);
                t.timer_armed = false;
            }
            t.regs.x[0] = 0;
            t.state = .ready;
            woken += 1;
        }
    }
    return woken;
}

fn resolveDirPath(dirfd_raw: u64, rel: []const u8, out: []u8) ?[]const u8 {
    if (rel.len > 0 and rel[0] == '/') {
        if (rel.len > out.len) return null;
        @memcpy(out[0..rel.len], rel);
        return out[0..rel.len];
    }
    const dirfd: i64 = @bitCast(dirfd_raw);
    if (dirfd == AT_FDCWD) {
        if (rel.len > out.len) return null;
        @memcpy(out[0..rel.len], rel);
        return out[0..rel.len];
    }
    if (dirfd < 0 or dirfd >= MAX_FDS) return null;
    const df = &fds[@intCast(dirfd)];
    if (df.kind == .none or df.path_len == 0) {
        if (rel.len > out.len) return null;
        @memcpy(out[0..rel.len], rel);
        return out[0..rel.len];
    }
    if (rel.len == 0) {
        @memcpy(out[0..df.path_len], df.path[0..df.path_len]);
        return out[0..df.path_len];
    }
    const need = df.path_len + 1 + rel.len;
    if (need > out.len) return null;
    @memcpy(out[0..df.path_len], df.path[0..df.path_len]);
    out[df.path_len] = '/';
    @memcpy(out[df.path_len + 1 .. need], rel);
    return out[0..need];
}

fn writeLinuxStat(va: u64, st: *const env.AbiStat) bool {
    var buf: [128]u8 = std.mem.zeroes([128]u8);
    const mode: u32 = switch (st.kind) {
        env.STAT_KIND_DIR => 0o040000 | (st.mode & 0o7777),
        env.STAT_KIND_SYMLINK => 0o120000 | (st.mode & 0o7777),
        env.STAT_KIND_CHAR => 0o020000 | (st.mode & 0o7777),
        else => 0o100000 | (st.mode & 0o7777),
    };
    std.mem.writeInt(u64, buf[0..8], st.dev, .little);
    std.mem.writeInt(u64, buf[8..16], if (st.inode != 0) st.inode else 1, .little);
    std.mem.writeInt(u32, buf[16..20], mode, .little);
    std.mem.writeInt(u32, buf[20..24], @intCast(if (st.nlink != 0) st.nlink else 1), .little);
    std.mem.writeInt(u32, buf[24..28], st.uid, .little);
    std.mem.writeInt(u32, buf[28..32], st.gid, .little);
    std.mem.writeInt(u64, buf[32..40], st.rdev, .little);
    std.mem.writeInt(i64, buf[48..56], @intCast(st.size), .little);
    std.mem.writeInt(i32, buf[56..60], @intCast(if (st.blksize != 0) st.blksize else 4096), .little);
    std.mem.writeInt(i64, buf[64..72], st.blocks, .little);
    const msec: i64 = @divFloor(st.modified_ns, 1_000_000_000);
    const mnsec: i64 = @mod(st.modified_ns, 1_000_000_000);
    std.mem.writeInt(i64, buf[72..80], msec, .little);
    std.mem.writeInt(i64, buf[80..88], mnsec, .little);
    std.mem.writeInt(i64, buf[88..96], msec, .little);
    std.mem.writeInt(i64, buf[96..104], mnsec, .little);
    std.mem.writeInt(i64, buf[104..112], msec, .little);
    std.mem.writeInt(i64, buf[112..120], mnsec, .little);
    return mmu.copyToUser(va, &buf);
}

fn writeLinuxStatx(va: u64, st: *const env.AbiStat) bool {
    var buf: [256]u8 = std.mem.zeroes([256]u8);
    const mode: u16 = @intCast(switch (st.kind) {
        env.STAT_KIND_DIR => 0o040000 | (st.mode & 0o7777),
        env.STAT_KIND_SYMLINK => 0o120000 | (st.mode & 0o7777),
        env.STAT_KIND_CHAR => 0o020000 | (st.mode & 0o7777),
        else => 0o100000 | (st.mode & 0o7777),
    });
    std.mem.writeInt(u32, buf[0..4], 0x7ff, .little);
    std.mem.writeInt(u32, buf[4..8], @intCast(if (st.blksize != 0) st.blksize else 4096), .little);
    std.mem.writeInt(u32, buf[16..20], @intCast(if (st.nlink != 0) st.nlink else 1), .little);
    std.mem.writeInt(u32, buf[20..24], st.uid, .little);
    std.mem.writeInt(u32, buf[24..28], st.gid, .little);
    std.mem.writeInt(u16, buf[28..30], mode, .little);
    std.mem.writeInt(u64, buf[32..40], if (st.inode != 0) st.inode else 1, .little);
    std.mem.writeInt(u64, buf[40..48], st.size, .little);
    std.mem.writeInt(u64, buf[48..56], @intCast(st.blocks), .little);
    const msec: i64 = @divFloor(st.modified_ns, 1_000_000_000);
    const mnsec: u32 = @intCast(@mod(st.modified_ns, 1_000_000_000));
    std.mem.writeInt(i64, buf[64..72], msec, .little);
    std.mem.writeInt(u32, buf[72..76], mnsec, .little);
    std.mem.writeInt(i64, buf[96..104], msec, .little);
    std.mem.writeInt(u32, buf[104..108], mnsec, .little);
    std.mem.writeInt(i64, buf[112..120], msec, .little);
    std.mem.writeInt(u32, buf[120..124], mnsec, .little);
    return mmu.copyToUser(va, &buf);
}

fn checkFdReady(fd: i32, want: u32) u32 {
    if (fd < 0 or fd >= MAX_FDS) return 0;
    const f = &fds[@intCast(fd)];
    var rev: u32 = 0;
    switch (f.kind) {
        .none => return 0x08, // EPOLLERR
        .pipe_read => {
            const p = &pipes[f.sub_idx];
            if (p.len > 0) rev |= 1; // EPOLLIN
            if (p.writers == 0) rev |= 0x10; // EPOLLHUP
        },
        .pipe_write => {
            const p = &pipes[f.sub_idx];
            if (p.len < PIPE_CAP) rev |= 4; // EPOLLOUT
            if (p.readers == 0) rev |= 0x08; // EPOLLERR
        },
        .eventfd => {
            const ef = &eventfds[f.sub_idx];
            if (ef.val > 0) rev |= 1;
            if (ef.val < std.math.maxInt(u64) - 1) rev |= 4;
        },
        .host, .dev_null, .dev_zero, .dev_urandom, .socket_tcp => {
            if (f.is_stdio) {
                if (fd == 0) rev |= 1 else rev |= 4;
            } else {
                rev |= (1 | 4);
            }
        },
        .epoll => {},
    }
    return rev & (want | 0x18); // always include EPOLLERR|EPOLLHUP
}

fn startNextWritev(t: *Thread) bool {
    while (t.pending_iov_idx < t.pending_iov_cnt) {
        const entry_va = t.pending_iov_va + t.pending_iov_idx * 16;
        const base = mmu.readUserU64(entry_va) orelse {
            t.regs.x[0] = @bitCast(-EFAULT);
            t.state = .ready;
            return false;
        };
        const len_u64 = mmu.readUserU64(entry_va + 8) orelse {
            t.regs.x[0] = @bitCast(-EFAULT);
            t.state = .ready;
            return false;
        };
        t.pending_iov_idx += 1;
        if (len_u64 == 0) continue;
        const chunk: usize = @intCast(@min(len_u64, IO_CHUNK_SIZE));
        if (!mmu.copyFromUser(t.io_buf[0..chunk], base)) {
            t.regs.x[0] = @bitCast(-EFAULT);
            t.state = .ready;
            return false;
        }
        const f = &fds[t.pending_fd];
        if (f.kind == .pipe_write) {
            const w = writePipe(f.sub_idx, t.io_buf[0..chunk], f.nonblock);
            if (w < 0) {
                if (t.pending_total > 0) {
                    t.regs.x[0] = @intCast(t.pending_total);
                } else {
                    t.regs.x[0] = @bitCast(w);
                }
                t.state = .ready;
                return false;
            }
            t.pending_total += @intCast(w);
            continue;
        }
        t.ov.base.reset();
        env.write(&t.ov.base, f.host_handle, &t.io_buf, @intCast(chunk));
        t.state = .wait_ov;
        t.wait_kind = .writev;
        return true;
    }
    t.regs.x[0] = @intCast(t.pending_total);
    t.state = .ready;
    return false;
}

fn writePipe(pidx: usize, data: []const u8, nonblock: bool) i64 {
    const p = &pipes[pidx];
    if (p.readers == 0) return -EPIPE;
    const avail = PIPE_CAP - p.len;
    if (avail == 0) {
        return if (nonblock) -EAGAIN else -EAGAIN;
    }
    const n = @min(data.len, avail);
    for (data[0..n]) |b| {
        p.buf[p.w_pos] = b;
        p.w_pos = (p.w_pos + 1) % PIPE_CAP;
    }
    p.len += n;
    wakePipeWaiters(pidx);
    return @intCast(n);
}

fn readPipe(pidx: usize, dst: []u8, nonblock: bool) i64 {
    const p = &pipes[pidx];
    if (p.len == 0) {
        if (p.writers == 0) return 0;
        return if (nonblock) -EAGAIN else -EAGAIN;
    }
    const n = @min(dst.len, p.len);
    for (0..n) |i| {
        dst[i] = p.buf[p.r_pos];
        p.r_pos = (p.r_pos + 1) % PIPE_CAP;
    }
    p.len -= n;
    wakePipeWaiters(pidx);
    return @intCast(n);
}

/// Returns true if the thread is now parked (not `.ready`).
fn handleSyscall(t: *Thread) bool {
    const nr = t.regs.x[8];
    const a0 = t.regs.x[0];
    const a1 = t.regs.x[1];
    const a2 = t.regs.x[2];
    const a3 = t.regs.x[3];
    const a4 = t.regs.x[4];
    const a5 = t.regs.x[5];

    switch (nr) {
        SYS_exit => {
            if (t.clear_child_tid != 0) {
                _ = mmu.writeUserU32(t.clear_child_tid, 0);
                _ = wakeFutexWaiters(t.clear_child_tid, 1);
                t.clear_child_tid = 0;
            }
            t.state = .exited;
            // If no other live threads remain, exit process
            var any_alive = false;
            for (&threads) |*other| {
                if (other.state != .free and other.state != .exited) {
                    any_alive = true;
                    break;
                }
            }
            if (!any_alive) {
                _ = finishProcess(@intCast(@as(i64, @bitCast(a0)) & 0xff));
            }
            return true;
        },
        SYS_exit_group => {
            _ = finishProcess(@intCast(@as(i64, @bitCast(a0)) & 0xff));
            return true;
        },
        SYS_write => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind == .none) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const f = &fds[@intCast(a0)];
            const n: usize = @intCast(@min(a2, IO_CHUNK_SIZE));
            if (n == 0) {
                t.regs.x[0] = 0;
                return false;
            }
            if (!mmu.copyFromUser(t.io_buf[0..n], a1)) {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            switch (f.kind) {
                .dev_null, .dev_zero, .dev_urandom => {
                    t.regs.x[0] = @intCast(n);
                    return false;
                },
                .pipe_write => {
                    const p = &pipes[f.sub_idx];
                    if (p.readers == 0) {
                        t.regs.x[0] = @bitCast(-EPIPE);
                        return false;
                    }
                    if (p.len == PIPE_CAP) {
                        if (f.nonblock) {
                            t.regs.x[0] = @bitCast(-EAGAIN);
                            return false;
                        }
                        t.regs.pc -= 4; // re-execute svc when woken
                        t.state = .wait_pipe;
                        t.pipe_idx = f.sub_idx;
                        return true;
                    }
                    t.regs.x[0] = @bitCast(writePipe(f.sub_idx, t.io_buf[0..n], f.nonblock));
                    return false;
                },
                .eventfd => {
                    if (n < 8) {
                        t.regs.x[0] = @bitCast(-EINVAL);
                        return false;
                    }
                    const add_val = std.mem.readInt(u64, t.io_buf[0..8], .little);
                    eventfds[f.sub_idx].val +|= add_val;
                    wakePipeWaiters(0);
                    t.regs.x[0] = 8;
                    return false;
                },
                .host, .socket_tcp => {
                    t.ov.base.reset();
                    env.write(&t.ov.base, f.host_handle, &t.io_buf, @intCast(n));
                    t.state = .wait_ov;
                    t.wait_kind = .write;
                    return true;
                },
                else => {
                    t.regs.x[0] = @bitCast(-EBADF);
                    return false;
                },
            }
        },
        SYS_writev => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind == .none) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            t.pending_fd = @intCast(a0);
            t.pending_iov_va = a1;
            t.pending_iov_cnt = @intCast(@min(a2, 1024));
            t.pending_iov_idx = 0;
            t.pending_total = 0;
            return startNextWritev(t);
        },
        SYS_read => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind == .none) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const f = &fds[@intCast(a0)];
            const n: usize = @intCast(@min(a2, IO_CHUNK_SIZE));
            if (n == 0) {
                t.regs.x[0] = 0;
                return false;
            }
            switch (f.kind) {
                .dev_null => {
                    t.regs.x[0] = 0;
                    return false;
                },
                .dev_zero => {
                    @memset(t.io_buf[0..n], 0);
                    t.regs.x[0] = if (mmu.copyToUser(a1, t.io_buf[0..n])) @intCast(n) else @bitCast(-EFAULT);
                    return false;
                },
                .dev_urandom => {
                    env.get_random(&t.io_buf, @intCast(n));
                    t.regs.x[0] = if (mmu.copyToUser(a1, t.io_buf[0..n])) @intCast(n) else @bitCast(-EFAULT);
                    return false;
                },
                .pipe_read => {
                    const p = &pipes[f.sub_idx];
                    if (p.len == 0) {
                        if (p.writers == 0) {
                            t.regs.x[0] = 0;
                            return false;
                        }
                        if (f.nonblock) {
                            t.regs.x[0] = @bitCast(-EAGAIN);
                            return false;
                        }
                        t.regs.pc -= 4;
                        t.state = .wait_pipe;
                        t.pipe_idx = f.sub_idx;
                        return true;
                    }
                    const got = readPipe(f.sub_idx, t.io_buf[0..n], f.nonblock);
                    if (got > 0 and !mmu.copyToUser(a1, t.io_buf[0..@intCast(got)])) {
                        t.regs.x[0] = @bitCast(-EFAULT);
                    } else {
                        t.regs.x[0] = @bitCast(got);
                    }
                    return false;
                },
                .eventfd => {
                    if (n < 8) {
                        t.regs.x[0] = @bitCast(-EINVAL);
                        return false;
                    }
                    const ef = &eventfds[f.sub_idx];
                    if (ef.val == 0) {
                        t.regs.x[0] = @bitCast(-EAGAIN);
                        return false;
                    }
                    const out_v: u64 = if (ef.semaphore) 1 else ef.val;
                    ef.val -= out_v;
                    t.regs.x[0] = if (mmu.writeUserU64(a1, out_v)) 8 else @bitCast(-EFAULT);
                    return false;
                },
                .host, .socket_tcp => {
                    t.pending_va = a1;
                    t.pending_len = n;
                    t.ov.base.reset();
                    env.read(&t.ov.base, f.host_handle, &t.io_buf, @intCast(n));
                    t.state = .wait_ov;
                    t.wait_kind = .read;
                    return true;
                },
                else => {
                    t.regs.x[0] = @bitCast(-EBADF);
                    return false;
                },
            }
        },
        SYS_readv => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind == .none) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            if (a2 == 0) {
                t.regs.x[0] = 0;
                return false;
            }
            const base = mmu.readUserU64(a1) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const len_u64 = mmu.readUserU64(a1 + 8) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const n: usize = @intCast(@min(len_u64, IO_CHUNK_SIZE));
            if (n == 0) {
                t.regs.x[0] = 0;
                return false;
            }
            t.pending_va = base;
            t.pending_len = n;
            t.ov.base.reset();
            env.read(&t.ov.base, fds[@intCast(a0)].host_handle, &t.io_buf, @intCast(n));
            t.state = .wait_ov;
            t.wait_kind = .read;
            return true;
        },
        SYS_pread64 => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind != .host) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const n: usize = @intCast(@min(a2, IO_CHUNK_SIZE));
            if (n == 0) {
                t.regs.x[0] = 0;
                return false;
            }
            t.pending_va = a1;
            t.pending_len = n;
            t.ov = .{ .base = .{ .flags = env.READ_FLAG_POSITIONAL }, .offset = a3 };
            env.read(&t.ov.base, fds[@intCast(a0)].host_handle, &t.io_buf, @intCast(n));
            t.state = .wait_ov;
            t.wait_kind = .read;
            return true;
        },
        SYS_pwrite64 => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind != .host) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const n: usize = @intCast(@min(a2, IO_CHUNK_SIZE));
            if (n == 0) {
                t.regs.x[0] = 0;
                return false;
            }
            if (!mmu.copyFromUser(t.io_buf[0..n], a1)) {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            t.ov = .{ .base = .{ .flags = env.WRITE_FLAG_POSITIONAL }, .offset = a3 };
            env.write(&t.ov.base, fds[@intCast(a0)].host_handle, &t.io_buf, @intCast(n));
            t.state = .wait_ov;
            t.wait_kind = .write;
            return true;
        },
        SYS_openat => {
            const raw = mmu.readUserCStr(a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const path = resolveDirPath(a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            const flags: u32 = @truncate(a2);
            const cloexec = (flags & 0o2000000) != 0;
            const nonblock = (flags & 0o4000) != 0;
            if (std.mem.eql(u8, path, "/dev/null") or std.mem.eql(u8, path, "/dev/zero") or std.mem.eql(u8, path, "/dev/urandom")) {
                const fd = allocFd(3) orelse {
                    t.regs.x[0] = @bitCast(-EMFILE);
                    return false;
                };
                const kind: FdKind = if (std.mem.eql(u8, path, "/dev/zero")) .dev_zero else if (std.mem.eql(u8, path, "/dev/urandom")) .dev_urandom else .dev_null;
                fds[fd] = .{ .kind = kind, .cloexec = cloexec, .nonblock = nonblock };
                t.regs.x[0] = @intCast(fd);
                return false;
            }
            t.pending_open_cloexec = cloexec;
            t.pending_open_nonblock = nonblock;
            t.pending_open_path_len = @min(path.len, 512);
            t.ov.base.reset();
            env.path_open(&t.ov.base, path.ptr, @intCast(path.len), flags & 0x7ff);
            t.state = .wait_ov;
            t.wait_kind = .openat;
            return true;
        },
        SYS_close => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind == .none) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            closeFd(@intCast(a0));
            t.regs.x[0] = 0;
            return false;
        },
        SYS_pipe2 => {
            const p_idx: usize = blk: {
                for (pipes, 0..) |p, idx| {
                    if (!p.used) break :blk idx;
                }
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const rfd = allocFd(3) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            fds[rfd] = .{ .kind = .pipe_read, .sub_idx = p_idx, .cloexec = (a1 & 0o2000000) != 0, .nonblock = (a1 & 0o4000) != 0 };
            const wfd = allocFd(3) orelse {
                fds[rfd] = .{};
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            fds[wfd] = .{ .kind = .pipe_write, .sub_idx = p_idx, .cloexec = (a1 & 0o2000000) != 0, .nonblock = (a1 & 0o4000) != 0 };
            pipes[p_idx] = .{ .used = true, .readers = 1, .writers = 1 };
            if (!mmu.writeUserU32(a0, @intCast(rfd)) or !mmu.writeUserU32(a0 + 4, @intCast(wfd))) {
                closeFd(rfd);
                closeFd(wfd);
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_eventfd2 => {
            const e_idx: usize = blk: {
                for (eventfds, 0..) |e, idx| {
                    if (!e.used) break :blk idx;
                }
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const fd = allocFd(3) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            eventfds[e_idx] = .{ .used = true, .val = a0, .semaphore = (a1 & 1) != 0 };
            fds[fd] = .{ .kind = .eventfd, .sub_idx = e_idx, .cloexec = (a1 & 0o2000000) != 0, .nonblock = (a1 & 0o4000) != 0 };
            t.regs.x[0] = @intCast(fd);
            return false;
        },
        SYS_epoll_create1 => {
            const ep_idx: usize = blk: {
                for (epolls, 0..) |e, idx| {
                    if (!e.used) break :blk idx;
                }
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const fd = allocFd(3) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            epolls[ep_idx] = .{ .used = true };
            fds[fd] = .{ .kind = .epoll, .sub_idx = ep_idx, .cloexec = (a0 & 0o2000000) != 0 };
            t.regs.x[0] = @intCast(fd);
            return false;
        },
        SYS_epoll_ctl => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind != .epoll) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const ep = &epolls[fds[@intCast(a0)].sub_idx];
            const op = a1;
            const target_fd: i32 = @intCast(@as(i64, @bitCast(a2)));
            if (op == 2) { // EPOLL_CTL_DEL
                for (&ep.items) |*it| {
                    if (it.used and it.fd == target_fd) it.* = .{};
                }
                t.regs.x[0] = 0;
                return false;
            }
            const ev_events = mmu.readUserU32(a3) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const ev_data = mmu.readUserU64(a3 + 4) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            for (&ep.items) |*it| {
                if (it.used and it.fd == target_fd) {
                    if (op == 1) {
                        t.regs.x[0] = @bitCast(-EEXIST);
                        return false;
                    }
                    it.events = ev_events;
                    it.data = ev_data;
                    t.regs.x[0] = 0;
                    return false;
                }
            }
            if (op == 3) { // EPOLL_CTL_MOD
                t.regs.x[0] = @bitCast(-ENOENT);
                return false;
            }
            for (&ep.items) |*it| {
                if (!it.used) {
                    it.* = .{ .used = true, .fd = target_fd, .events = ev_events, .data = ev_data };
                    t.regs.x[0] = 0;
                    return false;
                }
            }
            t.regs.x[0] = @bitCast(-ENOMEM);
            return false;
        },
        SYS_epoll_pwait => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind != .epoll) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const ep_idx = fds[@intCast(a0)].sub_idx;
            const maxev: usize = @intCast(@min(a2, 64));
            var count: usize = 0;
            for (epolls[ep_idx].items) |it| {
                if (!it.used or count >= maxev) continue;
                const rev = checkFdReady(it.fd, it.events);
                if (rev != 0) {
                    _ = mmu.writeUserU32(a1 + count * 12, rev);
                    _ = mmu.writeUserU64(a1 + count * 12 + 4, it.data);
                    count += 1;
                }
            }
            if (count > 0 or a3 == 0) {
                t.regs.x[0] = @intCast(count);
                return false;
            }
            const timeout_ms: i32 = @truncate(@as(i64, @bitCast(a3)));
            t.epoll_idx = ep_idx;
            t.epoll_events_va = a1;
            t.epoll_maxevents = maxev;
            if (timeout_ms > 0) {
                t.ov_timer.reset();
                env.timer_set(&t.ov_timer, @intCast(timeout_ms));
                t.timer_armed = true;
            }
            t.state = .wait_epoll;
            return true;
        },
        SYS_ppoll => {
            const nfds: usize = @intCast(@min(a1, 64));
            var ready: usize = 0;
            for (0..nfds) |i| {
                const pfd_va = a0 + i * 8;
                const fd: i32 = @bitCast(mmu.readUserU32(pfd_va) orelse break);
                const events: u16 = @truncate(mmu.readUserU32(pfd_va + 4) orelse break);
                const rev: u16 = @truncate(checkFdReady(fd, events));
                _ = mmu.writeUserU32(pfd_va + 4, (@as(u32, rev) << 16) | events);
                if (rev != 0) ready += 1;
            }
            t.regs.x[0] = @intCast(ready);
            return false;
        },
        SYS_pselect6 => {
            t.regs.x[0] = 0;
            return false;
        },
        SYS_getdents64 => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind != .host) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const max_bytes: usize = @intCast(@min(a2, IO_CHUNK_SIZE));
            t.pending_va = a1;
            t.pending_len = max_bytes;
            t.ov.base.reset();
            env.dir_read(&t.ov.base, fds[@intCast(a0)].host_handle, &t.io_buf, @intCast(@min(max_bytes, 16384)));
            t.state = .wait_ov;
            t.wait_kind = .getdents;
            return true;
        },
        SYS_lseek => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind != .host) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            t.ov.base.reset();
            env.seek(&t.ov.base, fds[@intCast(a0)].host_handle, @bitCast(a1), @truncate(a2));
            t.state = .wait_ov;
            t.wait_kind = .lseek;
            return true;
        },
        SYS_ftruncate => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind != .host) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            t.ov.base.reset();
            env.handle_truncate(&t.ov.base, fds[@intCast(a0)].host_handle, @bitCast(a1));
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_fstat => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind == .none) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const f = &fds[@intCast(a0)];
            if (f.kind != .host or f.is_stdio or f.path_len == 0) {
                const st: env.AbiStat = .{ .kind = env.STAT_KIND_CHAR, .mode = 0o620, .blksize = 4096 };
                t.regs.x[0] = if (writeLinuxStat(a1, &st)) 0 else @bitCast(-EFAULT);
                return false;
            }
            t.pending_va = a1;
            t.pending_statx = false;
            t.ov.base.reset();
            env.path_stat(&t.ov.base, &f.path, @intCast(f.path_len), 0, @ptrCast(&t.stat_out), @sizeOf(env.AbiStat));
            t.state = .wait_ov;
            t.wait_kind = .stat;
            return true;
        },
        SYS_newfstatat => {
            const raw = mmu.readUserCStr(a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            if ((a3 & AT_EMPTY_PATH) != 0 and raw.len == 0) {
                if (a0 >= MAX_FDS or fds[@intCast(a0)].kind == .none) {
                    t.regs.x[0] = @bitCast(-EBADF);
                    return false;
                }
                const f = &fds[@intCast(a0)];
                if (f.kind != .host or f.is_stdio or f.path_len == 0) {
                    const st: env.AbiStat = .{ .kind = env.STAT_KIND_CHAR, .mode = 0o620, .blksize = 4096 };
                    t.regs.x[0] = if (writeLinuxStat(a2, &st)) 0 else @bitCast(-EFAULT);
                    return false;
                }
                t.pending_va = a2;
                t.pending_statx = false;
                t.ov.base.reset();
                env.path_stat(&t.ov.base, &f.path, @intCast(f.path_len), 0, @ptrCast(&t.stat_out), @sizeOf(env.AbiStat));
                t.state = .wait_ov;
                t.wait_kind = .stat;
                return true;
            }
            const path = resolveDirPath(a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.pending_va = a2;
            t.pending_statx = false;
            const nofollow: u32 = if ((a3 & AT_SYMLINK_NOFOLLOW) != 0) env.STAT_FLAG_NOFOLLOW else 0;
            t.ov.base.reset();
            env.path_stat(&t.ov.base, path.ptr, @intCast(path.len), nofollow, @ptrCast(&t.stat_out), @sizeOf(env.AbiStat));
            t.state = .wait_ov;
            t.wait_kind = .stat;
            return true;
        },
        SYS_statx => {
            const raw = mmu.readUserCStr(a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const path = resolveDirPath(a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.pending_va = a4;
            t.pending_statx = true;
            const nofollow: u32 = if ((a2 & AT_SYMLINK_NOFOLLOW) != 0) env.STAT_FLAG_NOFOLLOW else 0;
            t.ov.base.reset();
            env.path_stat(&t.ov.base, path.ptr, @intCast(path.len), nofollow, @ptrCast(&t.stat_out), @sizeOf(env.AbiStat));
            t.state = .wait_ov;
            t.wait_kind = .stat;
            return true;
        },
        SYS_getcwd => {
            const res = env.get_cwd(&t.path_buf1, t.path_buf1.len);
            const len: usize = @intCast(@as(u64, @bitCast(res)) & 0xFFFF_FFFF);
            if (len + 1 > a1) {
                t.regs.x[0] = @bitCast(-ERANGE);
                return false;
            }
            if (!mmu.copyToUser(a0, t.path_buf1[0..len]) or !mmu.copyToUser(a0 + len, "\x00")) {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            t.regs.x[0] = a0;
            return false;
        },
        SYS_chdir => {
            const path = mmu.readUserCStr(a0, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const rc = env.set_cwd(path.ptr, @intCast(path.len));
            t.regs.x[0] = if (rc == 0) 0 else @bitCast(-env.wasiToLinuxErrno(@intCast(rc)));
            return false;
        },
        SYS_mkdirat => {
            const raw = mmu.readUserCStr(a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const path = resolveDirPath(a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.ov.base.reset();
            env.path_mkdir(&t.ov.base, path.ptr, @intCast(path.len), @truncate(a2));
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_unlinkat => {
            const raw = mmu.readUserCStr(a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const path = resolveDirPath(a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.ov.base.reset();
            env.path_remove(&t.ov.base, path.ptr, @intCast(path.len), @truncate(a2));
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_renameat, SYS_renameat2 => {
            const old_p = mmu.readUserCStr(a1, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const new_p = mmu.readUserCStr(a3, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            t.ov.base.reset();
            env.path_rename(&t.ov.base, old_p.ptr, @intCast(old_p.len), new_p.ptr, @intCast(new_p.len));
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_linkat => {
            const src = mmu.readUserCStr(a1, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const dst = mmu.readUserCStr(a3, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            t.ov.base.reset();
            env.path_link(&t.ov.base, src.ptr, @intCast(src.len), dst.ptr, @intCast(dst.len), @truncate(a4));
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_symlinkat => {
            const target = mmu.readUserCStr(a0, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const link_p = mmu.readUserCStr(a2, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            t.ov.base.reset();
            env.path_symlink(&t.ov.base, target.ptr, @intCast(target.len), link_p.ptr, @intCast(link_p.len), 0);
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_fchmodat => {
            const raw = mmu.readUserCStr(a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const path = resolveDirPath(a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.ov.base.reset();
            env.path_chmod(&t.ov.base, path.ptr, @intCast(path.len), @truncate(a2));
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_fchmod, SYS_fchownat, SYS_utimensat, SYS_fsync, SYS_fdatasync => {
            t.regs.x[0] = 0;
            return false;
        },
        SYS_readlinkat => {
            const raw = mmu.readUserCStr(a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            if (std.mem.eql(u8, raw, "/proc/self/exe") and argv_count > 0) {
                const exe_path = argv_slices[0];
                const n = @min(exe_path.len, @as(usize, @intCast(a3)));
                t.regs.x[0] = if (mmu.copyToUser(a2, exe_path[0..n])) @intCast(n) else @bitCast(-EFAULT);
                return false;
            }
            const path = resolveDirPath(a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.pending_va = a2;
            t.pending_len = @intCast(@min(a3, t.path_buf2.len));
            t.ov.base.reset();
            env.path_readlink(&t.ov.base, path.ptr, @intCast(path.len), &t.path_buf2, @intCast(t.pending_len));
            t.state = .wait_ov;
            t.wait_kind = .readlink;
            return true;
        },
        SYS_faccessat, SYS_faccessat2 => {
            const raw = mmu.readUserCStr(a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const path = resolveDirPath(a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.pending_va = 0;
            t.pending_statx = false;
            t.ov.base.reset();
            env.path_stat(&t.ov.base, path.ptr, @intCast(path.len), 0, @ptrCast(&t.stat_out), @sizeOf(env.AbiStat));
            t.state = .wait_ov;
            t.wait_kind = .stat;
            return true;
        },
        SYS_dup => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind == .none) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const nfd = allocFd(0) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            fds[nfd] = fds[@intCast(a0)];
            fds[nfd].cloexec = false;
            if (fds[nfd].kind == .pipe_read) pipes[fds[nfd].sub_idx].readers += 1;
            if (fds[nfd].kind == .pipe_write) pipes[fds[nfd].sub_idx].writers += 1;
            t.regs.x[0] = @intCast(nfd);
            return false;
        },
        SYS_dup3 => {
            if (a0 >= MAX_FDS or a1 >= MAX_FDS or fds[@intCast(a0)].kind == .none) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            if (a0 == a1) {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            }
            closeFd(@intCast(a1));
            fds[@intCast(a1)] = fds[@intCast(a0)];
            fds[@intCast(a1)].cloexec = (a2 & 0o2000000) != 0;
            if (fds[@intCast(a1)].kind == .pipe_read) pipes[fds[@intCast(a1)].sub_idx].readers += 1;
            if (fds[@intCast(a1)].kind == .pipe_write) pipes[fds[@intCast(a1)].sub_idx].writers += 1;
            t.regs.x[0] = a1;
            return false;
        },
        SYS_fcntl => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind == .none) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            switch (a1) {
                0, 1030 => { // F_DUPFD, F_DUPFD_CLOEXEC
                    const min_fd: usize = @intCast(@min(a2, MAX_FDS));
                    const nfd = allocFd(min_fd) orelse {
                        t.regs.x[0] = @bitCast(-EMFILE);
                        return false;
                    };
                    fds[nfd] = fds[@intCast(a0)];
                    fds[nfd].cloexec = (a1 == 1030);
                    if (fds[nfd].kind == .pipe_read) pipes[fds[nfd].sub_idx].readers += 1;
                    if (fds[nfd].kind == .pipe_write) pipes[fds[nfd].sub_idx].writers += 1;
                    t.regs.x[0] = @intCast(nfd);
                },
                1 => t.regs.x[0] = if (fds[@intCast(a0)].cloexec) 1 else 0, // F_GETFD
                2 => {
                    fds[@intCast(a0)].cloexec = (a2 & 1) != 0;
                    t.regs.x[0] = 0;
                },
                3 => t.regs.x[0] = if (fds[@intCast(a0)].nonblock) 0o4000 else 0, // F_GETFL
                4 => {
                    fds[@intCast(a0)].nonblock = (a2 & 0o4000) != 0;
                    t.regs.x[0] = 0;
                },
                else => t.regs.x[0] = 0,
            }
            return false;
        },
        SYS_ioctl => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind == .none) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const is_tty = a0 <= 2 and env.fd_isatty(@intCast(a0)) != 0;
            if (a1 == 0x5413 and is_tty) {
                const sz = env.tty_get_size(fds[@intCast(a0)].host_handle);
                const cols: u16 = @intCast(sz & 0xFFFF);
                const rows: u16 = @intCast((sz >> 16) & 0xFFFF);
                var ws: [8]u8 = std.mem.zeroes([8]u8);
                std.mem.writeInt(u16, ws[0..2], if (rows > 0) rows else 24, .little);
                std.mem.writeInt(u16, ws[2..4], if (cols > 0) cols else 80, .little);
                t.regs.x[0] = if (mmu.copyToUser(a2, &ws)) 0 else @bitCast(-EFAULT);
                return false;
            }
            if (a1 == 0x5401 and is_tty) {
                var termios: [60]u8 = std.mem.zeroes([60]u8);
                t.regs.x[0] = if (mmu.copyToUser(a2, &termios)) 0 else @bitCast(-EFAULT);
                return false;
            }
            t.regs.x[0] = @bitCast(-ENOTTY);
            return false;
        },
        SYS_brk => {
            if (a0 == 0 or a0 < mmu.brk_start) {
                t.regs.x[0] = mmu.brk;
                return false;
            }
            const new_brk = (a0 + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            if (new_brk > mmu.brk) {
                mmu.reserve(mmu.brk, new_brk, 1 | 2);
            } else if (new_brk < mmu.brk) {
                mmu.unmap(new_brk, mmu.brk);
            }
            mmu.brk = new_brk;
            t.regs.x[0] = mmu.brk;
            return false;
        },
        SYS_mmap => {
            if (a5 & (mmu_mod.PAGE - 1) != 0) {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            }
            const len = (a1 + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            if (len == 0) {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            }
            const fixed = (a3 & 0x10) != 0; // MAP_FIXED
            const anon = (a3 & 0x20) != 0; // MAP_ANONYMOUS
            const addr: u64 = if (fixed and a0 != 0) a0 & ~@as(u64, mmu_mod.PAGE - 1) else blk: {
                mmu.mmap_top -= len;
                break :blk mmu.mmap_top;
            };
            const fd_signed: i64 = @bitCast(a4);
            if (!anon and fd_signed >= 0 and fd_signed < MAX_FDS and fds[@intCast(fd_signed)].kind == .host) {
                mmu.reserve(addr, addr + len, a2 | 2);
                const chunk: usize = @intCast(@min(len, IO_CHUNK_SIZE));
                t.pending_mmap_va = addr;
                t.pending_mmap_off = a5;
                t.pending_mmap_rem = @intCast(len);
                t.pending_mmap_prot = a2;
                t.pending_fd = @intCast(fd_signed);
                t.pending_va = addr;
                t.ov = .{ .base = .{ .flags = env.READ_FLAG_POSITIONAL }, .offset = a5 };
                env.read(&t.ov.base, fds[@intCast(fd_signed)].host_handle, &t.io_buf, @intCast(chunk));
                t.state = .wait_ov;
                t.wait_kind = .mmap_read;
                return true;
            }
            mmu.reserve(addr, addr + len, a2);
            t.regs.x[0] = addr;
            return false;
        },
        SYS_munmap => {
            const start = a0 & ~@as(u64, mmu_mod.PAGE - 1);
            const end = (a0 + a1 + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            mmu.unmap(start, end);
            t.regs.x[0] = 0;
            return false;
        },
        SYS_mremap => {
            const old_len = (a1 + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            const new_len = (a2 + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            if (new_len <= old_len) {
                if (new_len < old_len) mmu.unmap(a0 + new_len, a0 + old_len);
                t.regs.x[0] = a0;
                return false;
            }
            if ((a3 & 1) == 0) { // !MREMAP_MAYMOVE
                t.regs.x[0] = @bitCast(-ENOMEM);
                return false;
            }
            mmu.mmap_top -= new_len;
            const new_addr = mmu.mmap_top;
            mmu.reserve(new_addr, new_addr + new_len, 1 | 2);
            var off: u64 = 0;
            while (off < old_len) : (off += IO_CHUNK_SIZE) {
                const c: usize = @intCast(@min(IO_CHUNK_SIZE, old_len - off));
                if (mmu.copyFromUser(t.io_buf[0..c], a0 + off)) {
                    _ = mmu.copyToUser(new_addr + off, t.io_buf[0..c]);
                }
            }
            mmu.unmap(a0, a0 + old_len);
            t.regs.x[0] = new_addr;
            return false;
        },
        SYS_mprotect => {
            const start = a0 & ~@as(u64, mmu_mod.PAGE - 1);
            const end = (a0 + a1 + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            mmu.protect(start, end, a2);
            t.regs.x[0] = 0;
            return false;
        },
        SYS_madvise, SYS_mincore => {
            t.regs.x[0] = 0;
            return false;
        },
        SYS_clone => {
            const flags = a0;
            const newsp = a1;
            const parent_tid_va = a2;
            const tls_va = a3;
            const child_tid_va = a4;
            const CLONE_VM: u64 = 0x100;
            const CLONE_SETTLS: u64 = 0x80000;
            const CLONE_PARENT_SETTID: u64 = 0x100000;
            const CLONE_CHILD_CLEARTID: u64 = 0x200000;
            const CLONE_CHILD_SETTID: u64 = 0x1000000;

            if ((flags & CLONE_VM) == 0) {
                t.regs.x[0] = @bitCast(-ENOSYS);
                return false;
            }
            const child_idx: usize = blk: {
                for (threads, 0..) |cand, idx| {
                    if (cand.state == .free or cand.state == .exited) break :blk idx;
                }
                t.regs.x[0] = @bitCast(-EAGAIN);
                return false;
            };
            next_tid += 1;
            const ctid = next_tid;
            var child = &threads[child_idx];
            child.* = .{
                .state = .ready,
                .tid = ctid,
                .regs = t.regs,
                .pgd = t.pgd,
                .sigmask = t.sigmask,
                .clear_child_tid = if ((flags & CLONE_CHILD_CLEARTID) != 0) child_tid_va else 0,
            };
            child.regs.x[0] = 0;
            if (newsp != 0) child.regs.sp = newsp;
            if ((flags & CLONE_SETTLS) != 0) child.regs.tpidr_el0 = tls_va;
            if ((flags & CLONE_PARENT_SETTID) != 0 and parent_tid_va != 0) {
                _ = mmu.writeUserU32(parent_tid_va, @intCast(ctid));
            }
            if ((flags & CLONE_CHILD_SETTID) != 0 and child_tid_va != 0) {
                _ = mmu.writeUserU32(child_tid_va, @intCast(ctid));
            }
            t.regs.x[0] = @intCast(ctid);
            return false;
        },
        SYS_futex => {
            const op = a1 & 0x7f;
            const val: u32 = @truncate(a2);
            const FUTEX_WAIT: u64 = 0;
            const FUTEX_WAKE: u64 = 1;
            const FUTEX_WAIT_BITSET: u64 = 9;
            const FUTEX_WAKE_BITSET: u64 = 10;

            switch (op) {
                FUTEX_WAIT, FUTEX_WAIT_BITSET => {
                    const cur = mmu.readUserU32(a0) orelse {
                        t.regs.x[0] = @bitCast(-EFAULT);
                        return false;
                    };
                    if (cur != val) {
                        t.regs.x[0] = @bitCast(-EAGAIN);
                        return false;
                    }
                    t.futex_va = a0;
                    t.timer_armed = false;
                    if (a3 != 0) {
                        const sec = mmu.readUserU64(a3) orelse 0;
                        const nsec = mmu.readUserU64(a3 + 8) orelse 0;
                        var ms: u64 = sec *| 1000 +| (nsec / 1_000_000);
                        if (op == FUTEX_WAIT_BITSET) {
                            const now_ns: u64 = @intCast(@max(0, env.get_time()));
                            const target_ns: u64 = sec *| 1_000_000_000 +| nsec;
                            ms = if (target_ns > now_ns) (target_ns - now_ns) / 1_000_000 else 0;
                        }
                        if (ms == 0) ms = 1;
                        t.ov_timer.reset();
                        env.timer_set(&t.ov_timer, @intCast(@min(ms, 60_000)));
                        t.timer_armed = true;
                    }
                    t.state = .wait_futex;
                    return true;
                },
                FUTEX_WAKE, FUTEX_WAKE_BITSET => {
                    t.regs.x[0] = wakeFutexWaiters(a0, val);
                    return false;
                },
                else => {
                    t.regs.x[0] = 0;
                    return false;
                },
            }
        },
        SYS_kill, SYS_tkill, SYS_tgkill => {
            const target_tid: i32 = if (nr == SYS_tgkill) @intCast(@as(i64, @bitCast(a1))) else @intCast(@as(i64, @bitCast(a0)));
            const sig: u32 = if (nr == SYS_tgkill) @truncate(a2) else @truncate(a1);
            if (sig == 0) {
                t.regs.x[0] = 0;
                return false;
            }
            if (sig >= 1 and sig <= 64) {
                for (&threads) |*cand| {
                    if (cand.state != .free and cand.state != .exited) {
                        if (nr == SYS_kill or cand.tid == target_tid) {
                            cand.pending_sigs |= (@as(u64, 1) << @intCast(sig - 1));
                            if (cand.state == .wait_futex or cand.state == .wait_epoll) {
                                if (cand.timer_armed) {
                                    env.cancel(&cand.ov_timer);
                                    cand.timer_armed = false;
                                }
                                cand.regs.x[0] = @bitCast(-EINTR);
                                cand.state = .ready;
                            }
                            if (nr != SYS_kill) break;
                        }
                    }
                }
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_sigaltstack => {
            if (a1 != 0) {
                var old_buf: [24]u8 = std.mem.zeroes([24]u8);
                std.mem.writeInt(u64, old_buf[0..8], t.altstack.sp, .little);
                std.mem.writeInt(i32, old_buf[8..12], t.altstack.flags, .little);
                std.mem.writeInt(u64, old_buf[16..24], t.altstack.size, .little);
                if (!mmu.copyToUser(a1, &old_buf)) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                }
            }
            if (a0 != 0) {
                var new_buf: [24]u8 = undefined;
                if (!mmu.copyFromUser(&new_buf, a0)) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                }
                t.altstack.sp = std.mem.readInt(u64, new_buf[0..8], .little);
                t.altstack.flags = std.mem.readInt(i32, new_buf[8..12], .little);
                t.altstack.size = std.mem.readInt(u64, new_buf[16..24], .little);
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_rt_sigaction => {
            if (a0 == 0 or a0 > signals.NSIG) {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            }
            const idx: usize = @intCast(a0 - 1);
            if (a2 != 0) {
                var old_buf: [32]u8 = std.mem.zeroes([32]u8);
                std.mem.writeInt(u64, old_buf[0..8], sigactions[idx].handler, .little);
                std.mem.writeInt(u64, old_buf[8..16], sigactions[idx].flags, .little);
                std.mem.writeInt(u64, old_buf[16..24], sigactions[idx].restorer, .little);
                std.mem.writeInt(u64, old_buf[24..32], sigactions[idx].mask, .little);
                if (!mmu.copyToUser(a2, &old_buf)) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                }
            }
            if (a1 != 0) {
                var new_buf: [32]u8 = undefined;
                if (!mmu.copyFromUser(&new_buf, a1)) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                }
                sigactions[idx] = .{
                    .handler = std.mem.readInt(u64, new_buf[0..8], .little),
                    .flags = std.mem.readInt(u64, new_buf[8..16], .little),
                    .restorer = std.mem.readInt(u64, new_buf[16..24], .little),
                    .mask = std.mem.readInt(u64, new_buf[24..32], .little),
                };
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_rt_sigprocmask => {
            if (a2 != 0) {
                if (!mmu.writeUserU64(a2, t.sigmask)) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                }
            }
            if (a1 != 0) {
                const set_val = mmu.readUserU64(a1) orelse {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                };
                switch (a0) {
                    signals.SIG_BLOCK => t.sigmask |= set_val,
                    signals.SIG_UNBLOCK => t.sigmask &= ~set_val,
                    signals.SIG_SETMASK => t.sigmask = set_val,
                    else => {
                        t.regs.x[0] = @bitCast(-EINVAL);
                        return false;
                    },
                }
                t.sigmask &= ~((@as(u64, 1) << (signals.SIGKILL - 1)) | (@as(u64, 1) << (signals.SIGSTOP - 1)));
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_rt_sigpending => {
            t.regs.x[0] = if (mmu.writeUserU64(a0, t.pending_sigs)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_rt_sigreturn => {
            if (!signals.restoreSigframe(&mmu, &t.regs, &t.sigmask)) {
                _ = finishProcess(139);
                return true;
            }
            return false;
        },
        SYS_getpid => {
            t.regs.x[0] = 100;
            return false;
        },
        SYS_gettid => {
            t.regs.x[0] = @intCast(t.tid);
            return false;
        },
        SYS_getppid => {
            t.regs.x[0] = 1;
            return false;
        },
        SYS_getuid, SYS_geteuid, SYS_getgid, SYS_getegid => {
            t.regs.x[0] = 0;
            return false;
        },
        SYS_set_tid_address => {
            t.clear_child_tid = a0;
            t.regs.x[0] = @intCast(t.tid);
            return false;
        },
        SYS_set_robust_list => {
            t.robust_list = a0;
            t.regs.x[0] = 0;
            return false;
        },
        SYS_prctl, SYS_personality => {
            t.regs.x[0] = 0;
            return false;
        },
        SYS_uname => {
            var uts: [390]u8 = std.mem.zeroes([390]u8);
            @memcpy(uts[0..5], "Linux");
            @memcpy(uts[65..74], "localhost");
            @memcpy(uts[130..136], "6.6.0\x00");
            @memcpy(uts[195..209], "#1 SMP kwemu\x00\x00");
            @memcpy(uts[260..267], "aarch64");
            t.regs.x[0] = if (mmu.copyToUser(a0, &uts)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_clock_gettime => {
            const ns = env.get_time();
            const sec: i64 = @divFloor(ns, 1_000_000_000);
            const rem: i64 = @mod(ns, 1_000_000_000);
            var ts: [16]u8 = undefined;
            std.mem.writeInt(i64, ts[0..8], sec, .little);
            std.mem.writeInt(i64, ts[8..16], rem, .little);
            t.regs.x[0] = if (mmu.copyToUser(a1, &ts)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_gettimeofday => {
            const ns = env.get_time();
            const sec: i64 = @divFloor(ns, 1_000_000_000);
            const usec: i64 = @divFloor(@mod(ns, 1_000_000_000), 1000);
            var tv: [16]u8 = undefined;
            std.mem.writeInt(i64, tv[0..8], sec, .little);
            std.mem.writeInt(i64, tv[8..16], usec, .little);
            t.regs.x[0] = if (mmu.copyToUser(a0, &tv)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_clock_getres => {
            var ts: [16]u8 = std.mem.zeroes([16]u8);
            std.mem.writeInt(i64, ts[8..16], 1, .little);
            t.regs.x[0] = if (a1 == 0 or mmu.copyToUser(a1, &ts)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_nanosleep => {
            const sec = mmu.readUserU64(a0) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const nsec = mmu.readUserU64(a0 + 8) orelse 0;
            const ms: u32 = @intCast(@min(sec *| 1000 +| (nsec / 1_000_000), 60_000));
            t.ov.base.reset();
            env.timer_set(&t.ov.base, if (ms == 0) 1 else ms);
            t.state = .wait_ov;
            t.wait_kind = .sleep;
            return true;
        },
        SYS_getrandom => {
            const n: usize = @intCast(@min(a1, IO_CHUNK_SIZE));
            env.get_random(&t.io_buf, @intCast(n));
            t.regs.x[0] = if (mmu.copyToUser(a0, t.io_buf[0..n])) @intCast(n) else @bitCast(-EFAULT);
            return false;
        },
        SYS_getrlimit, SYS_setrlimit, SYS_prlimit64 => {
            const out_va = if (nr == SYS_prlimit64) a3 else a1;
            const res_id = if (nr == SYS_prlimit64) a1 else a0;
            if (out_va != 0) {
                var rlim: [16]u8 = undefined;
                const val: u64 = switch (res_id) {
                    3 => mmu_mod.STACK_SIZE, // RLIMIT_STACK
                    7 => MAX_FDS, // RLIMIT_NOFILE
                    else => std.math.maxInt(u64),
                };
                std.mem.writeInt(u64, rlim[0..8], val, .little);
                std.mem.writeInt(u64, rlim[8..16], val, .little);
                if (!mmu.copyToUser(out_va, &rlim)) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                }
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_sched_getaffinity => {
            if (a1 < 8) {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            }
            t.regs.x[0] = if (mmu.writeUserU64(a2, 1)) 8 else @bitCast(-EFAULT);
            return false;
        },
        SYS_sched_setaffinity, SYS_sched_yield => {
            t.regs.x[0] = 0;
            return false;
        },
        SYS_sysinfo => {
            var info: [112]u8 = std.mem.zeroes([112]u8);
            std.mem.writeInt(u64, info[32..40], mmu.mem.len, .little);
            std.mem.writeInt(u64, info[40..48], mmu.mem.len - @as(usize, @intCast(mmu.next_frame)), .little);
            std.mem.writeInt(u32, info[104..108], 1, .little);
            t.regs.x[0] = if (mmu.copyToUser(a0, &info)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_socket => {
            const domain = a0;
            const stype = a1 & 0xf;
            if (domain != 2 or stype != 1) { // AF_INET, SOCK_STREAM
                t.regs.x[0] = @bitCast(-EAFNOSUPPORT);
                return false;
            }
            const fd = allocFd(3) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            fds[fd] = .{ .kind = .socket_tcp, .host_handle = std.math.maxInt(u64), .cloexec = (a1 & 0o2000000) != 0, .nonblock = (a1 & 0o4000) != 0 };
            t.regs.x[0] = @intCast(fd);
            return false;
        },
        SYS_socketpair => {
            const p1: usize = blk: {
                for (pipes, 0..) |p, idx| {
                    if (!p.used) break :blk idx;
                }
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const fd0 = allocFd(3) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            fds[fd0] = .{ .kind = .pipe_read, .sub_idx = p1, .cloexec = (a2 & 0o2000000) != 0, .nonblock = (a2 & 0o4000) != 0 };
            const fd1 = allocFd(3) orelse {
                fds[fd0] = .{};
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            fds[fd1] = .{ .kind = .pipe_write, .sub_idx = p1, .cloexec = (a2 & 0o2000000) != 0, .nonblock = (a2 & 0o4000) != 0 };
            pipes[p1] = .{ .used = true, .readers = 1, .writers = 1 };
            if (!mmu.writeUserU32(a3, @intCast(fd0)) or !mmu.writeUserU32(a3 + 4, @intCast(fd1))) {
                closeFd(fd0);
                closeFd(fd1);
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_connect => {
            if (a0 >= MAX_FDS or fds[@intCast(a0)].kind != .socket_tcp) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            var sa_buf: [16]u8 = undefined;
            if (!mmu.copyFromUser(&sa_buf, a1)) {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            const port = std.mem.readInt(u16, sa_buf[2..4], .big);
            const ip_str = std.fmt.bufPrint(&t.path_buf1, "{d}.{d}.{d}.{d}", .{ sa_buf[4], sa_buf[5], sa_buf[6], sa_buf[7] }) catch {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.pending_fd = @intCast(a0);
            t.ov.base.reset();
            env.net_open(&t.ov.base, ip_str.ptr, @intCast(ip_str.len), port, 0);
            t.state = .wait_ov;
            t.wait_kind = .net_connect;
            return true;
        },
        SYS_setsockopt, SYS_getsockopt, SYS_shutdown => {
            t.regs.x[0] = 0;
            return false;
        },
        SYS_execve => {
            const path = mmu.readUserCStr(a0, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            var off: usize = 0;
            argv_count = 0;
            var p = a1;
            while (p != 0 and argv_count < argv_slices.len) : (p += 8) {
                const s_va = mmu.readUserU64(p) orelse break;
                if (s_va == 0) break;
                const s = mmu.readUserCStr(s_va, t.path_buf2[0..]) orelse break;
                if (off + s.len + 1 > args_buf.len) break;
                @memcpy(args_buf[off .. off + s.len], s);
                args_buf[off + s.len] = 0;
                argv_slices[argv_count] = args_buf[off .. off + s.len];
                argv_count += 1;
                off += s.len + 1;
            }
            t.ov.base.reset();
            env.path_open(&t.ov.base, path.ptr, @intCast(path.len), env.O_RDONLY);
            t.state = .wait_ov;
            t.wait_kind = .exec_open;
            return true;
        },
        else => {
            t.regs.x[0] = @bitCast(-ENOSYS);
            return false;
        },
    }
}

fn deliverPendingSignals(t: *Thread) bool {
    var pending = t.pending_sigs & ~t.sigmask;
    while (pending != 0) {
        const bit: u6 = @intCast(@ctz(pending));
        const sig: u32 = @as(u32, bit) + 1;
        const mask_bit = @as(u64, 1) << bit;
        t.pending_sigs &= ~mask_bit;
        pending &= ~mask_bit;

        const sa = &sigactions[bit];
        if (sa.handler == signals.SIG_IGN) continue;
        if (sa.handler == signals.SIG_DFL) {
            if (sig == 17 or sig == 23 or sig == 28) continue; // SIGCHLD, SIGURG, SIGWINCH
            _ = finishProcess(@intCast(128 + sig));
            return false;
        }
        if (!signals.deliverSignal(&mmu, &t.regs, sig, sa, &t.sigmask, &t.altstack, t.fault_addr)) {
            _ = finishProcess(139);
            return false;
        }
        t.fault_addr = 0;
        if ((sa.flags & signals.SA_RESETHAND) != 0) sa.handler = signals.SIG_DFL;
        return true;
    }
    return true;
}

fn stepThread(t: *Thread) void {
    const cpu: *kw.struct_kw_cpu = @ptrCast(&cpu_block);
    kw.kw_set_pgd(cpu, t.pgd);
    kw.kw_clear_reservation(cpu);

    var slices: usize = 0;
    while (t.state == .ready and boot_phase == .running and slices < 4) : (slices += 1) {
        if (!deliverPendingSignals(t)) return;
        cpu.budget = SLICE_BUDGET;
        const ev = kw.kw_run(cpu, &t.regs);
        switch (ev) {
            kw.KW_EV_BUDGET, kw.KW_EV_INTERRUPT => {},
            kw.KW_EV_SYSCALL => {
                t.last_nr = t.regs.x[8];
                const parked = handleSyscall(t);
                t.last_ret = @bitCast(t.regs.x[0]);
                if (parked) return;
            },
            kw.KW_EV_FAULT => {
                if (!mmu.handleFault(cpu.ev.addr, cpu.ev.access)) {
                    const sa = &sigactions[signals.SIGSEGV - 1];
                    if (sa.handler != signals.SIG_DFL and sa.handler != signals.SIG_IGN) {
                        t.fault_addr = cpu.ev.addr;
                        t.pending_sigs |= (@as(u64, 1) << (signals.SIGSEGV - 1));
                        continue;
                    }
                    const msg = std.fmt.bufPrint(&t.io_buf, "kwemu: SIGSEGV tid={d} pc=0x{x} lr=0x{x} addr=0x{x} access={d} sp=0x{x} last_nr={d} last_ret={d}\n", .{ t.tid, t.regs.pc, t.regs.x[30], cpu.ev.addr, cpu.ev.access, t.regs.sp, t.last_nr, t.last_ret }) catch "";
                    if (msg.len > 0) {
                        t.ov.base.reset();
                        env.write(&t.ov.base, fds[2].host_handle, &t.io_buf, @intCast(msg.len));
                        t.state = .wait_ov;
                        t.wait_kind = .fault_exit;
                        return;
                    }
                    _ = finishProcess(139);
                    return;
                }
            },
            kw.KW_EV_ILLEGAL => {
                _ = finishProcess(132);
                return;
            },
            kw.KW_EV_BREAKPOINT => {
                _ = finishProcess(133);
                return;
            },
            kw.KW_EV_MISALIGNED => {
                _ = finishProcess(135);
                return;
            },
            else => {
                _ = finishProcess(1);
                return;
            },
        }
    }
}

fn processCompletedThreadOv(t: *Thread) bool {
    if (t.state == .wait_futex and t.timer_armed and t.ov_timer.isComplete()) {
        t.timer_armed = false;
        t.regs.x[0] = @bitCast(-@as(i64, 110)); // ETIMEDOUT
        t.state = .ready;
        return true;
    }
    if (t.state == .wait_epoll) {
        var count: usize = 0;
        for (epolls[t.epoll_idx].items) |it| {
            if (!it.used or count >= t.epoll_maxevents) continue;
            const rev = checkFdReady(it.fd, it.events);
            if (rev != 0) {
                _ = mmu.writeUserU32(t.epoll_events_va + count * 12, rev);
                _ = mmu.writeUserU64(t.epoll_events_va + count * 12 + 4, it.data);
                count += 1;
            }
        }
        if (count > 0 or (t.timer_armed and t.ov_timer.isComplete())) {
            if (t.timer_armed and !t.ov_timer.isComplete()) env.cancel(&t.ov_timer);
            t.timer_armed = false;
            t.regs.x[0] = @intCast(count);
            t.state = .ready;
            return true;
        }
        return false;
    }
    if (t.state != .wait_ov or !t.ov.base.isComplete()) return false;

    switch (t.wait_kind) {
        .write => {
            t.regs.x[0] = if (t.ov.base.err != 0) @bitCast(-env.wasiToLinuxErrno(t.ov.base.err)) else t.ov.base.result_ext;
            t.state = .ready;
        },
        .writev => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                t.state = .ready;
            } else {
                t.pending_total += @intCast(t.ov.base.result_ext);
                _ = startNextWritev(t);
            }
        },
        .read => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
            } else {
                const n: usize = @intCast(t.ov.base.result_ext);
                t.regs.x[0] = if (mmu.copyToUser(t.pending_va, t.io_buf[0..n])) @intCast(n) else @bitCast(-EFAULT);
            }
            t.state = .ready;
        },
        .openat => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
            } else if (allocFd(3)) |fd| {
                fds[fd] = .{
                    .kind = .host,
                    .host_handle = t.ov.base.result_ext,
                    .cloexec = t.pending_open_cloexec,
                    .nonblock = t.pending_open_nonblock,
                    .path_len = t.pending_open_path_len,
                };
                @memcpy(fds[fd].path[0..t.pending_open_path_len], t.path_buf1[0..t.pending_open_path_len]);
                t.regs.x[0] = @intCast(fd);
            } else {
                env.handle_close(t.ov.base.result_ext);
                t.regs.x[0] = @bitCast(-EMFILE);
            }
            t.state = .ready;
        },
        .lseek => {
            t.regs.x[0] = if (t.ov.base.err != 0) @bitCast(-env.wasiToLinuxErrno(t.ov.base.err)) else t.ov.base.result_ext;
            t.state = .ready;
        },
        .stat => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
            } else if (t.pending_va == 0) {
                t.regs.x[0] = 0;
            } else {
                const ok = if (t.pending_statx) writeLinuxStatx(t.pending_va, &t.stat_out) else writeLinuxStat(t.pending_va, &t.stat_out);
                t.regs.x[0] = if (ok) 0 else @bitCast(-EFAULT);
            }
            t.state = .ready;
        },
        .simple_errno => {
            t.regs.x[0] = if (t.ov.base.err != 0) @bitCast(-env.wasiToLinuxErrno(t.ov.base.err)) else 0;
            t.state = .ready;
        },
        .readlink => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
            } else {
                const n: usize = @intCast(@min(t.ov.base.result_ext, t.pending_len));
                t.regs.x[0] = if (mmu.copyToUser(t.pending_va, t.path_buf2[0..n])) @intCast(n) else @bitCast(-EFAULT);
            }
            t.state = .ready;
        },
        .getdents => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                t.state = .ready;
                return true;
            }
            const raw_len: usize = @intCast(t.ov.base.result_ext);
            var in_off: usize = 0;
            var out_off: usize = 0;
            while (in_off < raw_len) {
                const kind = t.io_buf[in_off];
                in_off += 1;
                var name_end = in_off;
                while (name_end < raw_len and t.io_buf[name_end] != 0) : (name_end += 1) {}
                const name = t.io_buf[in_off..name_end];
                in_off = @min(name_end + 1, raw_len);
                const reclen: usize = (19 + name.len + 1 + 7) & ~@as(usize, 7);
                if (out_off + reclen > t.pending_len) break;
                var ent: [512]u8 = std.mem.zeroes([512]u8);
                if (reclen > ent.len) continue;
                std.mem.writeInt(u64, ent[0..8], out_off + 1, .little);
                std.mem.writeInt(i64, ent[8..16], @intCast(out_off + reclen), .little);
                std.mem.writeInt(u16, ent[16..18], @intCast(reclen), .little);
                ent[18] = switch (kind) {
                    2 => 4, // DT_DIR
                    3 => 10, // DT_LNK
                    else => 8, // DT_REG
                };
                @memcpy(ent[19 .. 19 + name.len], name);
                _ = mmu.copyToUser(t.pending_va + out_off, ent[0..reclen]);
                out_off += reclen;
            }
            t.regs.x[0] = @intCast(out_off);
            t.state = .ready;
        },
        .sleep => {
            t.regs.x[0] = 0;
            t.state = .ready;
        },
        .mmap_read => {
            const n: usize = if (t.ov.base.err == 0) @intCast(t.ov.base.result_ext) else 0;
            if (n > 0) {
                _ = mmu.copyToUser(t.pending_va, t.io_buf[0..n]);
                t.pending_va += n;
                t.pending_mmap_off += n;
                t.pending_mmap_rem -|= n;
                if (t.pending_mmap_rem > 0) {
                    const chunk: usize = @intCast(@min(t.pending_mmap_rem, IO_CHUNK_SIZE));
                    t.ov = .{ .base = .{ .flags = env.READ_FLAG_POSITIONAL }, .offset = t.pending_mmap_off };
                    env.read(&t.ov.base, fds[t.pending_fd].host_handle, &t.io_buf, @intCast(chunk));
                    return false;
                }
            }
            const len = (t.pending_va - t.pending_mmap_va + t.pending_mmap_rem + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            mmu.protect(t.pending_mmap_va, t.pending_mmap_va + len, t.pending_mmap_prot);
            t.regs.x[0] = t.pending_mmap_va;
            t.state = .ready;
        },
        .net_connect => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
            } else {
                fds[t.pending_fd].host_handle = t.ov.base.result_ext;
                t.regs.x[0] = 0;
            }
            t.state = .ready;
        },
        .exec_open => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                t.state = .ready;
                return true;
            }
            elf_handle = t.ov.base.result_ext;
            elf_len = 0;
            t.ov.base.reset();
            env.read(&t.ov.base, elf_handle, elf_buf_ptr, @intCast(@min(elf_buf_cap, IO_CHUNK_SIZE * 16)));
            t.wait_kind = .exec_read;
            return false;
        },
        .exec_read => {
            if (t.ov.base.err != 0) {
                env.handle_close(elf_handle);
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                t.state = .ready;
                return true;
            }
            const n: usize = @intCast(t.ov.base.result_ext);
            elf_len += n;
            if (n > 0 and elf_len < elf_buf_cap) {
                t.ov.base.reset();
                env.read(&t.ov.base, elf_handle, elf_buf_ptr + elf_len, @intCast(@min(elf_buf_cap - elf_len, IO_CHUNK_SIZE * 16)));
                return false;
            }
            env.handle_close(elf_handle);

            if (elf_mod.isArm64Elf(elf_buf_ptr[0..elf_len])) {
                mmu.reset();
                for (&threads) |*cand| cand.state = .free;
                sigactions = std.mem.zeroes([signals.NSIG]signals.SigAction);
                threads[0] = .{ .state = .ready, .tid = 100, .pgd = mmu.root };
                elf_mod.loadElf(&mmu, &threads[0].regs, elf_buf_ptr[0..elf_len], argv_slices[0..argv_count], envp_slices[0..envp_count], hwcap) catch {
                    _ = finishProcess(126);
                    return true;
                };
                return true;
            }
            const target = if (argv_count > 0) argv_slices[0] else "";
            const cfg_len = buildSpawnConfig(target);
            ov_spawn = .{};
            env.process_spawn(&ov_spawn.base, &spawn_cfg_buf, @intCast(cfg_len));
            t.wait_kind = .exec_spawn;
            return false;
        },
        .exec_spawn => {
            if (!ov_spawn.base.isComplete()) return false;
            if (ov_spawn.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(ov_spawn.base.err));
                t.state = .ready;
                return true;
            }
            t.pending_exec_proc = ov_spawn.child_handle;
            t.ov.base.reset();
            env.process_wait(&t.ov.base, t.pending_exec_proc);
            t.wait_kind = .exec_wait;
            return false;
        },
        .exec_wait => {
            const code: i32 = @intCast(t.ov.base.result_ext & 0xFFFF_FFFF);
            _ = finishProcess(code);
            return true;
        },
        .fault_exit => {
            _ = finishProcess(139);
            return true;
        },
        .net_accept, .none => {},
    }
    return true;
}

fn buildSpawnConfig(path: []const u8) usize {
    var off: usize = 0;
    const appendStr = struct {
        fn f(s: []const u8, o: *usize) void {
            if (o.* + s.len + 1 > spawn_cfg_buf.len) return;
            @memcpy(spawn_cfg_buf[o.* .. o.* + s.len], s);
            spawn_cfg_buf[o.* + s.len] = 0;
            o.* += s.len + 1;
        }
    }.f;
    appendStr(path, &off);
    if (argv_count > 1) {
        for (argv_slices[1..argv_count]) |a| appendStr(a, &off);
    }
    spawn_cfg_buf[off] = 0;
    off += 1;
    for (envp_slices[0..envp_count]) |e| appendStr(e, &off);
    spawn_cfg_buf[off] = 0;
    off += 1;
    spawn_cfg_buf[off] = 0;
    off += 1;
    appendStr("inherit", &off);
    appendStr("inherit", &off);
    appendStr("inherit", &off);
    spawn_cfg_buf[off] = 0;
    off += 1;
    return off;
}

export fn run() i32 {
    while (true) {
        switch (boot_phase) {
            .uninit => {
                if (!ensureElfBufCap(ELF_GROW_CHUNK)) return finishProcess(126);
                initFds();
                parseArgsAndEnv();
                if (argv_count == 0) return finishProcess(1);
                if (argv_count >= 2 and std.mem.endsWith(u8, argv_slices[0], ".wasm")) {
                    for (1..argv_count) |i| argv_slices[i - 1] = argv_slices[i];
                    argv_count -= 1;
                }
                const target = argv_slices[0];
                ov_boot.base.reset();
                env.path_open(&ov_boot.base, target.ptr, @intCast(target.len), env.O_RDONLY);
                boot_phase = .loading_open;
            },
            .loading_open => {
                if (!ov_boot.base.isComplete()) return -1;
                if (ov_boot.base.err != 0) return finishProcess(127);
                elf_handle = ov_boot.base.result_ext;
                elf_len = 0;
                ov_boot.base.reset();
                env.read(&ov_boot.base, elf_handle, elf_buf_ptr, @intCast(@min(elf_buf_cap, 4 << 20)));
                boot_phase = .loading_read;
            },
            .loading_read => {
                if (!ov_boot.base.isComplete()) return -1;
                if (ov_boot.base.err != 0) {
                    env.handle_close(elf_handle);
                    return finishProcess(126);
                }
                const n: usize = @intCast(ov_boot.base.result_ext);
                elf_len += n;
                if (n > 0) {
                    if (!ensureElfBufCap(elf_len + (4 << 20))) {
                        env.handle_close(elf_handle);
                        return finishProcess(126);
                    }
                    ov_boot.base.reset();
                    env.read(&ov_boot.base, elf_handle, elf_buf_ptr + elf_len, @intCast(@min(elf_buf_cap - elf_len, 4 << 20)));
                    continue;
                }
                env.handle_close(elf_handle);
                if (elf_mod.findInterp(elf_buf_ptr[0..elf_len])) |ipath| {
                    interp_path_len = @min(ipath.len, interp_path_buf.len);
                    @memcpy(interp_path_buf[0..interp_path_len], ipath[0..interp_path_len]);
                    interp_off = std.mem.alignForward(usize, elf_len, 16);
                    interp_len = 0;
                    if (!ensureElfBufCap(interp_off + (4 << 20))) return finishProcess(126);
                    ov_boot.base.reset();
                    env.path_open(&ov_boot.base, &interp_path_buf, @intCast(interp_path_len), env.O_RDONLY);
                    boot_phase = .loading_interp_open;
                    continue;
                }
                const phys = initPhysMem();
                const cpu: *kw.struct_kw_cpu = @ptrCast(&cpu_block);
                kw.kw_cpu_init(cpu);
                const isa = kw.kw_set_isa(cpu, kw.kw_isa_supported());
                hwcap = elf_mod.hwcapFromIsa(isa);
                mmu = Mmu.init(phys, cpu);
                threads[0] = .{ .state = .ready, .tid = 100, .pgd = mmu.root };
                elf_mod.loadElf(&mmu, &threads[0].regs, elf_buf_ptr[0..elf_len], argv_slices[0..argv_count], envp_slices[0..envp_count], hwcap) catch {
                    return finishProcess(126);
                };
                boot_phase = .running;
            },
            .loading_interp_open => {
                if (!ov_boot.base.isComplete()) return -1;
                if (ov_boot.base.err != 0) {
                    const msg = std.fmt.bufPrint(&threads[0].io_buf, "kwemu: missing PT_INTERP '{s}' (use --kwemu-sysroot or link statically)\n", .{interp_path_buf[0..interp_path_len]}) catch "";
                    if (msg.len > 0) {
                        boot_err_code = 127;
                        ov_boot.base.reset();
                        env.write(&ov_boot.base, fds[2].host_handle, &threads[0].io_buf, @intCast(msg.len));
                        boot_phase = .loading_err_write;
                        continue;
                    }
                    return finishProcess(127);
                }
                elf_handle = ov_boot.base.result_ext;
                ov_boot.base.reset();
                env.read(&ov_boot.base, elf_handle, elf_buf_ptr + interp_off, @intCast(@min(elf_buf_cap - interp_off, 4 << 20)));
                boot_phase = .loading_interp_read;
            },
            .loading_interp_read => {
                if (!ov_boot.base.isComplete()) return -1;
                if (ov_boot.base.err != 0) {
                    env.handle_close(elf_handle);
                    return finishProcess(126);
                }
                const n: usize = @intCast(ov_boot.base.result_ext);
                interp_len += n;
                if (n > 0) {
                    if (!ensureElfBufCap(interp_off + interp_len + (4 << 20))) {
                        env.handle_close(elf_handle);
                        return finishProcess(126);
                    }
                    ov_boot.base.reset();
                    env.read(&ov_boot.base, elf_handle, elf_buf_ptr + interp_off + interp_len, @intCast(@min(elf_buf_cap - interp_off - interp_len, 4 << 20)));
                    continue;
                }
                env.handle_close(elf_handle);
                const phys = initPhysMem();
                const cpu: *kw.struct_kw_cpu = @ptrCast(&cpu_block);
                kw.kw_cpu_init(cpu);
                const isa = kw.kw_set_isa(cpu, kw.kw_isa_supported());
                hwcap = elf_mod.hwcapFromIsa(isa);
                mmu = Mmu.init(phys, cpu);
                threads[0] = .{ .state = .ready, .tid = 100, .pgd = mmu.root };
                elf_mod.loadElfWithInterp(&mmu, &threads[0].regs, elf_buf_ptr[0..elf_len], elf_buf_ptr[interp_off .. interp_off + interp_len], argv_slices[0..argv_count], envp_slices[0..envp_count], hwcap) catch {
                    return finishProcess(126);
                };
                boot_phase = .running;
            },
            .loading_err_write => {
                if (!ov_boot.base.isComplete()) return -1;
                return finishProcess(boot_err_code);
            },
            .running => {
                var did_work = false;
                for (0..MAX_THREADS) |step_i| {
                    const idx = (current_tid_idx + step_i) % MAX_THREADS;
                    const t = &threads[idx];
                    if (t.state == .wait_ov or t.state == .wait_futex or t.state == .wait_epoll) {
                        _ = processCompletedThreadOv(t);
                    }
                    if (t.state == .ready) {
                        current_tid_idx = (idx + 1) % MAX_THREADS;
                        stepThread(t);
                        did_work = true;
                        if (boot_phase != .running) break;
                    }
                }
                if (boot_phase != .running) continue;
                if (!did_work) return -1;
            },
            .exited => return exit_code,
        }
    }
}
