//! kwemu.wasm: AArch64 ELF userland emulator bound directly to the Rusticated WASM ABI.
//! Zero JSPI, zero Asyncify: async host I/O and futex/epoll waits park individual emulated
//! threads in linear memory and return from `run()` only when all threads are parked.

const std = @import("std");
const kw = @import("kw_h");
const env = @import("rusticated.zig");
const mmu_mod = @import("mmu.zig");
const elf_mod = @import("elf.zig");
const signals = @import("signals.zig");
const paths = @import("paths.zig");
const PhysAlloc = mmu_mod.PhysAlloc;
const AddressSpace = mmu_mod.AddressSpace;

pub const panic = std.debug.FullPanic(struct {
    fn f(msg: []const u8, _: ?usize) noreturn {
        env.host_panic(msg.ptr, @intCast(msg.len));
        @trap();
    }
}.f);

const INITIAL_PHYS_SIZE: usize = 64 << 20;
const IO_CHUNK_SIZE: usize = 64 * 1024;
const MAX_PROCS: usize = 64;
const MAX_FDS: usize = 1024;
const MAX_OPEN_FILES: usize = 2048;
const MAX_THREADS: usize = 128;
const MAX_PIPES: usize = 128;
const PIPE_CAP: usize = 64 * 1024;
const MAX_EVENTFDS: usize = 128;
const MAX_EPOLLS: usize = 128;
const MAX_EPOLL_ITEMS: usize = 256;
const MAX_MEMFDS: usize = 32;
const MAX_MEMFD_BYTES: u64 = 512 << 20; // 512 MiB via 2-level PhysAlloc index
const MAX_FLOCKS: usize = 64;
const MAX_DNS_REPLIES: usize = 8;
const MAX_READ_AHEADS: usize = 32;
const MAX_DIR_BUFS: usize = 32;
const DIR_BUF_CAP: usize = 16384;
const SLICE_BUDGET: u64 = 100_000;
const NO_FD: u16 = 0xFFFF;

const AT_FDCWD: i64 = -100;
const AT_EMPTY_PATH: u64 = 0x1000;
const AT_SYMLINK_NOFOLLOW: u64 = 0x100;

// Linux aarch64 errno
const EPERM: i64 = 1;
const ENOENT: i64 = 2;
const ESRCH: i64 = 3;
const EINTR: i64 = 4;
const ENOEXEC: i64 = 8;
const EBADF: i64 = 9;
const ECHILD: i64 = 10;
const EAGAIN: i64 = 11;
const ENOMEM: i64 = 12;
const EFAULT: i64 = 14;
const EEXIST: i64 = 17;
const ENOTDIR: i64 = 20;
const EINVAL: i64 = 22;
const EMFILE: i64 = 24;
const ENOTTY: i64 = 25;
const ENOSPC: i64 = 28;
const ESPIPE: i64 = 29;
const EPIPE: i64 = 32;
const ERANGE: i64 = 34;
const ENOSYS: i64 = 38;
const ELOOP: i64 = 40;
const EWOULDBLOCK: i64 = EAGAIN;
const EOPNOTSUPP: i64 = 95;
const EAFNOSUPPORT: i64 = 97;
const ENOTCONN: i64 = 107;
const EINPROGRESS: i64 = 115;

// Linux aarch64 syscall numbers (asm-generic)
const SYS_getcwd: u64 = 17;
const SYS_eventfd2: u64 = 19;
const SYS_epoll_create1: u64 = 20;
const SYS_epoll_ctl: u64 = 21;
const SYS_epoll_pwait: u64 = 22;
const SYS_dup: u64 = 23;
const SYS_dup3: u64 = 24;
const SYS_fcntl: u64 = 25;
const SYS_inotify_init1: u64 = 26;
const SYS_inotify_add_watch: u64 = 27;
const SYS_inotify_rm_watch: u64 = 28;
const SYS_ioctl: u64 = 29;
const SYS_flock: u64 = 32;
const SYS_mkdirat: u64 = 34;
const SYS_unlinkat: u64 = 35;
const SYS_symlinkat: u64 = 36;
const SYS_linkat: u64 = 37;
const SYS_renameat: u64 = 38;
const SYS_statfs: u64 = 43;
const SYS_fstatfs: u64 = 44;
const SYS_ftruncate: u64 = 46;
const SYS_fallocate: u64 = 47;
const SYS_faccessat: u64 = 48;
const SYS_chdir: u64 = 49;
const SYS_fchdir: u64 = 50;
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
const SYS_preadv: u64 = 69;
const SYS_pwritev: u64 = 70;
const SYS_sendfile: u64 = 71;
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
const SYS_waitid: u64 = 95;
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
const SYS_setpgid: u64 = 154;
const SYS_getpgid: u64 = 155;
const SYS_getsid: u64 = 156;
const SYS_setsid: u64 = 157;
const SYS_uname: u64 = 160;
const SYS_getrlimit: u64 = 163;
const SYS_setrlimit: u64 = 164;
const SYS_umask: u64 = 166;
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
const SYS_msync: u64 = 227;
const SYS_mincore: u64 = 232;
const SYS_madvise: u64 = 233;
const SYS_accept4: u64 = 242;
const SYS_wait4: u64 = 260;
const SYS_prlimit64: u64 = 261;
const SYS_renameat2: u64 = 276;
const SYS_getrandom: u64 = 278;
const SYS_memfd_create: u64 = 279;
const SYS_execveat: u64 = 281;
const SYS_copy_file_range: u64 = 285;
const SYS_statx: u64 = 291;
const SYS_clone3: u64 = 435;
const SYS_faccessat2: u64 = 439;

const FdKind = enum {
    none,
    host,
    dev_null,
    dev_zero,
    dev_urandom,
    pipe_read,
    pipe_write,
    socket_pair,
    eventfd,
    epoll,
    socket_tcp,
    socket_udp,
    memfd,
    proc_cmdline,
    inotify,
};

const DnsReply = struct {
    used: bool = false,
    len: usize = 0,
    buf: [512]u8 = undefined,
};

const ReadAhead = struct {
    used: bool = false,
    canceling: bool = false,
    in_flight: bool = false,
    eof: bool = false,
    err: u32 = 0,
    len: usize = 0,
    pos: usize = 0,
    buf: [4096]u8 = undefined,
    ov: env.Overlapped = .{},
};

const DirBuf = struct {
    used: bool = false,
    pos: usize = 0,
    len: usize = 0,
    buf: [DIR_BUF_CAP]u8 = undefined,
};

const OpenFile = struct {
    refcount: u32 = 0,
    kind: FdKind = .none,
    host_handle: u64 = 0,
    is_stdio: bool = false,
    nonblock: bool = false,
    sub_idx: usize = 0, // pipe index, eventfd index, epoll index, or dns_reply index
    sub_idx_w: usize = 0, // write pipe index for socket_pair
    ra_idx: u16 = NO_FD,
    dir_idx: u16 = NO_FD,
    path_len: usize = 0,
    path: [512]u8 = undefined,
    synthetic_off: usize = 0,
    net_af: u16 = 2,
    net_ip: [4]u8 = .{ 0, 0, 0, 0 },
    net_port: u16 = 0,
    net_local_port: u16 = 0,
    net_state: u8 = 0, // 0=init, 1=connecting, 2=connected, 3=listening
    net_err: i32 = 0,
    sock_shut_rd: bool = false,
    sock_shut_wr: bool = false,
    net_ov: env.Overlapped = .{},
};

const FdSlot = struct {
    open_file_idx: u16 = NO_FD,
    cloexec: bool = false,
};

const ProcState = enum {
    free,
    alive,
    zombie,
};

const Process = struct {
    state: ProcState = .free,
    pid: i32 = 0,
    ppid: i32 = 0,
    pgid: i32 = 0,
    sid: i32 = 100,
    as: AddressSpace = .{ .retain_file = retainOpenFile, .release_file = releaseOpenFile },
    fds: [MAX_FDS]FdSlot = @splat(.{}),
    cwd_len: usize = 0,
    cwd: [1024]u8 = undefined,
    exe_path_len: usize = 0,
    exe_path: [512]u8 = undefined,
    sigactions: [signals.NSIG]signals.SigAction = std.mem.zeroes([signals.NSIG]signals.SigAction),
    umask: u32 = 0o022,
    exit_status: i32 = 0,
    exit_signal: u8 = 17,
    vfork_parent_tid: i32 = 0,
};

const MemFd = struct {
    used: bool = false,
    size: u64 = 0,
    dir_pa: u64 = 0, // 4 KiB frame of 512 L1 table PAs -> 512 data frames each
};

const FileLock = struct {
    used: bool = false,
    mode: u8 = 0, // 1 = SH, 2 = EX
    holder_pid: i32 = 0,
    of_idx: u16 = NO_FD,
    is_ofd: bool = false,
    path_len: usize = 0,
    path: [512]u8 = undefined,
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
    open_file_idx: u16 = NO_FD,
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
    wait_inotify,
    wait_child,
    wait_vfork,
    wait_flock,
    canceling,
    exited,
};

const WaitKind = enum {
    none,
    read,
    write,
    readv,
    writev,
    preadv,
    pwritev,
    copy_read,
    copy_write,
    openat,
    inotify_open,
    lseek,
    stat,
    chdir_stat,
    simple_errno,
    readlink,
    getdents,
    sleep,
    mmap_read,
    mmap_page_in,
    vma_sync,
    exec_open,
    exec_hdr,
    exec_phdr,
    exec_interp_path,
    exec_seg,
    net_connect,
    net_listen,
    net_accept,
    dns_lookup,
    fault_exit,
};

const Thread = struct {
    state: ThreadState = .free,
    wait_kind: WaitKind = .none,
    proc_idx: usize = 0,
    tid: i32 = 0,
    regs: kw.struct_kw_regs = std.mem.zeroes(kw.struct_kw_regs),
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
    futex_pa: u64 = 0,
    futex_private: bool = true,
    pipe_idx: usize = 0,
    epoll_idx: usize = 0,
    epoll_events_va: u64 = 0,
    epoll_maxevents: usize = 0,
    wait_pid: i64 = 0,
    wait_idtype: u64 = 0,
    wait_options: u32 = 0,
    wait_rusage_va: u64 = 0,

    pending_va: u64 = 0,
    pending_len: usize = 0,
    pending_flags: u32 = 0,
    pending_fd: usize = 0,
    pending_iov_va: u64 = 0,
    pending_iov_cnt: usize = 0,
    pending_iov_idx: usize = 0,
    pending_iov_off: u64 = 0,
    pending_total: usize = 0,
    pending_statx: bool = false,
    pending_open_cloexec: bool = false,
    pending_open_nonblock: bool = false,
    pending_open_path_len: usize = 0,
    pending_mmap_va: u64 = 0,
    pending_mmap_off: u64 = 0,
    pending_mmap_rem: usize = 0,
    pending_mmap_prot: u64 = 0,
    copy_out_fd: usize = 0,
    copy_in_off_va: u64 = 0,
    copy_out_off_va: u64 = 0,
    copy_in_off: u64 = 0,
    copy_out_off: u64 = 0,
    copy_rem: usize = 0,
    copy_total: usize = 0,
    copy_use_in_off: bool = false,
    copy_use_out_off: bool = false,

    io_buf: [IO_CHUNK_SIZE]u8 = undefined,
    path_buf1: [2048]u8 = undefined,
    path_buf2: [2048]u8 = undefined,
    stat_out: env.AbiStat = .{},
};

const MAX_EXEC_STAGE_FRAMES: usize = 32;
const MAX_EXEC_PHDRS: usize = 32;
const MAX_EXEC_ARGS: usize = 1024;

const ExecState = struct {
    active: bool = false,
    is_boot: bool = false,
    stage_frames: [MAX_EXEC_STAGE_FRAMES]u64 = @splat(0),
    stage_frame_cnt: usize = 0,
    stage_byte_off: usize = 0,
    argv_off: [MAX_EXEC_ARGS]u32 = undefined,
    argv_len: [MAX_EXEC_ARGS]u16 = undefined,
    argv_cnt: usize = 0,
    envp_off: [256]u32 = undefined,
    envp_len: [256]u16 = undefined,
    envp_cnt: usize = 0,
    shebang_hops: u8 = 0,
    handle: u64 = 0,
    new_as: AddressSpace = .{},
    is_interp: bool = false,
    phdrs: [MAX_EXEC_PHDRS]elf_mod.Phdr = undefined,
    phnum: usize = 0,
    ph_idx: usize = 0,
    seg_off: u64 = 0,
    e_entry: u64 = 0,
    e_phoff: u64 = 0,
    e_phentsize: u16 = 0,
    e_phnum: u16 = 0,
    pie_base: u64 = 0,
    phdr_va: u64 = 0,
    max_va: u64 = 0,
    at_base: u64 = 0,
    start_pc: u64 = 0,
    interp_off: u64 = 0,
    interp_len: u64 = 0,
    interp_path_len: usize = 0,
    interp_path: [256]u8 = undefined,
    exe_path_len: usize = 0,
    exe_path: [512]u8 = undefined,
};

const BootPhase = enum {
    uninit,
    booting,
    running,
    exited,
};

var cpu_block: [kw.KW_CPU_SIZE]u8 align(8) = undefined;
var boot_phase: BootPhase = .uninit;
var phys_initialized: bool = false;
var phys: PhysAlloc = undefined;
var hwcap: u64 = 0;
var host_platform: env.AbiPlatformInfo = .{};
const EventFd = struct {
    used: bool = false,
    val: u64 = 0,
    semaphore: bool = false,
};

var processes: [MAX_PROCS]Process = @splat(.{});
var proc_vmas: [MAX_PROCS][mmu_mod.MAX_VMAS]mmu_mod.Vma = @splat(@splat(.{}));
var exec_vmas: [MAX_THREADS][mmu_mod.MAX_VMAS]mmu_mod.Vma = @splat(@splat(.{}));
var open_files: [MAX_OPEN_FILES]OpenFile = @splat(.{});
var pipes: [MAX_PIPES]Pipe = std.mem.zeroes([MAX_PIPES]Pipe);
var eventfds: [MAX_EVENTFDS]EventFd = std.mem.zeroes([MAX_EVENTFDS]EventFd);

const MAX_INOTIFIES: usize = 16;
const MAX_INOTIFY_WATCHES: usize = 32;
const INOTIFY_QUEUE_CAP: usize = 4096;

const InotifyWatch = struct {
    used: bool = false,
    wd: i32 = 0,
    mask: u32 = 0,
    host_handle: u64 = 0,
    in_flight: bool = false,
    canceling: bool = false,
    ov: env.Overlapped = .{},
    buf: [1024]u8 = undefined,
};

const InotifyInstance = struct {
    used: bool = false,
    next_wd: i32 = 1,
    watches: [MAX_INOTIFY_WATCHES]InotifyWatch = @splat(.{}),
    queue: [INOTIFY_QUEUE_CAP]u8 = undefined,
    q_len: usize = 0,
};

var inotifies: [MAX_INOTIFIES]InotifyInstance = std.mem.zeroes([MAX_INOTIFIES]InotifyInstance);

fn watchEventsToInotifyMask(ev: u32) u32 {
    var m: u32 = 0;
    if ((ev & env.WATCH_EVENT_CREATE) != 0) m |= 0x0000_0100; // IN_CREATE
    if ((ev & env.WATCH_EVENT_MODIFY) != 0) m |= 0x0000_0002; // IN_MODIFY
    if ((ev & env.WATCH_EVENT_REMOVE) != 0) m |= 0x0000_0200; // IN_DELETE
    if ((ev & env.WATCH_EVENT_RENAME_FROM) != 0) m |= 0x0000_0040; // IN_MOVED_FROM
    if ((ev & env.WATCH_EVENT_RENAME_TO) != 0) m |= 0x0000_0080; // IN_MOVED_TO
    if ((ev & env.WATCH_EVENT_ATTRIB) != 0) m |= 0x0000_0004; // IN_ATTRIB
    if ((ev & env.WATCH_EVENT_IS_DIR) != 0) m |= 0x4000_0000; // IN_ISDIR
    if ((ev & env.WATCH_EVENT_RESCAN) != 0) m |= 0x0000_4000; // IN_Q_OVERFLOW
    if (m == 0) m = 0x0000_0002;
    return m;
}

fn appendInotifyEvent(ino: *InotifyInstance, wd: i32, mask: u32, cookie: u32, name: []const u8) void {
    const name_padded: usize = if (name.len == 0) 0 else ((name.len + 1 + 3) & ~@as(usize, 3));
    const rec_len = 16 + name_padded;
    if (ino.q_len + rec_len > INOTIFY_QUEUE_CAP) return;
    std.mem.writeInt(i32, ino.queue[ino.q_len..][0..4], wd, .little);
    std.mem.writeInt(u32, ino.queue[ino.q_len + 4 ..][0..4], mask, .little);
    std.mem.writeInt(u32, ino.queue[ino.q_len + 8 ..][0..4], cookie, .little);
    std.mem.writeInt(u32, ino.queue[ino.q_len + 12 ..][0..4], @intCast(name_padded), .little);
    if (name_padded > 0) {
        @memcpy(ino.queue[ino.q_len + 16 ..][0..name.len], name);
        @memset(ino.queue[ino.q_len + 16 + name.len ..][0 .. name_padded - name.len], 0);
    }
    ino.q_len += rec_len;
}

fn wakeInotifyWaiters(ino_idx: usize) void {
    for (&threads) |*cand| {
        if (cand.state == .wait_inotify and cand.epoll_idx == ino_idx) {
            cand.state = .ready;
        }
    }
    wakePipeWaiters(0);
}

fn pollInotifies() void {
    for (&inotifies, 0..) |*ino, ino_idx| {
        if (!ino.used) continue;
        var woke = false;
        for (&ino.watches) |*w| {
            if (!w.used or !w.in_flight) continue;
            if (!w.ov.isComplete()) continue;
            w.in_flight = false;
            if (w.canceling) {
                if (w.host_handle != 0) env.handle_close(w.host_handle);
                w.* = .{};
                continue;
            }
            if (w.ov.err == 0 and w.ov.result_ext >= @sizeOf(env.AbiWatchEvent)) {
                const total: usize = @intCast(@min(w.ov.result_ext, w.buf.len));
                var off: usize = 0;
                while (off + @sizeOf(env.AbiWatchEvent) <= total) {
                    const ev_bits = std.mem.readInt(u32, w.buf[off..][0..4], .little);
                    const cookie = std.mem.readInt(u32, w.buf[off + 4 ..][0..4], .little);
                    const plen = std.mem.readInt(u32, w.buf[off + 8 ..][0..4], .little);
                    const rec_size = (@sizeOf(env.AbiWatchEvent) + plen + 3) & ~@as(usize, 3);
                    if (off + @sizeOf(env.AbiWatchEvent) + plen > total) break;
                    const name = w.buf[off + @sizeOf(env.AbiWatchEvent) ..][0..plen];
                    const lmask = watchEventsToInotifyMask(ev_bits);
                    const wd_out: i32 = if ((ev_bits & env.WATCH_EVENT_RESCAN) != 0) -1 else w.wd;
                    if ((lmask & 0x0000_4000) != 0 or (lmask & w.mask) != 0 or w.mask == 0) {
                        appendInotifyEvent(ino, wd_out, lmask, cookie, name);
                        woke = true;
                    }
                    off += rec_size;
                }
            }
            if (w.host_handle != 0) {
                w.ov.reset();
                w.in_flight = true;
                env.watch_read(&w.ov, w.host_handle, &w.buf, w.buf.len);
            }
        }
        if (woke) wakeInotifyWaiters(ino_idx);
    }
}

fn closeInotifyInstance(ino_idx: usize) void {
    const ino = &inotifies[ino_idx];
    for (&ino.watches) |*w| {
        if (!w.used) continue;
        if (w.in_flight) {
            w.canceling = true;
            env.cancel(&w.ov);
        } else {
            if (w.host_handle != 0) env.handle_close(w.host_handle);
            w.* = .{};
        }
    }
    ino.used = false;
    ino.q_len = 0;
}
var epolls: [MAX_EPOLLS]Epoll = std.mem.zeroes([MAX_EPOLLS]Epoll);
var memfds: [MAX_MEMFDS]MemFd = @splat(.{});
var flocks: [MAX_FLOCKS]FileLock = @splat(.{});
var dns_replies: [MAX_DNS_REPLIES]DnsReply = @splat(.{});
var read_aheads: [MAX_READ_AHEADS]ReadAhead = @splat(.{});
var dir_bufs: [MAX_DIR_BUFS]DirBuf = @splat(.{});
var threads: [MAX_THREADS]Thread = std.mem.zeroes([MAX_THREADS]Thread);
var exec_states: [MAX_THREADS]ExecState = @splat(.{});
var next_tid: i32 = 100;
var next_pid: i32 = 100;
var current_tid_idx: usize = 0;
var exit_code: i32 = 0;
var ov_yield: env.Overlapped = .{};
var tty_fg_pgid: i32 = 100;
var tty_termios: [60]u8 = init: {
    var t: [60]u8 = std.mem.zeroes([60]u8);
    std.mem.writeInt(u32, t[0..4], 0x0500, .little); // c_iflag: ICRNL | IXON
    std.mem.writeInt(u32, t[4..8], 0x0005, .little); // c_oflag: OPOST | ONLCR
    std.mem.writeInt(u32, t[8..12], 0x00bf, .little); // c_cflag: B38400 | CS8 | CREAD
    std.mem.writeInt(u32, t[12..16], 0x8a3b, .little); // c_lflag: ISIG | ICANON | ECHO | ECHOE | ECHOK | IEXTEN
    t[17 + 0] = 3; // VINTR
    t[17 + 1] = 28; // VQUIT
    t[17 + 2] = 127; // VERASE
    t[17 + 3] = 21; // VKILL
    t[17 + 4] = 4; // VEOF
    t[17 + 6] = 1; // VMIN
    break :init t;
};
var ov_sigint: env.Overlapped = .{};
var ov_sigwinch: env.Overlapped = .{};
var ov_tty_echo: env.Overlapped = .{};
var sigs_armed: bool = false;

var tty_edit_buf: [4096]u8 = undefined;
var tty_edit_len: usize = 0;
var tty_ready_buf: [4096]u8 = undefined;
var tty_ready_len: usize = 0;
var tty_pending_eof: bool = false;

fn ttyEchoBytes(bytes: []const u8) void {
    if (bytes.len == 0) return;
    ov_tty_echo.reset();
    env.write(&ov_tty_echo, 1, bytes.ptr, @intCast(bytes.len));
}

fn ttyPushReady(b: u8) void {
    if (tty_ready_len < tty_ready_buf.len) {
        tty_ready_buf[tty_ready_len] = b;
        tty_ready_len += 1;
    }
}

fn ttyFlushEditToReady() void {
    for (tty_edit_buf[0..tty_edit_len]) |b| {
        ttyPushReady(b);
    }
    tty_edit_len = 0;
}

fn ttyProcessInput(raw: []const u8) void {
    const c_iflag = std.mem.readInt(u32, tty_termios[0..4], .little);
    const c_lflag = std.mem.readInt(u32, tty_termios[12..16], .little);
    const is_canon = (c_lflag & 2) != 0;
    const do_echo = (c_lflag & 8) != 0;
    const do_icrnl = (c_iflag & 0x0100) != 0;

    if (!is_canon) {
        ttyFlushEditToReady();
        for (raw) |b| {
            const ch = if (do_icrnl and b == '\r') @as(u8, '\n') else b;
            ttyPushReady(ch);
        }
        return;
    }

    for (raw) |b| {
        if (b == 0x7f or b == 0x08) {
            if (tty_edit_len > 0) {
                tty_edit_len -= 1;
                if (do_echo) ttyEchoBytes("\x08 \x08");
            }
            continue;
        }
        if (b == 0x04) { // VEOF
            if (tty_edit_len > 0) {
                ttyFlushEditToReady();
            } else {
                tty_pending_eof = true;
            }
            continue;
        }
        const ch = if (do_icrnl and b == '\r') @as(u8, '\n') else b;
        if (tty_edit_len < tty_edit_buf.len) {
            tty_edit_buf[tty_edit_len] = ch;
            tty_edit_len += 1;
        }
        if (do_echo) {
            if (ch == '\n') {
                ttyEchoBytes("\r\n");
            } else if (ch >= 0x20) {
                ttyEchoBytes(&.{ch});
            }
        }
        if (ch == '\n') {
            ttyFlushEditToReady();
        }
    }
}

fn ttyDrainReady(dst: []u8) ?usize {
    if (tty_ready_len > 0) {
        const n = @min(dst.len, tty_ready_len);
        @memcpy(dst[0..n], tty_ready_buf[0..n]);
        const rem = tty_ready_len - n;
        if (rem > 0) {
            std.mem.copyForwards(u8, tty_ready_buf[0..rem], tty_ready_buf[n..tty_ready_len]);
        }
        tty_ready_len = rem;
        return n;
    }
    if (tty_pending_eof) {
        tty_pending_eof = false;
        return 0;
    }
    return null;
}

fn initPhysMem() []align(4096) u8 {
    if (phys_initialized) return phys.mem;
    const pages = INITIAL_PHYS_SIZE / 65536;
    const old = @wasmMemoryGrow(0, pages + 1);
    if (old < 0) @panic("kwemu: wasmMemoryGrow failed");
    const start = std.mem.alignForward(usize, @as(usize, @intCast(old)) * 65536, 4096);
    phys_initialized = true;
    return @as([*]align(4096) u8, @ptrFromInt(start))[0..INITIAL_PHYS_SIZE];
}

fn initFds(proc: *Process) void {
    for (&proc.fds) |*s| s.* = .{};
    for (0..3) |i| {
        const of_idx = allocOpenFile() orelse @panic("kwemu: no open_files for stdio");
        open_files[of_idx] = .{
            .refcount = 1,
            .kind = .host,
            .host_handle = i,
            .is_stdio = true,
        };
        proc.fds[i] = .{ .open_file_idx = of_idx, .cloexec = false };
    }
}

fn allocOpenFile() ?u16 {
    for (&open_files, 0..) |*of, i| {
        if (of.refcount == 0) {
            of.* = .{};
            return @intCast(i);
        }
    }
    return null;
}

fn getFdSlot(proc: *Process, fd_raw: u64) ?*FdSlot {
    if (fd_raw >= MAX_FDS) return null;
    const slot = &proc.fds[@intCast(fd_raw)];
    if (slot.open_file_idx == NO_FD) return null;
    return slot;
}

fn getFd(proc: *Process, fd_raw: u64) ?*OpenFile {
    const slot = getFdSlot(proc, fd_raw) orelse return null;
    return &open_files[slot.open_file_idx];
}

fn allocFd(proc: *Process, min_fd: usize) ?usize {
    if (min_fd >= MAX_FDS) return null;
    for (proc.fds[min_fd..], min_fd..) |slot, i| {
        if (slot.open_file_idx == NO_FD) return i;
    }
    return null;
}

fn retainOpenFile(of_idx: u16) void {
    if (of_idx >= MAX_OPEN_FILES) return;
    open_files[of_idx].refcount += 1;
}

fn dupFdSlot(proc: *Process, src_of_idx: u16, dst_fd: usize, cloexec: bool) void {
    proc.fds[dst_fd] = .{ .open_file_idx = src_of_idx, .cloexec = cloexec };
    const of = &open_files[src_of_idx];
    of.refcount += 1;
    if (of.kind == .pipe_read) pipes[of.sub_idx].readers += 1;
    if (of.kind == .pipe_write) pipes[of.sub_idx].writers += 1;
    if (of.kind == .socket_pair) {
        if (!of.sock_shut_rd) pipes[of.sub_idx].readers += 1;
        if (!of.sock_shut_wr) pipes[of.sub_idx_w].writers += 1;
    }
}

fn releaseOpenFile(of_idx: u16) void {
    const of = &open_files[of_idx];
    if (of.refcount == 0) return;
    of.refcount -= 1;
    switch (of.kind) {
        .pipe_read => {
            const p = &pipes[of.sub_idx];
            if (p.readers > 0) p.readers -= 1;
            if (p.readers == 0 and p.writers == 0) p.used = false;
            wakePipeWaiters(of.sub_idx);
        },
        .pipe_write => {
            const p = &pipes[of.sub_idx];
            if (p.writers > 0) p.writers -= 1;
            if (p.readers == 0 and p.writers == 0) p.used = false;
            wakePipeWaiters(of.sub_idx);
        },
        .socket_pair => {
            if (!of.sock_shut_rd) {
                const pr = &pipes[of.sub_idx];
                if (pr.readers > 0) pr.readers -= 1;
                if (pr.readers == 0 and pr.writers == 0) pr.used = false;
                wakePipeWaiters(of.sub_idx);
            }
            if (!of.sock_shut_wr) {
                const pw = &pipes[of.sub_idx_w];
                if (pw.writers > 0) pw.writers -= 1;
                if (pw.readers == 0 and pw.writers == 0) pw.used = false;
                wakePipeWaiters(of.sub_idx_w);
            }
        },
        else => {},
    }
    if (of.refcount == 0) {
        if (of.ra_idx != NO_FD) {
            const ra = &read_aheads[of.ra_idx];
            if (ra.in_flight) {
                env.cancel(&ra.ov);
                ra.canceling = true;
            } else {
                ra.* = .{};
            }
            of.ra_idx = NO_FD;
        }
        if (of.dir_idx != NO_FD) {
            dir_bufs[of.dir_idx] = .{};
            of.dir_idx = NO_FD;
        }
        switch (of.kind) {
            .host, .socket_tcp => {
                if (!of.is_stdio and of.host_handle != std.math.maxInt(u64)) {
                    env.handle_close(of.host_handle);
                }
            },
            .socket_udp => {
                if (of.sub_idx < MAX_DNS_REPLIES) dns_replies[of.sub_idx] = .{};
            },
            .eventfd => eventfds[of.sub_idx].used = false,
            .inotify => closeInotifyInstance(of.sub_idx),
            .epoll => epolls[of.sub_idx].used = false,
            .memfd => {
                memfdFree(&memfds[of.sub_idx]);
                memfds[of.sub_idx] = .{};
            },
            else => {},
        }
        releaseLocksForOpenFile(of_idx);
        of.* = .{};
    }
}

fn closeFd(proc: *Process, fd: usize) void {
    const slot = &proc.fds[fd];
    if (slot.open_file_idx == NO_FD) return;
    const of_idx = slot.open_file_idx;
    slot.* = .{};
    releaseLocksForPidOnPath(proc.pid, of_idx);
    releaseOpenFile(of_idx);
}

fn finishProcess(code: i32) i32 {
    exit_code = code;
    boot_phase = .exited;
    for (&threads) |*t| {
        if (t.state != .free) t.state = .exited;
    }
    _ = env.process_exit(code, 0);
    return code;
}

inline fn threadIdx(t: *Thread) usize {
    return (@intFromPtr(t) - @intFromPtr(&threads[0])) / @sizeOf(Thread);
}

fn allocThread() ?usize {
    for (&threads, 0..) |*cand, idx| {
        if (cand.state == .free or cand.state == .exited) return idx;
    }
    return null;
}

fn cancelThread(cand: *Thread) void {
    if (cand.timer_armed) {
        env.cancel(&cand.ov_timer);
        cand.timer_armed = false;
    }
    if (cand.state == .wait_ov) {
        env.cancel(&cand.ov.base);
        cand.state = .canceling;
    } else {
        cand.state = .free;
    }
}

fn wakeVforkParent(proc: *Process) void {
    if (proc.vfork_parent_tid == 0) return;
    const ptid = proc.vfork_parent_tid;
    proc.vfork_parent_tid = 0;
    for (&threads) |*cand| {
        if (cand.state == .wait_vfork and cand.tid == ptid) {
            cand.state = .ready;
            break;
        }
    }
}

fn terminateProcess(proc_idx: usize, status: i32) void {
    const proc = &processes[proc_idx];
    if (proc.state != .alive) return;

    for (&threads, 0..) |*cand, idx| {
        if (cand.state != .free and cand.proc_idx == proc_idx) {
            if (exec_states[idx].active) freeExecStage(&exec_states[idx]);
            cancelThread(cand);
        }
    }

    for (0..MAX_FDS) |fd| {
        closeFd(proc, fd);
    }
    releaseLocksForPid(proc.pid);

    proc.as.destroy(&phys);
    if (phys.cpu.pgd == 0) kw.kw_set_pgd(phys.cpu, 0);
    wakeVforkParent(proc);

    // Reparent children to init process (processes[0])
    const init_pid = processes[0].pid;
    for (&processes) |*child| {
        if (child.state != .free and child.ppid == proc.pid) {
            child.ppid = init_pid;
        }
    }

    if (proc_idx == 0) {
        const code: i32 = if ((status & 0x7f) != 0) 128 + (status & 0x7f) else (status >> 8) & 0xff;
        _ = finishProcess(code);
        return;
    }

    proc.exit_status = status;
    proc.state = .zombie;

    // Notify parent with SIGCHLD and wake any .wait_child waiters
    for (&processes, 0..) |*parent, p_idx| {
        if (parent.state == .alive and parent.pid == proc.ppid) {
            if (proc.exit_signal >= 1 and proc.exit_signal <= 64) {
                for (&threads) |*pt| {
                    if (pt.state != .free and pt.state != .exited and pt.state != .canceling and pt.proc_idx == p_idx) {
                        pt.pending_sigs |= (@as(u64, 1) << @intCast(proc.exit_signal - 1));
                        break;
                    }
                }
            }
            break;
        }
    }
}

fn matchWaitChild(child: *const Process, parent: *const Process, pid_signed: i64) bool {
    if (child.state == .free or child.ppid != parent.pid) return false;
    if (pid_signed > 0) return child.pid == pid_signed;
    if (pid_signed == -1) return true;
    if (pid_signed == 0) return child.pgid == parent.pgid;
    return child.pgid == -pid_signed;
}

fn tryReapWait4(proc: *Process, pid_signed: i64, wstatus_va: u64, rusage_va: u64) ?i64 {
    var has_match = false;
    for (&processes) |*child| {
        if (!matchWaitChild(child, proc, pid_signed)) continue;
        has_match = true;
        if (child.state == .zombie) {
            if (wstatus_va != 0) {
                if (!proc.as.writeUserU32(&phys, wstatus_va, @bitCast(child.exit_status))) {
                    return -EFAULT;
                }
            }
            if (rusage_va != 0) {
                var rusage: [144]u8 = std.mem.zeroes([144]u8);
                if (!proc.as.copyToUser(&phys, rusage_va, &rusage)) {
                    return -EFAULT;
                }
            }
            const rpid: i64 = child.pid;
            child.* = .{};
            return rpid;
        }
    }
    if (!has_match) return -ECHILD;
    return null;
}

fn tryReapWaitid(proc: *Process, idtype: u64, id: u64, infop_va: u64, options: u32) ?i64 {
    const WNOWAIT: u32 = 0x0100_0000;
    const pid_signed: i64 = switch (idtype) {
        0 => -1, // P_ALL
        1 => @intCast(@as(i64, @bitCast(id))), // P_PID
        2 => -@as(i64, @intCast(@as(i64, @bitCast(id)))), // P_PGID
        else => return -EINVAL,
    };
    var has_match = false;
    for (&processes) |*child| {
        if (!matchWaitChild(child, proc, pid_signed)) continue;
        has_match = true;
        if (child.state == .zombie) {
            if (infop_va != 0) {
                var si: [128]u8 = std.mem.zeroes([128]u8);
                std.mem.writeInt(i32, si[0..4], 17, .little); // SIGCHLD
                const sig = child.exit_status & 0x7f;
                const si_code: i32 = if (sig != 0) 2 else 1; // CLD_KILLED : CLD_EXITED
                const si_status: i32 = if (sig != 0) sig else (child.exit_status >> 8) & 0xff;
                std.mem.writeInt(i32, si[8..12], si_code, .little);
                std.mem.writeInt(i32, si[16..20], child.pid, .little);
                std.mem.writeInt(i32, si[24..28], si_status, .little);
                if (!proc.as.copyToUser(&phys, infop_va, &si)) return -EFAULT;
            }
            if ((options & WNOWAIT) == 0) {
                child.* = .{};
            }
            return 0;
        }
    }
    if (!has_match) return -ECHILD;
    return null;
}

fn doClone(
    t: *Thread,
    flags: u64,
    newsp: u64,
    parent_tid_va: u64,
    tls_va: u64,
    child_tid_va: u64,
    exit_sig: u8,
) bool {
    const proc = &processes[t.proc_idx];
    const CLONE_VM: u64 = 0x100;
    const CLONE_VFORK: u64 = 0x4000;
    const CLONE_SETTLS: u64 = 0x80000;
    const CLONE_PARENT_SETTID: u64 = 0x100000;
    const CLONE_CHILD_CLEARTID: u64 = 0x200000;
    const CLONE_CHILD_SETTID: u64 = 0x1000000;

    const c_tidx = allocThread() orelse {
        t.regs.x[0] = @bitCast(-EAGAIN);
        return false;
    };

    if ((flags & CLONE_VM) != 0 and (flags & CLONE_VFORK) == 0) {
        // Thread creation in the same Process
        next_tid += 1;
        const ctid = next_tid;
        const child = &threads[c_tidx];
        child.* = .{
            .state = .ready,
            .proc_idx = t.proc_idx,
            .tid = ctid,
            .regs = t.regs,
            .sigmask = t.sigmask,
            .clear_child_tid = if ((flags & CLONE_CHILD_CLEARTID) != 0) child_tid_va else 0,
        };
        child.regs.x[0] = 0;
        if (newsp != 0) child.regs.sp = newsp;
        if ((flags & CLONE_SETTLS) != 0) child.regs.tpidr_el0 = tls_va;
        if ((flags & CLONE_PARENT_SETTID) != 0 and parent_tid_va != 0) {
            _ = proc.as.writeUserU32(&phys, parent_tid_va, @intCast(ctid));
        }
        if ((flags & CLONE_CHILD_SETTID) != 0 and child_tid_va != 0) {
            _ = proc.as.writeUserU32(&phys, child_tid_va, @intCast(ctid));
        }
        t.regs.x[0] = @intCast(ctid);
        return false;
    }

    // fork or vfork: allocate a new Process with COW-cloned AddressSpace
    const c_pidx: usize = blk: {
        for (&processes, 0..) |*cand, idx| {
            if (cand.state == .free) break :blk idx;
        }
        t.regs.x[0] = @bitCast(-EAGAIN);
        return false;
    };

    next_pid += 1;
    const cpid = next_pid;
    next_tid += 1;
    const ctid = cpid; // main thread tid == pid

    var shared_ranges: [mmu_mod.MAX_VMAS][2]u64 = undefined;
    var shared_cnt: usize = 0;
    for (proc.as.vmas) |v| {
        if (v.used and v.shared) {
            shared_ranges[shared_cnt] = .{ v.start, v.end };
            shared_cnt += 1;
        }
    }

    const cloned_as = proc.as.cloneWithShared(&phys, &proc_vmas[c_pidx], shared_ranges[0..shared_cnt]) orelse {
        t.regs.x[0] = @bitCast(-ENOMEM);
        return false;
    };

    const cproc = &processes[c_pidx];
    cproc.* = .{
        .state = .alive,
        .pid = cpid,
        .ppid = proc.pid,
        .pgid = proc.pgid,
        .sid = proc.sid,
        .as = cloned_as,
        .cwd_len = proc.cwd_len,
        .exe_path_len = proc.exe_path_len,
        .sigactions = proc.sigactions,
        .umask = proc.umask,
        .exit_signal = exit_sig,
        .vfork_parent_tid = if ((flags & CLONE_VFORK) != 0) t.tid else 0,
    };
    @memcpy(cproc.cwd[0..proc.cwd_len], proc.cwd[0..proc.cwd_len]);
    @memcpy(cproc.exe_path[0..proc.exe_path_len], proc.exe_path[0..proc.exe_path_len]);
    for (proc.fds, 0..) |slot, fd_i| {
        if (slot.open_file_idx != NO_FD) {
            dupFdSlot(cproc, slot.open_file_idx, fd_i, slot.cloexec);
        }
    }

    const child = &threads[c_tidx];
    child.* = .{
        .state = .ready,
        .proc_idx = c_pidx,
        .tid = ctid,
        .regs = t.regs,
        .sigmask = t.sigmask,
        .clear_child_tid = if ((flags & CLONE_CHILD_CLEARTID) != 0) child_tid_va else 0,
    };
    child.regs.x[0] = 0;
    if (newsp != 0) child.regs.sp = newsp;
    if ((flags & CLONE_SETTLS) != 0) child.regs.tpidr_el0 = tls_va;
    if ((flags & CLONE_PARENT_SETTID) != 0 and parent_tid_va != 0) {
        _ = proc.as.writeUserU32(&phys, parent_tid_va, @intCast(cpid));
    }
    if ((flags & CLONE_CHILD_SETTID) != 0 and child_tid_va != 0) {
        _ = cproc.as.writeUserU32(&phys, child_tid_va, @intCast(ctid));
    }

    t.regs.x[0] = @intCast(cpid);
    if ((flags & CLONE_VFORK) != 0) {
        t.state = .wait_vfork;
        return true;
    }
    return false;
}

fn stageAppend(es: *ExecState, s: []const u8) ?u32 {
    const start_off: usize = es.stage_byte_off;
    var rem = s;
    while (rem.len > 0) {
        const frame_idx: usize = @intCast(es.stage_byte_off / mmu_mod.PAGE);
        const in_frame: usize = @intCast(es.stage_byte_off % mmu_mod.PAGE);
        if (frame_idx >= MAX_EXEC_STAGE_FRAMES) return null;
        if (frame_idx >= es.stage_frame_cnt) {
            es.stage_frames[es.stage_frame_cnt] = phys.allocFrame() orelse return null;
            es.stage_frame_cnt += 1;
        }
        const avail: usize = @intCast(mmu_mod.PAGE - in_frame);
        const n = @min(rem.len, avail);
        const ptr = phys.hostPtr(es.stage_frames[frame_idx]);
        @memcpy(ptr[in_frame .. in_frame + n], rem[0..n]);
        es.stage_byte_off += n;
        rem = rem[n..];
    }
    return @intCast(start_off);
}

fn stageRead(es: *const ExecState, off: u32, len: u16, out: []u8) []const u8 {
    var pos: usize = off;
    var done: usize = 0;
    while (done < len) {
        const frame_idx: usize = @intCast(pos / mmu_mod.PAGE);
        const in_frame: usize = @intCast(pos % mmu_mod.PAGE);
        const n: usize = @min(@as(usize, len) - done, @as(usize, @intCast(mmu_mod.PAGE)) - in_frame);
        const ptr = phys.hostPtr(es.stage_frames[frame_idx]);
        @memcpy(out[done .. done + n], ptr[in_frame .. in_frame + n]);
        pos += n;
        done += n;
    }
    return out[0..len];
}

fn freeExecStage(es: *ExecState) void {
    if (es.handle != 0) {
        env.handle_close(es.handle);
        es.handle = 0;
    }
    if (es.new_as.pgd != 0) {
        es.new_as.destroy(&phys);
    }
    for (es.stage_frames[0..es.stage_frame_cnt]) |pa| {
        if (pa != 0) phys.decRef(pa);
    }
    es.* = .{};
}

fn parseBootArgsAndEnv(es: *ExecState, buf: []u8, proc_cwd: []const u8) bool {
    const host_sep = host_platform.path_separator;
    const host_list_sep = host_platform.path_list_separator;
    const translate_env = (host_sep != '/' or host_list_sep != ':');

    const a_info = env.get_args(buf.ptr, @intCast(buf.len));
    const a_bytes: usize = @intCast(@as(u64, @bitCast(a_info)) & 0xFFFF_FFFF);
    es.argv_cnt = 0;
    var start: usize = 0;
    for (buf[0..@min(a_bytes, buf.len)], 0..) |b, i| {
        if (b == 0) {
            if (es.argv_cnt < es.argv_off.len) {
                const s = buf[start..i];
                const off = stageAppend(es, s) orelse return false;
                es.argv_off[es.argv_cnt] = off;
                es.argv_len[es.argv_cnt] = @intCast(s.len);
                es.argv_cnt += 1;
            }
            start = i + 1;
        }
    }
    if (es.argv_cnt >= 2) {
        var tmp: [512]u8 = undefined;
        const a0 = stageRead(es, es.argv_off[0], @min(es.argv_len[0], tmp.len), &tmp);
        if (std.mem.endsWith(u8, a0, ".wasm")) {
            for (1..es.argv_cnt) |i| {
                es.argv_off[i - 1] = es.argv_off[i];
                es.argv_len[i - 1] = es.argv_len[i];
            }
            es.argv_cnt -= 1;
        }
    }
    if (es.argv_cnt > 0 and host_sep != '/') {
        var raw_a0: [1024]u8 = undefined;
        var norm_a0: [1024]u8 = undefined;
        const a0 = stageRead(es, es.argv_off[0], @min(es.argv_len[0], raw_a0.len), &raw_a0);
        if (paths.fromHostPath(host_sep, a0, &norm_a0)) |posix_a0| {
            if (stageAppend(es, posix_a0)) |off| {
                es.argv_off[0] = off;
                es.argv_len[0] = @intCast(posix_a0.len);
            }
        }
    }

    const e_info = env.get_env(buf.ptr, @intCast(buf.len));
    const e_bytes: usize = @intCast(@as(u64, @bitCast(e_info)) & 0xFFFF_FFFF);
    es.envp_cnt = 0;
    var has_home = false;
    var has_tmpdir = false;
    var has_pwd = false;
    var has_path = false;
    var norm_buf: [8192]u8 = undefined;
    start = 0;
    for (buf[0..@min(e_bytes, buf.len)], 0..) |b, i| {
        if (b == 0) {
            if (es.envp_cnt < es.envp_off.len and i > start) {
                const raw_kv: []const u8 = buf[start..i];
                var eff_kv: []const u8 = raw_kv;
                if (std.mem.indexOfScalar(u8, raw_kv, '=')) |eq| {
                    const key = raw_kv[0..eq];
                    if (std.ascii.eqlIgnoreCase(key, "HOME")) has_home = true;
                    if (std.ascii.eqlIgnoreCase(key, "TMPDIR")) has_tmpdir = true;
                    if (std.ascii.eqlIgnoreCase(key, "PATH")) has_path = true;
                    if (std.ascii.eqlIgnoreCase(key, "PWD")) {
                        has_pwd = true;
                        if (translate_env and 4 + proc_cwd.len <= norm_buf.len) {
                            @memcpy(norm_buf[0..4], "PWD=");
                            @memcpy(norm_buf[4 .. 4 + proc_cwd.len], proc_cwd);
                            eff_kv = norm_buf[0 .. 4 + proc_cwd.len];
                        }
                    } else if (translate_env) {
                        eff_kv = paths.normalizeEnvEntry(host_sep, host_list_sep, raw_kv, &norm_buf) orelse raw_kv;
                    }
                }
                const off = stageAppend(es, eff_kv) orelse return false;
                es.envp_off[es.envp_cnt] = off;
                es.envp_len[es.envp_cnt] = @intCast(eff_kv.len);
                es.envp_cnt += 1;
            }
            start = i + 1;
        }
    }

    if (translate_env) {
        if (!has_pwd and es.envp_cnt < es.envp_off.len and 4 + proc_cwd.len <= norm_buf.len) {
            @memcpy(norm_buf[0..4], "PWD=");
            @memcpy(norm_buf[4 .. 4 + proc_cwd.len], proc_cwd);
            if (stageAppend(es, norm_buf[0 .. 4 + proc_cwd.len])) |off| {
                es.envp_off[es.envp_cnt] = off;
                es.envp_len[es.envp_cnt] = @intCast(4 + proc_cwd.len);
                es.envp_cnt += 1;
            }
        }
        if (!has_home and es.envp_cnt < es.envp_off.len) {
            const raw_home = env.AbiPlatformInfo.cstr(&host_platform.user_home_dir);
            if (raw_home.len > 0) {
                @memcpy(norm_buf[0..5], "HOME=");
                if (paths.fromHostPath(host_sep, raw_home, norm_buf[5..])) |nh| {
                    if (stageAppend(es, norm_buf[0 .. 5 + nh.len])) |off| {
                        es.envp_off[es.envp_cnt] = off;
                        es.envp_len[es.envp_cnt] = @intCast(5 + nh.len);
                        es.envp_cnt += 1;
                    }
                }
            }
        }
        if (!has_tmpdir and es.envp_cnt < es.envp_off.len) {
            const raw_tmp = env.AbiPlatformInfo.cstr(&host_platform.temp_dir);
            @memcpy(norm_buf[0..7], "TMPDIR=");
            const nt = if (raw_tmp.len > 0)
                (paths.fromHostPath(host_sep, raw_tmp, norm_buf[7..]) orelse "/tmp")
            else
                "/tmp";
            if (nt.ptr != norm_buf[7..].ptr) {
                @memcpy(norm_buf[7 .. 7 + nt.len], nt);
            }
            if (stageAppend(es, norm_buf[0 .. 7 + nt.len])) |off| {
                es.envp_off[es.envp_cnt] = off;
                es.envp_len[es.envp_cnt] = @intCast(7 + nt.len);
                es.envp_cnt += 1;
            }
        }
        if (!has_path and es.envp_cnt < es.envp_off.len) {
            const def_path = "PATH=/usr/local/bin:/usr/bin:/bin";
            if (stageAppend(es, def_path)) |off| {
                es.envp_off[es.envp_cnt] = off;
                es.envp_len[es.envp_cnt] = @intCast(def_path.len);
                es.envp_cnt += 1;
            }
        }
    }
    return true;
}

fn commitExec(t: *Thread, es: *ExecState) bool {
    const proc = &processes[t.proc_idx];
    const stack_buf_frames = es; // use staging frames for argv/envp strings
    _ = stack_buf_frames;

    // Materialize argv/envp slices into a temporary frame-backed buffer? No, we can read them into io_buf or pass directly!
    // Use t.path_buf1/2? We have up to 256 args; allocate a temporary staging slice array on stack using t.io_buf!
    var arg_slices: [MAX_EXEC_ARGS][]const u8 = undefined;
    var env_slices: [256][]const u8 = undefined;
    var str_pool_off: usize = 0;
    for (0..es.argv_cnt) |i| {
        const len = es.argv_len[i];
        if (str_pool_off + len > t.io_buf.len) return false;
        arg_slices[i] = stageRead(es, es.argv_off[i], len, t.io_buf[str_pool_off .. str_pool_off + len]);
        str_pool_off += len;
    }
    for (0..es.envp_cnt) |i| {
        const len = es.envp_len[i];
        if (str_pool_off + len > t.io_buf.len) return false;
        env_slices[i] = stageRead(es, es.envp_off[i], len, t.io_buf[str_pool_off .. str_pool_off + len]);
        str_pool_off += len;
    }

    elf_mod.setupInitialStack(
        &es.new_as,
        &phys,
        &t.regs,
        arg_slices[0..es.argv_cnt],
        env_slices[0..es.envp_cnt],
        hwcap,
        es.phdr_va,
        es.e_phentsize,
        es.e_phnum,
        es.at_base,
        es.e_entry,
        es.start_pc,
    ) catch return false;

    es.new_as.brk_start = es.max_va;
    es.new_as.brk = es.max_va;

    // Commit point (infallible)
    if (!es.is_boot) {
        proc.as.destroy(&phys);
        for (&threads) |*cand| {
            if (cand != t and cand.state != .free and cand.proc_idx == t.proc_idx) {
                cancelThread(cand);
            }
        }
        for (0..MAX_FDS) |fd| {
            if (proc.fds[fd].open_file_idx != NO_FD and proc.fds[fd].cloexec) {
                closeFd(proc, fd);
            }
        }
        for (&proc.sigactions) |*sa| {
            if (sa.handler != signals.SIG_IGN) sa.* = .{};
        }
    }
    proc.as = es.new_as;
    @memcpy(&proc_vmas[t.proc_idx], es.new_as.vmas);
    proc.as.vmas = &proc_vmas[t.proc_idx];
    es.new_as.vmas = &.{};
    es.new_as = .{};

    @memcpy(proc.exe_path[0..es.exe_path_len], es.exe_path[0..es.exe_path_len]);
    proc.exe_path_len = es.exe_path_len;

    kw.kw_set_pgd(phys.cpu, proc.as.pgd);
    kw.kw_flush_tlb_all(phys.cpu);
    wakeVforkParent(proc);

    const was_boot = es.is_boot;
    freeExecStage(es);
    if (was_boot) boot_phase = .running;
    t.state = .ready;
    return true;
}

fn startNextExecSeg(t: *Thread, es: *ExecState) void {
    while (es.ph_idx < es.phnum) {
        const ph = &es.phdrs[es.ph_idx];
        if (ph.p_type == 6) { // PT_PHDR
            if (!es.is_interp) es.phdr_va = es.pie_base + ph.p_vaddr;
            es.ph_idx += 1;
            continue;
        }
        if (ph.p_type == 3 and !es.is_interp and ph.p_filesz > 0 and ph.p_filesz <= es.interp_path.len) { // PT_INTERP
            es.interp_off = ph.p_offset;
            es.interp_len = ph.p_filesz;
            es.ph_idx += 1;
            continue;
        }
        if (ph.p_type != 1 or ph.p_memsz == 0) { // !PT_LOAD
            es.ph_idx += 1;
            continue;
        }
        const vaddr = es.pie_base + ph.p_vaddr;
        if (!es.is_interp and es.phdr_va == 0 and ph.p_offset <= es.e_phoff and es.e_phoff < ph.p_offset + ph.p_filesz) {
            es.phdr_va = vaddr + (es.e_phoff - ph.p_offset);
        }
        const prot = elf_mod.protFromFlags(ph.p_flags);
        const seg_start = vaddr & ~@as(u64, mmu_mod.PAGE - 1);
        const seg_end = (vaddr + ph.p_memsz + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
        if (!es.new_as.reserve(&phys, seg_start, seg_end, prot)) {
            const was_boot = es.is_boot;
            freeExecStage(es);
            if (was_boot) {
                _ = finishProcess(126);
            } else {
                t.regs.x[0] = @bitCast(-ENOMEM);
                t.state = .ready;
            }
            return;
        }
        if (!es.is_interp and seg_end > es.max_va) es.max_va = seg_end;
        if (ph.p_filesz > 0) {
            es.seg_off = 0;
            const chunk: usize = @intCast(@min(ph.p_filesz, IO_CHUNK_SIZE));
            t.ov = .{ .base = .{ .flags = env.READ_FLAG_POSITIONAL }, .offset = ph.p_offset };
            env.read(&t.ov.base, es.handle, &t.io_buf, @intCast(chunk));
            t.state = .wait_ov;
            t.wait_kind = .exec_seg;
            return;
        }
        es.ph_idx += 1;
    }

    // All segments of current ELF mapped
    if (!es.is_interp and es.interp_len > 0 and es.interp_path_len == 0) {
        t.ov = .{ .base = .{ .flags = env.READ_FLAG_POSITIONAL }, .offset = es.interp_off };
        env.read(&t.ov.base, es.handle, &t.io_buf, @intCast(es.interp_len));
        t.state = .wait_ov;
        t.wait_kind = .exec_interp_path;
        return;
    }

    env.handle_close(es.handle);
    es.handle = 0;

    if (!es.is_interp and es.interp_path_len > 0) {
        es.is_interp = true;
        t.ov.base.reset();
        hostPathOpen(t, es.interp_path[0..es.interp_path_len], env.O_RDONLY);
        t.state = .wait_ov;
        t.wait_kind = .exec_open;
        return;
    }

    if (!commitExec(t, es)) {
        const was_boot = es.is_boot;
        freeExecStage(es);
        if (was_boot) {
            _ = finishProcess(126);
        } else {
            t.regs.x[0] = @bitCast(-ENOMEM);
            t.state = .ready;
        }
    }
}

fn wakePipeWaiters(pidx: usize) void {
    for (&threads) |*t| {
        if (t.state == .wait_pipe and (t.pipe_idx == pidx or t.pipe_idx == std.math.maxInt(usize))) {
            t.state = .ready;
        }
        if (t.state == .wait_epoll) {
            t.state = .ready;
        }
    }
}

fn wakeFutexWaiters(proc_idx: usize, va: u64, pa: ?u64, private: bool, max_wake: u32) u32 {
    var woken: u32 = 0;
    for (&threads) |*t| {
        if (woken >= max_wake) break;
        if (t.state != .wait_futex) continue;
        const match = if (!private and pa != null and !t.futex_private and t.futex_pa != 0)
            t.futex_pa == pa.?
        else
            (t.proc_idx == proc_idx and t.futex_va == va);
        if (match) {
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

fn deliverGroupSignal(pgid: i32, sig: u32) void {
    if (sig == 0 or sig > 64) return;
    const bit = @as(u64, 1) << @intCast(sig - 1);
    for (&processes, 0..) |*p, p_idx| {
        if (p.state != .alive or p.pgid != pgid) continue;
        for (&threads) |*cand| {
            if (cand.state != .free and cand.state != .exited and cand.state != .canceling and cand.proc_idx == p_idx) {
                cand.pending_sigs |= bit;
                if (cand.state == .wait_futex or cand.state == .wait_epoll or cand.state == .wait_child) {
                    if (cand.timer_armed) {
                        env.cancel(&cand.ov_timer);
                        cand.timer_armed = false;
                    }
                    cand.regs.x[0] = @bitCast(-EINTR);
                    cand.state = .ready;
                }
                break;
            }
        }
    }
}

fn pollHostSignals() void {
    if (!sigs_armed) {
        sigs_armed = true;
        ov_sigint.reset();
        env.signal_wait(&ov_sigint, 2);
        ov_sigwinch.reset();
        env.signal_wait(&ov_sigwinch, 28);
        return;
    }
    if (ov_sigint.isComplete()) {
        if (ov_sigint.err == 0) deliverGroupSignal(tty_fg_pgid, 2);
        ov_sigint.reset();
        env.signal_wait(&ov_sigint, 2);
    }
    if (ov_sigwinch.isComplete()) {
        if (ov_sigwinch.err == 0) deliverGroupSignal(tty_fg_pgid, 28);
        ov_sigwinch.reset();
        env.signal_wait(&ov_sigwinch, 28);
    }
}

fn resolveDirPath(proc: *const Process, dirfd_raw: u64, rel: []const u8, out: []u8) ?[]const u8 {
    if (rel.len > 0 and rel[0] == '/') {
        return paths.normalizePath("", rel, out);
    }
    const dirfd: i32 = @bitCast(@as(u32, @truncate(dirfd_raw)));
    if (dirfd == AT_FDCWD) {
        return paths.normalizePath(proc.cwd[0..proc.cwd_len], rel, out);
    }
    if (dirfd < 0 or dirfd >= MAX_FDS) return null;
    const slot = proc.fds[@intCast(dirfd)];
    if (slot.open_file_idx == NO_FD) return null;
    const df = &open_files[slot.open_file_idx];
    if (df.kind == .none or df.path_len == 0) {
        return paths.normalizePath(proc.cwd[0..proc.cwd_len], rel, out);
    }
    return paths.normalizePath(df.path[0..df.path_len], rel, out);
}

fn hostPathOpen(t: *Thread, guest_path: []const u8, flags: u32) void {
    const hp = paths.toHostPath(host_platform.path_separator, guest_path, t.io_buf[4096..6144]) orelse guest_path;
    env.path_open(&t.ov.base, hp.ptr, @intCast(hp.len), flags);
}

fn hostPathStat(t: *Thread, guest_path: []const u8, flags: u32) void {
    const hp = paths.toHostPath(host_platform.path_separator, guest_path, t.io_buf[4096..6144]) orelse guest_path;
    env.path_stat(&t.ov.base, hp.ptr, @intCast(hp.len), flags, @ptrCast(&t.stat_out), @sizeOf(env.AbiStat));
}

fn hostPathMkdir(t: *Thread, guest_path: []const u8, mode: u32) void {
    const hp = paths.toHostPath(host_platform.path_separator, guest_path, t.io_buf[4096..6144]) orelse guest_path;
    env.path_mkdir(&t.ov.base, hp.ptr, @intCast(hp.len), mode);
}

fn hostPathRemove(t: *Thread, guest_path: []const u8, flags: u32) void {
    const hp = paths.toHostPath(host_platform.path_separator, guest_path, t.io_buf[4096..6144]) orelse guest_path;
    env.path_remove(&t.ov.base, hp.ptr, @intCast(hp.len), flags);
}

fn hostPathRename(t: *Thread, old_guest: []const u8, new_guest: []const u8) void {
    const old_h = paths.toHostPath(host_platform.path_separator, old_guest, t.io_buf[4096..6144]) orelse old_guest;
    const new_h = paths.toHostPath(host_platform.path_separator, new_guest, t.io_buf[6144..8192]) orelse new_guest;
    env.path_rename(&t.ov.base, old_h.ptr, @intCast(old_h.len), new_h.ptr, @intCast(new_h.len));
}

fn hostPathLink(t: *Thread, src_guest: []const u8, dst_guest: []const u8, flags: u32) void {
    const src_h = paths.toHostPath(host_platform.path_separator, src_guest, t.io_buf[4096..6144]) orelse src_guest;
    const dst_h = paths.toHostPath(host_platform.path_separator, dst_guest, t.io_buf[6144..8192]) orelse dst_guest;
    env.path_link(&t.ov.base, src_h.ptr, @intCast(src_h.len), dst_h.ptr, @intCast(dst_h.len), flags);
}

fn hostPathSymlink(t: *Thread, target_guest: []const u8, link_guest: []const u8, kind: u32) void {
    const target_h = paths.toHostPath(host_platform.path_separator, target_guest, t.io_buf[4096..6144]) orelse target_guest;
    const link_h = paths.toHostPath(host_platform.path_separator, link_guest, t.io_buf[6144..8192]) orelse link_guest;
    env.path_symlink(&t.ov.base, target_h.ptr, @intCast(target_h.len), link_h.ptr, @intCast(link_h.len), kind);
}

fn hostPathChmod(t: *Thread, guest_path: []const u8, mode: u32) void {
    const hp = paths.toHostPath(host_platform.path_separator, guest_path, t.io_buf[4096..6144]) orelse guest_path;
    env.path_chmod(&t.ov.base, hp.ptr, @intCast(hp.len), mode);
}

fn hostPathReadlink(t: *Thread, guest_path: []const u8) void {
    const hp = paths.toHostPath(host_platform.path_separator, guest_path, t.io_buf[4096..6144]) orelse guest_path;
    env.path_readlink(&t.ov.base, hp.ptr, @intCast(hp.len), &t.path_buf2, @intCast(t.pending_len));
}

fn writeLinuxStat(as: *AddressSpace, va: u64, st: *const env.AbiStat) bool {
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
    return as.copyToUser(&phys, va, &buf);
}

fn writeLinuxStatx(as: *AddressSpace, va: u64, st: *const env.AbiStat) bool {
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
    return as.copyToUser(&phys, va, &buf);
}

fn armReadAhead(of_idx: u16) void {
    const f = &open_files[of_idx];
    if (f.kind != .socket_tcp and !(f.kind == .host and f.is_stdio and f.host_handle == 0)) return;
    if (f.kind == .socket_tcp and f.net_state != 2) return;
    if (f.host_handle == std.math.maxInt(u64)) return;

    if (f.ra_idx == NO_FD) {
        for (&read_aheads, 0..) |*ra, idx| {
            if (!ra.used and !ra.canceling) {
                ra.* = .{ .used = true };
                f.ra_idx = @intCast(idx);
                break;
            }
        }
        if (f.ra_idx == NO_FD) return;
    }
    const ra = &read_aheads[f.ra_idx];
    if (!ra.in_flight and ra.pos >= ra.len and !ra.eof and ra.err == 0) {
        ra.pos = 0;
        ra.len = 0;
        ra.ov.reset();
        ra.in_flight = true;
        env.read(&ra.ov, f.host_handle, &ra.buf, @intCast(ra.buf.len));
    }
}

fn drainReadAhead(f: *OpenFile, dst: []u8) ?usize {
    if (f.ra_idx == NO_FD) return null;
    const ra = &read_aheads[f.ra_idx];
    if (ra.pos < ra.len) {
        const avail = ra.len - ra.pos;
        const n = @min(dst.len, avail);
        @memcpy(dst[0..n], ra.buf[ra.pos .. ra.pos + n]);
        ra.pos += n;
        if (ra.pos >= ra.len) {
            ra.pos = 0;
            ra.len = 0;
        }
        return n;
    }
    if (ra.eof) return 0;
    return null;
}

fn pollNetAndReadAheads() void {
    for (&read_aheads) |*ra| {
        if (ra.canceling) {
            if (ra.ov.isComplete()) ra.* = .{};
            continue;
        }
        if (ra.used and ra.in_flight and ra.ov.isComplete()) {
            ra.in_flight = false;
            if (ra.ov.err != 0) {
                ra.err = ra.ov.err;
            } else {
                const n: usize = @intCast(ra.ov.result_ext);
                ra.pos = 0;
                ra.len = n;
                if (n == 0) ra.eof = true;
            }
            wakePipeWaiters(0);
        }
    }
    for (&open_files) |*f| {
        if (f.refcount > 0 and f.kind == .socket_tcp and f.net_state == 1 and f.net_ov.isComplete()) {
            if (f.net_ov.err != 0) {
                f.net_err = @intCast(env.wasiToLinuxErrno(f.net_ov.err));
                f.net_state = 0;
            } else {
                f.host_handle = f.net_ov.result_ext;
                f.net_state = 2;
                f.net_err = 0;
            }
            wakePipeWaiters(0);
        }
    }
}

fn parseDnsQname(pkt: []const u8, out: []u8) ?struct { name: []const u8, qtype: u16, qend: usize } {
    if (pkt.len < 13) return null;
    var pos: usize = 12;
    var out_len: usize = 0;
    while (pos < pkt.len) {
        const lab_len = pkt[pos];
        pos += 1;
        if (lab_len == 0) break;
        if ((lab_len & 0xc0) != 0 or pos + lab_len > pkt.len) return null;
        if (out_len > 0) {
            if (out_len >= out.len) return null;
            out[out_len] = '.';
            out_len += 1;
        }
        if (out_len + lab_len > out.len) return null;
        @memcpy(out[out_len .. out_len + lab_len], pkt[pos .. pos + lab_len]);
        out_len += lab_len;
        pos += lab_len;
    }
    if (pos + 4 > pkt.len) return null;
    const qtype = std.mem.readInt(u16, pkt[pos..][0..2], .big);
    return .{ .name = out[0..out_len], .qtype = qtype, .qend = pos + 4 };
}

fn buildDnsResponse(query: []const u8, qend: usize, qtype: u16, lookup_payload: []const u8, out: []u8) usize {
    if (qend > out.len or lookup_payload.len < 8) return 0;
    @memcpy(out[0..qend], query[0..qend]);
    out[2] = 0x81; // QR=1, RD=1
    out[3] = 0x80; // RA=1, RCODE=0
    std.mem.writeInt(u16, out[4..6], 1, .big); // qdcount = 1
    std.mem.writeInt(u16, out[8..10], 0, .big); // nscount = 0
    std.mem.writeInt(u16, out[10..12], 0, .big); // arcount = 0

    const count = std.mem.readInt(u32, lookup_payload[4..8], .little);
    if (count == 0 or lookup_payload.len < 8 + count) {
        std.mem.writeInt(u16, out[6..8], 0, .big);
        return qend;
    }
    const afs = lookup_payload[8 .. 8 + count];
    var addr_off: usize = 8 + count;
    var w: usize = qend;
    var ancount: u16 = 0;

    for (afs) |af| {
        const alen: usize = if (af == 4) 4 else if (af == 6) 16 else 0;
        if (alen == 0 or addr_off + alen > lookup_payload.len) break;
        const addr_bytes = lookup_payload[addr_off .. addr_off + alen];
        addr_off += alen;
        const match = (qtype == 1 and af == 4) or (qtype == 28 and af == 6) or (qtype == 255);
        if (!match) continue;
        if (w + 12 + alen > out.len) break;
        out[w] = 0xc0;
        out[w + 1] = 0x0c; // pointer to QNAME at offset 12
        std.mem.writeInt(u16, out[w + 2 ..][0..2], if (af == 4) 1 else 28, .big);
        std.mem.writeInt(u16, out[w + 4 ..][0..2], 1, .big); // IN
        std.mem.writeInt(u32, out[w + 6 ..][0..4], 60, .big); // TTL 60s
        std.mem.writeInt(u16, out[w + 10 ..][0..2], @intCast(alen), .big);
        @memcpy(out[w + 12 .. w + 12 + alen], addr_bytes);
        w += 12 + alen;
        ancount += 1;
    }
    std.mem.writeInt(u16, out[6..8], ancount, .big);
    return w;
}

const SockaddrError = error{ Fault, Invalid, AfNoSupport };

fn sockaddrErrToErrno(err: SockaddrError) i64 {
    return switch (err) {
        error.Fault => EFAULT,
        error.Invalid => EINVAL,
        error.AfNoSupport => EAFNOSUPPORT,
    };
}

fn parseSockaddr(as: *AddressSpace, addr_va: u64, len_u64: u64) SockaddrError!struct { af: u16, ip4: [4]u8, port: u16 } {
    if (len_u64 < 8) return error.Invalid;
    var hdr: [4]u8 = undefined;
    if (!as.copyFromUser(&phys, &hdr, addr_va)) return error.Fault;
    const af = std.mem.readInt(u16, hdr[0..2], .little);
    const port = std.mem.readInt(u16, hdr[2..4], .big);
    if (af == 2) {
        if (len_u64 < 16) return error.Invalid;
        var sa: [16]u8 = undefined;
        if (!as.copyFromUser(&phys, &sa, addr_va)) return error.Fault;
        return .{ .af = 2, .ip4 = .{ sa[4], sa[5], sa[6], sa[7] }, .port = port };
    }
    if (af == 10) {
        if (len_u64 < 28) return error.Invalid;
        var sa6: [28]u8 = undefined;
        if (!as.copyFromUser(&phys, &sa6, addr_va)) return error.Fault;
        const ip6 = sa6[8..24];
        const all_zero = std.mem.allEqual(u8, ip6, 0);
        if (all_zero) return .{ .af = 10, .ip4 = .{ 0, 0, 0, 0 }, .port = port };
        const is_loopback = std.mem.allEqual(u8, ip6[0..15], 0) and ip6[15] == 1;
        if (is_loopback) return .{ .af = 10, .ip4 = .{ 127, 0, 0, 1 }, .port = port };
        const is_v4mapped = std.mem.allEqual(u8, ip6[0..10], 0) and ip6[10] == 0xff and ip6[11] == 0xff;
        if (is_v4mapped) return .{ .af = 10, .ip4 = .{ ip6[12], ip6[13], ip6[14], ip6[15] }, .port = port };
        return error.AfNoSupport;
    }
    return error.AfNoSupport;
}

fn writeSockaddr(as: *AddressSpace, addr_va: u64, len_va: u64, af: u16, ip4: [4]u8, port: u16) bool {
    const len_val = as.readUserU32(&phys, len_va) orelse return false;
    if (af == 10) {
        var sa6: [28]u8 = std.mem.zeroes([28]u8);
        std.mem.writeInt(u16, sa6[0..2], 10, .little);
        std.mem.writeInt(u16, sa6[2..4], port, .big);
        if (ip4[0] == 127 and ip4[1] == 0 and ip4[2] == 0 and ip4[3] == 1) {
            sa6[8 + 15] = 1;
        } else if (ip4[0] != 0 or ip4[1] != 0 or ip4[2] != 0 or ip4[3] != 0) {
            sa6[8 + 10] = 0xff;
            sa6[8 + 11] = 0xff;
            @memcpy(sa6[8 + 12 .. 8 + 16], &ip4);
        }
        const n = @min(@as(usize, len_val), 28);
        return as.copyToUser(&phys, addr_va, sa6[0..n]) and as.writeUserU32(&phys, len_va, 28);
    }
    var sa: [16]u8 = std.mem.zeroes([16]u8);
    std.mem.writeInt(u16, sa[0..2], 2, .little);
    std.mem.writeInt(u16, sa[2..4], port, .big);
    @memcpy(sa[4..8], &ip4);
    const n = @min(@as(usize, len_val), 16);
    return as.copyToUser(&phys, addr_va, sa[0..n]) and as.writeUserU32(&phys, len_va, 16);
}

fn checkOpenFileReady(of_idx: u16, want: u32) u32 {
    if (of_idx == NO_FD) return 0x08;
    const f = &open_files[of_idx];
    if (f.refcount == 0) return 0x08;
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
        .socket_pair => {
            const pr = &pipes[f.sub_idx];
            if (pr.len > 0 or f.sock_shut_rd) rev |= 1; // EPOLLIN
            if (pr.writers == 0) rev |= 0x10; // EPOLLHUP
            const pw = &pipes[f.sub_idx_w];
            if (!f.sock_shut_wr and pw.len < PIPE_CAP) rev |= 4; // EPOLLOUT
            if (pw.readers == 0) rev |= 0x08; // EPOLLERR
        },
        .eventfd => {
            const ef = &eventfds[f.sub_idx];
            if (ef.val > 0) rev |= 1;
            if (ef.val < std.math.maxInt(u64) - 1) rev |= 4;
        },
        .inotify => {
            if (inotifies[f.sub_idx].q_len > 0) rev |= 1;
        },
        .socket_tcp => {
            if (f.net_state == 1) {
                return 0; // connect still in flight
            } else if (f.net_state == 3) {
                rev |= 1; // listening
            } else if (f.net_state == 2) {
                rev |= 4; // EPOLLOUT
                if ((want & 1) != 0) armReadAhead(of_idx);
                if (f.ra_idx != NO_FD) {
                    const ra = &read_aheads[f.ra_idx];
                    if (ra.pos < ra.len or ra.eof) rev |= 1;
                    if (ra.err != 0) rev |= 0x08;
                }
            } else if (f.net_err != 0) {
                rev |= 0x18; // EPOLLERR | EPOLLHUP
            }
        },
        .socket_udp => {
            rev |= 4; // EPOLLOUT
            if (f.sub_idx < MAX_DNS_REPLIES and dns_replies[f.sub_idx].len > 0) rev |= 1;
        },
        .host => {
            if (f.is_stdio) {
                if (f.host_handle == 0) {
                    if (env.fd_isatty(0) != 0) {
                        if (f.ra_idx != NO_FD) {
                            const ra = &read_aheads[f.ra_idx];
                            if (ra.pos < ra.len) {
                                ttyProcessInput(ra.buf[ra.pos..ra.len]);
                                ra.pos = 0;
                                ra.len = 0;
                            }
                            if (ra.eof) rev |= 1;
                            if (ra.err != 0) rev |= 0x08;
                        }
                        if (tty_ready_len > 0 or tty_pending_eof) rev |= 1;
                        if ((want & 1) != 0 and tty_ready_len == 0 and !tty_pending_eof) armReadAhead(of_idx);
                    } else {
                        if ((want & 1) != 0) armReadAhead(of_idx);
                        if (f.ra_idx != NO_FD) {
                            const ra = &read_aheads[f.ra_idx];
                            if (ra.pos < ra.len or ra.eof) rev |= 1;
                            if (ra.err != 0) rev |= 0x08;
                        }
                    }
                } else {
                    rev |= 4;
                }
            } else {
                rev |= (1 | 4);
            }
        },
        .dev_null, .dev_zero, .dev_urandom, .memfd, .proc_cmdline => {
            rev |= (1 | 4);
        },
        .epoll => {},
    }
    return rev & (want | 0x18); // always include EPOLLERR|EPOLLHUP
}

fn checkFdReady(proc: *const Process, fd: i32, want: u32) u32 {
    if (fd < 0 or fd >= MAX_FDS) return 0;
    return checkOpenFileReady(proc.fds[@intCast(fd)].open_file_idx, want);
}

fn startNextWritev(t: *Thread) bool {
    const proc = &processes[t.proc_idx];
    const as = &proc.as;
    while (t.pending_iov_idx < t.pending_iov_cnt) {
        const entry_va = t.pending_iov_va + t.pending_iov_idx * 16;
        const base = as.readUserU64(&phys, entry_va) orelse {
            t.regs.x[0] = @bitCast(-EFAULT);
            t.state = .ready;
            return false;
        };
        const len_u64 = as.readUserU64(&phys, entry_va + 8) orelse {
            t.regs.x[0] = @bitCast(-EFAULT);
            t.state = .ready;
            return false;
        };
        if (t.pending_iov_off >= len_u64) {
            t.pending_iov_idx += 1;
            t.pending_iov_off = 0;
            continue;
        }
        const rem_iov = len_u64 - t.pending_iov_off;
        const cur_va = base + t.pending_iov_off;
        const chunk: usize = @intCast(@min(rem_iov, IO_CHUNK_SIZE));
        if (!as.copyFromUser(&phys, t.io_buf[0..chunk], cur_va)) {
            t.regs.x[0] = @bitCast(-EFAULT);
            t.state = .ready;
            return false;
        }
        const f = getFd(proc, t.pending_fd) orelse {
            t.regs.x[0] = @bitCast(-EBADF);
            t.state = .ready;
            return false;
        };
        if (f.kind == .pipe_write or f.kind == .socket_pair) {
            if (f.kind == .socket_pair and f.sock_shut_wr) {
                t.regs.x[0] = if (t.pending_total > 0) @intCast(t.pending_total) else @bitCast(-EPIPE);
                t.state = .ready;
                return false;
            }
            const pidx = if (f.kind == .socket_pair) f.sub_idx_w else f.sub_idx;
            const w = writePipe(pidx, t.io_buf[0..chunk], f.nonblock);
            if (w < 0) {
                if (t.pending_total > 0) {
                    t.regs.x[0] = @intCast(t.pending_total);
                } else {
                    t.regs.x[0] = @bitCast(w);
                }
                t.state = .ready;
                return false;
            }
            const uw: usize = @intCast(w);
            t.pending_total += uw;
            t.pending_iov_off += uw;
            if (t.pending_iov_off >= len_u64) {
                t.pending_iov_idx += 1;
                t.pending_iov_off = 0;
            }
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

fn wakeFlockWaiters() void {
    for (&threads) |*t| {
        if (t.state == .wait_flock) {
            t.regs.pc -= 4; // re-execute svc
            t.state = .ready;
        }
    }
}

fn lockSameTarget(fl: *const FileLock, of: *const OpenFile, of_idx: u16) bool {
    if (of.path_len > 0 and fl.path_len > 0) {
        return std.mem.eql(u8, fl.path[0..fl.path_len], of.path[0..of.path_len]);
    }
    return fl.of_idx == of_idx;
}

fn releaseLocksForOpenFile(of_idx: u16) void {
    var released = false;
    for (&flocks) |*fl| {
        if (fl.used and fl.of_idx == of_idx) {
            fl.* = .{};
            released = true;
        }
    }
    if (released) wakeFlockWaiters();
}

fn releaseLocksForPidOnPath(pid: i32, of_idx: u16) void {
    const of = &open_files[of_idx];
    var released = false;
    for (&flocks) |*fl| {
        if (fl.used and !fl.is_ofd and fl.holder_pid == pid and lockSameTarget(fl, of, of_idx)) {
            fl.* = .{};
            released = true;
        }
    }
    if (released) wakeFlockWaiters();
}

fn releaseLocksForPid(pid: i32) void {
    var released = false;
    for (&flocks) |*fl| {
        if (fl.used and !fl.is_ofd and fl.holder_pid == pid) {
            fl.* = .{};
            released = true;
        }
    }
    if (released) wakeFlockWaiters();
}

fn acquireLock(pid: i32, of_idx: u16, mode: u8, is_ofd: bool) i64 {
    const of = &open_files[of_idx];
    if (mode == 0) { // UNLOCK
        var released = false;
        for (&flocks) |*fl| {
            if (!fl.used) continue;
            const same_owner = if (is_ofd) (fl.is_ofd and fl.of_idx == of_idx) else (!fl.is_ofd and fl.holder_pid == pid);
            if (same_owner and lockSameTarget(fl, of, of_idx)) {
                fl.* = .{};
                released = true;
            }
        }
        if (released) wakeFlockWaiters();
        return 0;
    }

    // Check conflicts with other holders
    var own_slot: ?*FileLock = null;
    for (&flocks) |*fl| {
        if (!fl.used) continue;
        if (!lockSameTarget(fl, of, of_idx)) continue;
        const same_owner = if (is_ofd) (fl.is_ofd and fl.of_idx == of_idx) else (!fl.is_ofd and fl.holder_pid == pid);
        if (same_owner) {
            own_slot = fl;
            continue;
        }
        if (mode == 2 or fl.mode == 2) {
            return -EAGAIN;
        }
    }

    if (own_slot) |fl| {
        const downgraded = (fl.mode == 2 and mode == 1);
        fl.mode = mode;
        if (downgraded) wakeFlockWaiters();
        return 0;
    }

    for (&flocks) |*fl| {
        if (!fl.used) {
            fl.* = .{
                .used = true,
                .mode = mode,
                .holder_pid = pid,
                .of_idx = of_idx,
                .is_ofd = is_ofd,
                .path_len = of.path_len,
            };
            if (of.path_len > 0) @memcpy(fl.path[0..of.path_len], of.path[0..of.path_len]);
            return 0;
        }
    }
    return -ENOMEM;
}

fn memfdFree(mf: *MemFd) void {
    if (mf.dir_pa == 0) return;
    const dir: *[512]u64 = @ptrCast(@alignCast(phys.hostPtr(mf.dir_pa)));
    for (dir) |l1_pa| {
        if (l1_pa == 0) continue;
        const l1: *[512]u64 = @ptrCast(@alignCast(phys.hostPtr(l1_pa)));
        for (l1) |pa| {
            if (pa != 0) phys.decRef(pa);
        }
        phys.decRef(l1_pa);
    }
    phys.decRef(mf.dir_pa);
    mf.dir_pa = 0;
}

fn memfdGetFrame(mf: *MemFd, fidx: usize, create: bool) u64 {
    const l0_idx = fidx >> 9;
    const l1_idx = fidx & 511;
    if (l0_idx >= 512) return 0;
    if (mf.dir_pa == 0) {
        if (!create) return 0;
        mf.dir_pa = phys.allocFrame() orelse return 0;
    }
    const dir: *[512]u64 = @ptrCast(@alignCast(phys.hostPtr(mf.dir_pa)));
    if (dir[l0_idx] == 0) {
        if (!create) return 0;
        dir[l0_idx] = phys.allocFrame() orelse return 0;
    }
    const l1: *[512]u64 = @ptrCast(@alignCast(phys.hostPtr(dir[l0_idx])));
    if (l1[l1_idx] == 0 and create) {
        l1[l1_idx] = phys.allocFrame() orelse return 0;
    }
    return l1[l1_idx];
}

fn memfdTruncate(mf: *MemFd, target_sz: u64) void {
    if (target_sz < mf.size and mf.dir_pa != 0) {
        const keep_frames: usize = @intCast((target_sz + mmu_mod.PAGE - 1) / mmu_mod.PAGE);
        const dir: *[512]u64 = @ptrCast(@alignCast(phys.hostPtr(mf.dir_pa)));
        var fidx: usize = keep_frames;
        const max_f: usize = @intCast((mf.size + mmu_mod.PAGE - 1) / mmu_mod.PAGE);
        while (fidx < max_f) : (fidx += 1) {
            const l0_idx = fidx >> 9;
            const l1_idx = fidx & 511;
            if (l0_idx >= 512 or dir[l0_idx] == 0) continue;
            const l1: *[512]u64 = @ptrCast(@alignCast(phys.hostPtr(dir[l0_idx])));
            if (l1[l1_idx] != 0) {
                phys.decRef(l1[l1_idx]);
                l1[l1_idx] = 0;
            }
        }
    }
    mf.size = target_sz;
}

fn memfdRead(mf: *MemFd, off: u64, dst: []u8) usize {
    if (off >= mf.size) return 0;
    const avail: usize = @intCast(@min(@as(u64, dst.len), mf.size - off));
    var done: usize = 0;
    while (done < avail) {
        const cur = off + done;
        const fidx: usize = @intCast(cur / mmu_mod.PAGE);
        const in_f: usize = @intCast(cur % mmu_mod.PAGE);
        const n = @min(avail - done, @as(usize, @intCast(mmu_mod.PAGE)) - in_f);
        const pa = memfdGetFrame(mf, fidx, false);
        if (pa != 0) {
            const ptr = phys.hostPtr(pa);
            @memcpy(dst[done .. done + n], ptr[in_f .. in_f + n]);
        } else {
            @memset(dst[done .. done + n], 0);
        }
        done += n;
    }
    return avail;
}

fn memfdWrite(mf: *MemFd, off: u64, src: []const u8) ?usize {
    if (off + src.len > MAX_MEMFD_BYTES) return null;
    var done: usize = 0;
    while (done < src.len) {
        const cur = off + done;
        const fidx: usize = @intCast(cur / mmu_mod.PAGE);
        const in_f: usize = @intCast(cur % mmu_mod.PAGE);
        const n = @min(src.len - done, @as(usize, @intCast(mmu_mod.PAGE)) - in_f);
        const pa = memfdGetFrame(mf, fidx, true);
        if (pa == 0) return null;
        const ptr = phys.hostPtr(pa);
        @memcpy(ptr[in_f .. in_f + n], src[done .. done + n]);
        done += n;
    }
    if (off + src.len > mf.size) mf.size = off + src.len;
    return src.len;
}

fn tryOpenSynthProc(proc: *Process, path: []const u8, cloexec: bool, tmp_buf: []u8) ?i64 {
    var target_proc = proc;
    var sub_path: []const u8 = "";
    if (std.mem.startsWith(u8, path, "/proc/self/")) {
        sub_path = path["/proc/self/".len..];
    } else if (std.mem.eql(u8, path, "/proc/cpuinfo") or std.mem.eql(u8, path, "/proc/meminfo")) {
        sub_path = path["/proc/".len..];
    } else if (std.mem.startsWith(u8, path, "/proc/") and path.len > 6 and path[6] >= '0' and path[6] <= '9') {
        const slash = std.mem.indexOfScalarPos(u8, path, 6, '/') orelse return null;
        const pid_num = std.fmt.parseInt(i32, path[6..slash], 10) catch return null;
        for (&processes) |*p| {
            if (p.state == .alive and p.pid == pid_num) {
                target_proc = p;
                break;
            }
        }
        sub_path = path[slash + 1 ..];
    } else {
        return null;
    }

    var content: []const u8 = "";
    if (std.mem.eql(u8, sub_path, "stat")) {
        content = std.fmt.bufPrint(tmp_buf, "{d} (kwemu) R {d} {d} {d} 0 -1 4194304 0 0 0 0 0 0 0 0 20 0 1 0 1 {d} 0 18446744073709551615 0 0 0 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0\n", .{ target_proc.pid, target_proc.ppid, target_proc.pgid, target_proc.sid, phys.usedFrames() * 4096 }) catch "";
    } else if (std.mem.eql(u8, sub_path, "status")) {
        content = std.fmt.bufPrint(tmp_buf, "Name:\tkwemu\nState:\tR (running)\nTgid:\t{d}\nPid:\t{d}\nPPid:\t{d}\nVmRSS:\t{d} kB\nThreads:\t1\n", .{ target_proc.pid, target_proc.pid, target_proc.ppid, phys.usedFrames() * 4 }) catch "";
    } else if (std.mem.eql(u8, sub_path, "maps")) {
        var off: usize = 0;
        for (target_proc.as.vmas) |v| {
            if (!v.used) continue;
            const r: u8 = if ((v.prot & 1) != 0) 'r' else '-';
            const w: u8 = if ((v.prot & 2) != 0) 'w' else '-';
            const x: u8 = if ((v.prot & 4) != 0) 'x' else '-';
            const s: u8 = if (v.shared) 's' else 'p';
            const line = std.fmt.bufPrint(tmp_buf[off..], "{x}-{x} {c}{c}{c}{c} {x:0>8} 00:00 0\n", .{ v.start, v.end, r, w, x, s, v.file_off }) catch break;
            off += line.len;
        }
        content = tmp_buf[0..off];
    } else if (std.mem.eql(u8, sub_path, "cpuinfo")) {
        content = "processor\t: 0\nBogoMIPS\t: 100.00\nFeatures\t: fp asimd evtstrm\nCPU implementer\t: 0x41\nCPU architecture: 8\n";
    } else if (std.mem.eql(u8, sub_path, "meminfo")) {
        const total_kb = phys.mem.len / 1024;
        const free_kb = phys.freeBytes() / 1024;
        content = std.fmt.bufPrint(tmp_buf, "MemTotal:\t{d} kB\nMemFree:\t{d} kB\nMemAvailable:\t{d} kB\n", .{ total_kb, free_kb, free_kb }) catch "";
    } else {
        return null;
    }

    const m_idx: usize = blk: {
        for (&memfds, 0..) |*m, idx| {
            if (!m.used) break :blk idx;
        }
        return -EMFILE;
    };
    const fd = allocFd(proc, 3) orelse return -EMFILE;
    const of_idx = allocOpenFile() orelse return -EMFILE;
    memfds[m_idx] = .{ .used = true };
    _ = memfdWrite(&memfds[m_idx], 0, content);
    open_files[of_idx] = .{ .refcount = 1, .kind = .memfd, .sub_idx = m_idx };
    proc.fds[fd] = .{ .open_file_idx = of_idx, .cloexec = cloexec };
    return @intCast(fd);
}

fn writeStatfs(as: *AddressSpace, va: u64) bool {
    var buf: [120]u8 = std.mem.zeroes([120]u8);
    std.mem.writeInt(i64, buf[0..8], 0x01021994, .little); // f_type (TMPFS_MAGIC)
    std.mem.writeInt(i64, buf[8..16], 4096, .little); // f_bsize
    std.mem.writeInt(u64, buf[16..24], 1048576, .little); // f_blocks
    std.mem.writeInt(u64, buf[24..32], 524288, .little); // f_bfree
    std.mem.writeInt(u64, buf[32..40], 524288, .little); // f_bavail
    std.mem.writeInt(u64, buf[40..48], 1048576, .little); // f_files
    std.mem.writeInt(u64, buf[48..56], 524288, .little); // f_ffree
    std.mem.writeInt(i64, buf[64..72], 255, .little); // f_namelen
    std.mem.writeInt(i64, buf[72..80], 4096, .little); // f_frsize
    return as.copyToUser(&phys, va, &buf);
}

fn startNextPreadv(t: *Thread) bool {
    const proc = &processes[t.proc_idx];
    const as = &proc.as;
    const f = getFd(proc, t.pending_fd) orelse {
        t.regs.x[0] = @bitCast(-EBADF);
        t.state = .ready;
        return false;
    };
    while (t.pending_iov_idx < t.pending_iov_cnt) {
        const entry_va = t.pending_iov_va + t.pending_iov_idx * 16;
        const base = as.readUserU64(&phys, entry_va) orelse {
            t.regs.x[0] = @bitCast(-EFAULT);
            t.state = .ready;
            return false;
        };
        const len_u64 = as.readUserU64(&phys, entry_va + 8) orelse {
            t.regs.x[0] = @bitCast(-EFAULT);
            t.state = .ready;
            return false;
        };
        if (t.pending_iov_off >= len_u64) {
            t.pending_iov_idx += 1;
            t.pending_iov_off = 0;
            continue;
        }
        const rem_iov = len_u64 - t.pending_iov_off;
        const cur_va = base + t.pending_iov_off;
        const chunk: usize = @intCast(@min(rem_iov, IO_CHUNK_SIZE));
        t.pending_va = cur_va;
        t.pending_len = chunk;
        t.ov = .{ .base = .{ .flags = env.READ_FLAG_POSITIONAL }, .offset = t.pending_mmap_off };
        env.read(&t.ov.base, f.host_handle, &t.io_buf, @intCast(chunk));
        t.state = .wait_ov;
        t.wait_kind = .preadv;
        return true;
    }
    t.regs.x[0] = @intCast(t.pending_total);
    t.state = .ready;
    return false;
}

fn startNextPwritev(t: *Thread) bool {
    const proc = &processes[t.proc_idx];
    const as = &proc.as;
    const f = getFd(proc, t.pending_fd) orelse {
        t.regs.x[0] = @bitCast(-EBADF);
        t.state = .ready;
        return false;
    };
    while (t.pending_iov_idx < t.pending_iov_cnt) {
        const entry_va = t.pending_iov_va + t.pending_iov_idx * 16;
        const base = as.readUserU64(&phys, entry_va) orelse {
            t.regs.x[0] = @bitCast(-EFAULT);
            t.state = .ready;
            return false;
        };
        const len_u64 = as.readUserU64(&phys, entry_va + 8) orelse {
            t.regs.x[0] = @bitCast(-EFAULT);
            t.state = .ready;
            return false;
        };
        if (t.pending_iov_off >= len_u64) {
            t.pending_iov_idx += 1;
            t.pending_iov_off = 0;
            continue;
        }
        const rem_iov = len_u64 - t.pending_iov_off;
        const cur_va = base + t.pending_iov_off;
        const chunk: usize = @intCast(@min(rem_iov, IO_CHUNK_SIZE));
        if (!as.copyFromUser(&phys, t.io_buf[0..chunk], cur_va)) {
            t.regs.x[0] = @bitCast(-EFAULT);
            t.state = .ready;
            return false;
        }
        t.ov = .{ .base = .{ .flags = env.WRITE_FLAG_POSITIONAL }, .offset = t.pending_mmap_off };
        env.write(&t.ov.base, f.host_handle, &t.io_buf, @intCast(chunk));
        t.state = .wait_ov;
        t.wait_kind = .pwritev;
        return true;
    }
    t.regs.x[0] = @intCast(t.pending_total);
    t.state = .ready;
    return false;
}

fn startNextReadv(t: *Thread) bool {
    const proc = &processes[t.proc_idx];
    const as = &proc.as;
    const f = getFd(proc, t.pending_fd) orelse {
        t.regs.x[0] = @bitCast(-EBADF);
        t.state = .ready;
        return false;
    };
    while (t.pending_iov_idx < t.pending_iov_cnt) {
        const entry_va = t.pending_iov_va + t.pending_iov_idx * 16;
        const base = as.readUserU64(&phys, entry_va) orelse {
            t.regs.x[0] = @bitCast(-EFAULT);
            t.state = .ready;
            return false;
        };
        const len_u64 = as.readUserU64(&phys, entry_va + 8) orelse {
            t.regs.x[0] = @bitCast(-EFAULT);
            t.state = .ready;
            return false;
        };
        if (t.pending_iov_off >= len_u64) {
            t.pending_iov_idx += 1;
            t.pending_iov_off = 0;
            continue;
        }
        const rem_iov = len_u64 - t.pending_iov_off;
        const cur_va = base + t.pending_iov_off;
        const chunk: usize = @intCast(@min(rem_iov, IO_CHUNK_SIZE));
        switch (f.kind) {
            .memfd => {
                const got = memfdRead(&memfds[f.sub_idx], f.synthetic_off, t.io_buf[0..chunk]);
                if (got > 0 and !as.copyToUser(&phys, cur_va, t.io_buf[0..got])) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    t.state = .ready;
                    return false;
                }
                f.synthetic_off += got;
                t.pending_total += got;
                t.pending_iov_off += got;
                if (t.pending_iov_off >= len_u64) {
                    t.pending_iov_idx += 1;
                    t.pending_iov_off = 0;
                }
                if (got < chunk) break;
                continue;
            },
            .pipe_read, .socket_pair => {
                if (f.kind == .socket_pair and f.sock_shut_rd) break;
                const p = &pipes[f.sub_idx];
                if (p.len == 0) {
                    if (t.pending_total > 0 or p.writers == 0) break;
                    if (f.nonblock) {
                        t.regs.x[0] = @bitCast(-EAGAIN);
                        t.state = .ready;
                        return false;
                    }
                    t.regs.pc -= 4;
                    t.state = .wait_pipe;
                    t.pipe_idx = f.sub_idx;
                    return true;
                }
                const got = readPipe(f.sub_idx, t.io_buf[0..chunk], f.nonblock);
                if (got < 0) {
                    t.regs.x[0] = if (t.pending_total > 0) @intCast(t.pending_total) else @bitCast(got);
                    t.state = .ready;
                    return false;
                }
                const ugot: usize = @intCast(got);
                if (ugot > 0 and !as.copyToUser(&phys, cur_va, t.io_buf[0..ugot])) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    t.state = .ready;
                    return false;
                }
                t.pending_total += ugot;
                t.pending_iov_off += ugot;
                if (t.pending_iov_off >= len_u64) {
                    t.pending_iov_idx += 1;
                    t.pending_iov_off = 0;
                }
                if (ugot < chunk) break;
                continue;
            },
            .host, .socket_tcp => {
                if (drainReadAhead(f, t.io_buf[0..chunk])) |ugot| {
                    if (ugot > 0 and !as.copyToUser(&phys, cur_va, t.io_buf[0..ugot])) {
                        t.regs.x[0] = @bitCast(-EFAULT);
                        t.state = .ready;
                        return false;
                    }
                    t.pending_total += ugot;
                    t.pending_iov_off += ugot;
                    if (t.pending_iov_off >= len_u64) {
                        t.pending_iov_idx += 1;
                        t.pending_iov_off = 0;
                    }
                    if (ugot < chunk) break;
                    continue;
                }
                t.pending_va = cur_va;
                t.pending_len = chunk;
                t.ov.base.reset();
                env.read(&t.ov.base, f.host_handle, &t.io_buf, @intCast(chunk));
                t.state = .wait_ov;
                t.wait_kind = .readv;
                return true;
            },
            else => {
                t.regs.x[0] = @bitCast(-EBADF);
                t.state = .ready;
                return false;
            },
        }
    }
    t.regs.x[0] = @intCast(t.pending_total);
    t.state = .ready;
    return false;
}

fn startCopyRead(t: *Thread) bool {
    const proc = &processes[t.proc_idx];
    if (t.copy_rem == 0) {
        t.regs.x[0] = @intCast(t.copy_total);
        t.state = .ready;
        return false;
    }
    const in_f = getFd(proc, t.pending_fd) orelse {
        t.regs.x[0] = @bitCast(-EBADF);
        t.state = .ready;
        return false;
    };
    const chunk: usize = @min(t.copy_rem, IO_CHUNK_SIZE);
    if (t.copy_use_in_off) {
        t.ov = .{ .base = .{ .flags = env.READ_FLAG_POSITIONAL }, .offset = t.copy_in_off };
    } else {
        t.ov.base.reset();
    }
    env.read(&t.ov.base, in_f.host_handle, &t.io_buf, @intCast(chunk));
    t.state = .wait_ov;
    t.wait_kind = .copy_read;
    return true;
}

fn emitDirents(as: *AddressSpace, dst_va: u64, dst_max: usize, raw: []const u8) struct { in_consumed: usize, out_written: usize } {
    var in_off: usize = 0;
    var out_off: usize = 0;
    while (in_off < raw.len) {
        const entry_start = in_off;
        const kind = raw[in_off];
        in_off += 1;
        var name_end = in_off;
        while (name_end < raw.len and raw[name_end] != 0) : (name_end += 1) {}
        const name = raw[in_off..name_end];
        const next_off = @min(name_end + 1, raw.len);
        const reclen: usize = (19 + name.len + 1 + 7) & ~@as(usize, 7);
        if (out_off + reclen > dst_max) {
            in_off = entry_start;
            break;
        }
        var ent: [512]u8 = std.mem.zeroes([512]u8);
        if (reclen > ent.len) {
            in_off = next_off;
            continue;
        }
        std.mem.writeInt(u64, ent[0..8], out_off + 1, .little);
        std.mem.writeInt(i64, ent[8..16], @intCast(out_off + reclen), .little);
        std.mem.writeInt(u16, ent[16..18], @intCast(reclen), .little);
        ent[18] = switch (kind) {
            2 => 4, // DT_DIR
            3 => 10, // DT_LNK
            else => 8, // DT_REG
        };
        @memcpy(ent[19 .. 19 + name.len], name);
        _ = as.copyToUser(&phys, dst_va + out_off, ent[0..reclen]);
        out_off += reclen;
        in_off = next_off;
    }
    return .{ .in_consumed = in_off, .out_written = out_off };
}

fn stepVmaSync(t: *Thread) bool {
    const proc = &processes[t.proc_idx];
    const as = &proc.as;
    const sync_end = t.pending_iov_va;
    const of = &open_files[t.pending_fd];
    while (t.pending_va < sync_end) {
        if (as.resolvePa(&phys, t.pending_va) == null) {
            t.pending_va += mmu_mod.PAGE;
            t.pending_mmap_off += mmu_mod.PAGE;
            continue;
        }
        var chunk: usize = 0;
        const start_va = t.pending_va;
        const start_off = t.pending_mmap_off;
        while (t.pending_va < sync_end and chunk + @as(usize, @intCast(mmu_mod.PAGE)) <= IO_CHUNK_SIZE) {
            const pa = as.resolvePa(&phys, t.pending_va) orelse break;
            const p = phys.hostPtr(pa);
            @memcpy(t.io_buf[chunk .. chunk + @as(usize, @intCast(mmu_mod.PAGE))], p[0..@intCast(mmu_mod.PAGE)]);
            chunk += @intCast(mmu_mod.PAGE);
            t.pending_va += mmu_mod.PAGE;
            t.pending_mmap_off += mmu_mod.PAGE;
        }
        if (chunk == 0) {
            t.pending_va = start_va + mmu_mod.PAGE;
            t.pending_mmap_off = start_off + mmu_mod.PAGE;
            continue;
        }
        if (of.kind == .host and of.host_handle != std.math.maxInt(u64)) {
            t.ov = .{ .base = .{ .flags = env.WRITE_FLAG_POSITIONAL }, .offset = start_off };
            env.write(&t.ov.base, of.host_handle, &t.io_buf, @intCast(chunk));
            t.state = .wait_ov;
            t.wait_kind = .vma_sync;
            return true;
        } else if (of.kind == .memfd) {
            _ = memfdWrite(&memfds[of.sub_idx], start_off, t.io_buf[0..chunk]);
        }
    }
    if (t.pending_statx) {
        as.unmap(&phys, t.pending_mmap_va, t.pending_mmap_prot);
    }
    t.regs.x[0] = 0;
    t.state = .ready;
    return false;
}

fn startVmaSync(t: *Thread, orig_start: u64, orig_end: u64, do_unmap: bool) bool {
    const proc = &processes[t.proc_idx];
    for (proc.as.vmas) |*v| {
        if (!v.used or !v.shared or (v.prot & 2) == 0 or v.open_file_idx == mmu_mod.NO_FILE) continue;
        if (v.start >= orig_end or v.end <= orig_start) continue;
        const s = @max(v.start, orig_start);
        const e = @min(v.end, orig_end);
        if (e <= s) continue;
        t.pending_fd = v.open_file_idx;
        t.pending_va = s;
        t.pending_iov_va = e;
        t.pending_mmap_off = v.file_off + (s - v.start);
        t.pending_mmap_va = orig_start;
        t.pending_mmap_prot = orig_end;
        t.pending_statx = do_unmap;
        return stepVmaSync(t);
    }
    if (do_unmap) {
        proc.as.unmap(&phys, orig_start, orig_end);
    }
    t.regs.x[0] = 0;
    return false;
}

/// Returns true if the thread is now parked (not `.ready`).
fn handleSyscall(t: *Thread) bool {
    const proc = &processes[t.proc_idx];
    const as = &proc.as;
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
                _ = as.writeUserU32(&phys, t.clear_child_tid, 0);
                _ = wakeFutexWaiters(t.proc_idx, t.clear_child_tid, null, true, 1);
                t.clear_child_tid = 0;
            }
            t.state = .free;
            var any_alive = false;
            for (&threads) |*other| {
                if (other.state != .free and other.state != .exited and other.state != .canceling and other.proc_idx == t.proc_idx) {
                    any_alive = true;
                    break;
                }
            }
            if (!any_alive) {
                const code: i32 = @intCast(@as(i64, @bitCast(a0)) & 0xff);
                terminateProcess(t.proc_idx, (code & 0xff) << 8);
            }
            return true;
        },
        SYS_exit_group => {
            const code: i32 = @intCast(@as(i64, @bitCast(a0)) & 0xff);
            terminateProcess(t.proc_idx, (code & 0xff) << 8);
            return true;
        },
        SYS_waitid => {
            const options: u32 = @truncate(a3);
            if (tryReapWaitid(proc, a0, a1, a2, options)) |res| {
                t.regs.x[0] = @bitCast(res);
                return false;
            }
            if ((options & 1) != 0) { // WNOHANG
                t.regs.x[0] = 0;
                return false;
            }
            t.wait_pid = switch (a0) {
                0 => -1,
                1 => @intCast(@as(i64, @bitCast(a1))),
                2 => -@as(i64, @intCast(@as(i64, @bitCast(a1)))),
                else => -1,
            };
            t.pending_va = a2;
            t.wait_idtype = a0;
            t.wait_options = options;
            t.wait_rusage_va = 0;
            t.pending_statx = true; // reuse flag to distinguish waitid vs wait4
            t.state = .wait_child;
            return true;
        },
        SYS_wait4 => {
            const pid_signed: i64 = @bitCast(a0);
            const options: u32 = @truncate(a2);
            if (tryReapWait4(proc, pid_signed, a1, a3)) |res| {
                t.regs.x[0] = @bitCast(res);
                return false;
            }
            if ((options & 1) != 0) { // WNOHANG
                t.regs.x[0] = 0;
                return false;
            }
            t.wait_pid = pid_signed;
            t.pending_va = a1;
            t.wait_options = options;
            t.wait_rusage_va = a3;
            t.pending_statx = false;
            t.state = .wait_child;
            return true;
        },
        SYS_write => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            const n: usize = @intCast(@min(a2, IO_CHUNK_SIZE));
            if (n == 0) {
                t.regs.x[0] = 0;
                return false;
            }
            if (!as.copyFromUser(&phys, t.io_buf[0..n], a1)) {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            switch (f.kind) {
                .dev_null, .dev_zero, .dev_urandom => {
                    t.regs.x[0] = @intCast(n);
                    return false;
                },
                .pipe_write, .socket_pair => {
                    if (f.kind == .socket_pair and f.sock_shut_wr) {
                        t.regs.x[0] = @bitCast(-EPIPE);
                        return false;
                    }
                    const pidx = if (f.kind == .socket_pair) f.sub_idx_w else f.sub_idx;
                    const p = &pipes[pidx];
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
                        t.pipe_idx = pidx;
                        return true;
                    }
                    t.regs.x[0] = @bitCast(writePipe(pidx, t.io_buf[0..n], f.nonblock));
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
                .memfd => {
                    const mf = &memfds[f.sub_idx];
                    const w = memfdWrite(mf, f.synthetic_off, t.io_buf[0..n]) orelse {
                        t.regs.x[0] = @bitCast(-ENOMEM);
                        return false;
                    };
                    f.synthetic_off += w;
                    t.regs.x[0] = @intCast(w);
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
            if (getFd(proc, a0) == null) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            t.pending_fd = @intCast(a0);
            t.pending_iov_va = a1;
            t.pending_iov_cnt = @intCast(@min(a2, 1024));
            t.pending_iov_idx = 0;
            t.pending_iov_off = 0;
            t.pending_total = 0;
            return startNextWritev(t);
        },
        SYS_read => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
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
                    t.regs.x[0] = if (as.copyToUser(&phys, a1, t.io_buf[0..n])) @intCast(n) else @bitCast(-EFAULT);
                    return false;
                },
                .dev_urandom => {
                    env.get_random(&t.io_buf, @intCast(n));
                    t.regs.x[0] = if (as.copyToUser(&phys, a1, t.io_buf[0..n])) @intCast(n) else @bitCast(-EFAULT);
                    return false;
                },
                .pipe_read, .socket_pair => {
                    if (f.kind == .socket_pair and f.sock_shut_rd) {
                        t.regs.x[0] = 0;
                        return false;
                    }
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
                    if (got > 0 and !as.copyToUser(&phys, a1, t.io_buf[0..@intCast(got)])) {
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
                    t.regs.x[0] = if (as.writeUserU64(&phys, a1, out_v)) 8 else @bitCast(-EFAULT);
                    return false;
                },
                .inotify => {
                    const ino = &inotifies[f.sub_idx];
                    if (ino.q_len == 0) {
                        if (f.nonblock) {
                            t.regs.x[0] = @bitCast(-EAGAIN);
                            return false;
                        }
                        t.regs.pc -= 4;
                        t.state = .wait_inotify;
                        t.epoll_idx = f.sub_idx;
                        return true;
                    }
                    var take: usize = 0;
                    while (take + 16 <= ino.q_len) {
                        const name_len = std.mem.readInt(u32, ino.queue[take + 12 ..][0..4], .little);
                        const rec_len = 16 + name_len;
                        if (take + rec_len > ino.q_len) break;
                        if (take + rec_len > n) break;
                        take += rec_len;
                    }
                    if (take == 0) {
                        t.regs.x[0] = @bitCast(-EINVAL);
                        return false;
                    }
                    if (!as.copyToUser(&phys, a1, ino.queue[0..take])) {
                        t.regs.x[0] = @bitCast(-EFAULT);
                        return false;
                    }
                    const rem = ino.q_len - take;
                    if (rem > 0) std.mem.copyForwards(u8, ino.queue[0..rem], ino.queue[take..ino.q_len]);
                    ino.q_len = rem;
                    t.regs.x[0] = @intCast(take);
                    return false;
                },
                .memfd => {
                    const mf = &memfds[f.sub_idx];
                    const got = memfdRead(mf, f.synthetic_off, t.io_buf[0..n]);
                    if (got > 0 and !as.copyToUser(&phys, a1, t.io_buf[0..got])) {
                        t.regs.x[0] = @bitCast(-EFAULT);
                    } else {
                        f.synthetic_off += got;
                        t.regs.x[0] = @intCast(got);
                    }
                    return false;
                },
                .proc_cmdline => {
                    const total = proc.exe_path_len + 1;
                    if (f.synthetic_off >= total) {
                        t.regs.x[0] = 0;
                        return false;
                    }
                    const rem = total - f.synthetic_off;
                    const want = @min(n, rem);
                    for (0..want) |i| {
                        const idx = f.synthetic_off + i;
                        t.io_buf[i] = if (idx < proc.exe_path_len) proc.exe_path[idx] else 0;
                    }
                    if (!as.copyToUser(&phys, a1, t.io_buf[0..want])) {
                        t.regs.x[0] = @bitCast(-EFAULT);
                    } else {
                        f.synthetic_off += want;
                        t.regs.x[0] = @intCast(want);
                    }
                    return false;
                },
                .host, .socket_tcp => {
                    if (f.kind == .host and f.is_stdio and f.host_handle == 0 and env.fd_isatty(0) != 0) {
                        if (drainReadAhead(f, t.io_buf[0..n])) |ra_got| {
                            if (ra_got > 0) ttyProcessInput(t.io_buf[0..ra_got]);
                        }
                        if (ttyDrainReady(t.io_buf[0..n])) |got| {
                            if (got > 0 and !as.copyToUser(&phys, a1, t.io_buf[0..got])) {
                                t.regs.x[0] = @bitCast(-EFAULT);
                            } else {
                                t.regs.x[0] = @intCast(got);
                            }
                            return false;
                        }
                    } else if (drainReadAhead(f, t.io_buf[0..n])) |got| {
                        if (got > 0 and !as.copyToUser(&phys, a1, t.io_buf[0..got])) {
                            t.regs.x[0] = @bitCast(-EFAULT);
                        } else {
                            t.regs.x[0] = @intCast(got);
                        }
                        return false;
                    }
                    t.pending_fd = @intCast(a0);
                    t.pending_va = a1;
                    t.pending_len = n;
                    t.ov.base.reset();
                    env.read(&t.ov.base, f.host_handle, &t.io_buf, @intCast(n));
                    t.state = .wait_ov;
                    t.wait_kind = .read;
                    return true;
                },
                .socket_udp => {
                    if (f.sub_idx < MAX_DNS_REPLIES and dns_replies[f.sub_idx].len > 0) {
                        const dr = &dns_replies[f.sub_idx];
                        const got = @min(n, dr.len);
                        if (!as.copyToUser(&phys, a1, dr.buf[0..got])) {
                            t.regs.x[0] = @bitCast(-EFAULT);
                        } else {
                            dr.len = 0;
                            t.regs.x[0] = @intCast(got);
                        }
                        return false;
                    }
                    t.regs.x[0] = @bitCast(-EAGAIN);
                    return false;
                },
                else => {
                    t.regs.x[0] = @bitCast(-EBADF);
                    return false;
                },
            }
        },
        SYS_readv => {
            if (getFd(proc, a0) == null) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            t.pending_fd = @intCast(a0);
            t.pending_iov_va = a1;
            t.pending_iov_cnt = @intCast(@min(a2, 1024));
            t.pending_iov_idx = 0;
            t.pending_iov_off = 0;
            t.pending_total = 0;
            return startNextReadv(t);
        },
        SYS_pread64 => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            const n: usize = @intCast(@min(a2, IO_CHUNK_SIZE));
            if (f.kind == .memfd) {
                if (n == 0) {
                    t.regs.x[0] = 0;
                    return false;
                }
                const got = memfdRead(&memfds[f.sub_idx], a3, t.io_buf[0..n]);
                t.regs.x[0] = if (got == 0 or as.copyToUser(&phys, a1, t.io_buf[0..got])) @intCast(got) else @bitCast(-EFAULT);
                return false;
            }
            if (f.kind != .host) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            if (n == 0) {
                t.regs.x[0] = 0;
                return false;
            }
            t.pending_va = a1;
            t.pending_len = n;
            t.ov = .{ .base = .{ .flags = env.READ_FLAG_POSITIONAL }, .offset = a3 };
            env.read(&t.ov.base, f.host_handle, &t.io_buf, @intCast(n));
            t.state = .wait_ov;
            t.wait_kind = .read;
            return true;
        },
        SYS_pwrite64 => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            const n: usize = @intCast(@min(a2, IO_CHUNK_SIZE));
            if (n == 0) {
                t.regs.x[0] = 0;
                return false;
            }
            if (!as.copyFromUser(&phys, t.io_buf[0..n], a1)) {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            if (f.kind == .memfd) {
                const w = memfdWrite(&memfds[f.sub_idx], a3, t.io_buf[0..n]) orelse {
                    t.regs.x[0] = @bitCast(-ENOMEM);
                    return false;
                };
                t.regs.x[0] = @intCast(w);
                return false;
            }
            if (f.kind != .host) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            t.ov = .{ .base = .{ .flags = env.WRITE_FLAG_POSITIONAL }, .offset = a3 };
            env.write(&t.ov.base, f.host_handle, &t.io_buf, @intCast(n));
            t.state = .wait_ov;
            t.wait_kind = .write;
            return true;
        },
        SYS_preadv => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind != .host) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            t.pending_fd = @intCast(a0);
            t.pending_iov_va = a1;
            t.pending_iov_cnt = @intCast(@min(a2, 1024));
            t.pending_iov_idx = 0;
            t.pending_iov_off = 0;
            t.pending_total = 0;
            t.pending_mmap_off = a3;
            return startNextPreadv(t);
        },
        SYS_pwritev => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind != .host) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            t.pending_fd = @intCast(a0);
            t.pending_iov_va = a1;
            t.pending_iov_cnt = @intCast(@min(a2, 1024));
            t.pending_iov_idx = 0;
            t.pending_iov_off = 0;
            t.pending_total = 0;
            t.pending_mmap_off = a3;
            return startNextPwritev(t);
        },
        SYS_sendfile, SYS_copy_file_range => {
            const in_fd_arg = a1;
            const out_fd_arg = a0;
            const in_off_va = if (nr == SYS_sendfile) a2 else a1;
            const out_off_va = if (nr == SYS_sendfile) 0 else a3;
            const count_arg = if (nr == SYS_sendfile) a3 else a4;
            const real_in_fd = if (nr == SYS_sendfile) in_fd_arg else a0;
            const real_out_fd = if (nr == SYS_sendfile) out_fd_arg else a2;

            const in_f = getFd(proc, real_in_fd) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            const out_f = getFd(proc, real_out_fd) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (in_f.kind != .host or out_f.kind != .host) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            t.pending_fd = @intCast(real_in_fd);
            t.copy_out_fd = @intCast(real_out_fd);
            t.copy_in_off_va = in_off_va;
            t.copy_out_off_va = out_off_va;
            t.copy_use_in_off = (in_off_va != 0);
            t.copy_use_out_off = (out_off_va != 0);
            if (t.copy_use_in_off) {
                t.copy_in_off = as.readUserU64(&phys, in_off_va) orelse {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                };
            }
            if (t.copy_use_out_off) {
                t.copy_out_off = as.readUserU64(&phys, out_off_va) orelse {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                };
            }
            t.copy_rem = @intCast(@min(count_arg, 64 << 20));
            t.copy_total = 0;
            return startCopyRead(t);
        },
        SYS_openat => {
            const raw = as.readUserCStr(&phys, a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const path = resolveDirPath(proc, a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            const flags: u32 = @truncate(a2);
            const cloexec = (flags & 0o2000000) != 0;
            const nonblock = (flags & 0o4000) != 0;
            if (std.mem.eql(u8, path, "/dev/null") or std.mem.eql(u8, path, "/dev/zero") or std.mem.eql(u8, path, "/dev/urandom") or std.mem.eql(u8, path, "/proc/self/cmdline")) {
                const fd = allocFd(proc, 3) orelse {
                    t.regs.x[0] = @bitCast(-EMFILE);
                    return false;
                };
                const of_idx = allocOpenFile() orelse {
                    t.regs.x[0] = @bitCast(-EMFILE);
                    return false;
                };
                const kind: FdKind = if (std.mem.eql(u8, path, "/dev/zero")) .dev_zero else if (std.mem.eql(u8, path, "/dev/urandom")) .dev_urandom else if (std.mem.eql(u8, path, "/proc/self/cmdline")) .proc_cmdline else .dev_null;
                open_files[of_idx] = .{ .refcount = 1, .kind = kind, .nonblock = nonblock };
                proc.fds[fd] = .{ .open_file_idx = of_idx, .cloexec = cloexec };
                t.regs.x[0] = @intCast(fd);
                return false;
            }
            if (tryOpenSynthProc(proc, path, cloexec, &t.io_buf)) |sfd| {
                t.regs.x[0] = @bitCast(sfd);
                return false;
            }
            t.pending_open_cloexec = cloexec;
            t.pending_open_nonblock = nonblock;
            t.pending_open_path_len = @min(path.len, 512);
            t.ov.base.reset();
            hostPathOpen(t, path, flags & 0x7ff);
            t.state = .wait_ov;
            t.wait_kind = .openat;
            return true;
        },
        SYS_close => {
            if (getFd(proc, a0) == null) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            closeFd(proc, @intCast(a0));
            t.regs.x[0] = 0;
            return false;
        },
        SYS_pipe2 => {
            const p_idx: usize = blk: {
                for (&pipes, 0..) |*p, idx| {
                    if (!p.used) break :blk idx;
                }
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const rfd = allocFd(proc, 3) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const r_of = allocOpenFile() orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            open_files[r_of] = .{ .refcount = 1, .kind = .pipe_read, .sub_idx = p_idx, .nonblock = (a1 & 0o4000) != 0 };
            proc.fds[rfd] = .{ .open_file_idx = r_of, .cloexec = (a1 & 0o2000000) != 0 };

            const wfd = allocFd(proc, 3) orelse {
                closeFd(proc, rfd);
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const w_of = allocOpenFile() orelse {
                closeFd(proc, rfd);
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            open_files[w_of] = .{ .refcount = 1, .kind = .pipe_write, .sub_idx = p_idx, .nonblock = (a1 & 0o4000) != 0 };
            proc.fds[wfd] = .{ .open_file_idx = w_of, .cloexec = (a1 & 0o2000000) != 0 };

            pipes[p_idx] = .{ .used = true, .readers = 1, .writers = 1 };
            if (!as.writeUserU32(&phys, a0, @intCast(rfd)) or !as.writeUserU32(&phys, a0 + 4, @intCast(wfd))) {
                closeFd(proc, rfd);
                closeFd(proc, wfd);
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_eventfd2 => {
            const e_idx: usize = blk: {
                for (&eventfds, 0..) |*e, idx| {
                    if (!e.used) break :blk idx;
                }
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const fd = allocFd(proc, 3) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const of_idx = allocOpenFile() orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            eventfds[e_idx] = .{ .used = true, .val = a0, .semaphore = (a1 & 1) != 0 };
            open_files[of_idx] = .{ .refcount = 1, .kind = .eventfd, .sub_idx = e_idx, .nonblock = (a1 & 0o4000) != 0 };
            proc.fds[fd] = .{ .open_file_idx = of_idx, .cloexec = (a1 & 0o2000000) != 0 };
            t.regs.x[0] = @intCast(fd);
            return false;
        },
        SYS_inotify_init1 => {
            const ino_idx: usize = blk: {
                for (&inotifies, 0..) |*ino, idx| {
                    if (!ino.used) break :blk idx;
                }
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const fd = allocFd(proc, 3) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const of_idx = allocOpenFile() orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            inotifies[ino_idx] = .{ .used = true, .next_wd = 1 };
            open_files[of_idx] = .{ .refcount = 1, .kind = .inotify, .sub_idx = ino_idx, .nonblock = (a0 & 0o4000) != 0 };
            proc.fds[fd] = .{ .open_file_idx = of_idx, .cloexec = (a0 & 0o2000000) != 0 };
            t.regs.x[0] = @intCast(fd);
            return false;
        },
        SYS_inotify_add_watch => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind != .inotify) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const raw_path = as.readUserCStr(&phys, a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const resolved = resolveDirPath(proc, @bitCast(AT_FDCWD), raw_path, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-ENOENT);
                return false;
            };
            t.epoll_idx = f.sub_idx;
            t.pending_flags = @truncate(a2);
            t.pending_len = resolved.len;
            t.pending_statx = true; // true = first attempt with O_DIRECTORY
            t.ov.base.reset();
            hostPathOpen(t, resolved, env.O_RDONLY | env.O_DIRECTORY);
            t.state = .wait_ov;
            t.wait_kind = .inotify_open;
            return true;
        },
        SYS_inotify_rm_watch => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind != .inotify) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const wd: i32 = @intCast(@as(i64, @bitCast(a1)));
            const ino = &inotifies[f.sub_idx];
            for (&ino.watches) |*w| {
                if (w.used and w.wd == wd) {
                    if (w.in_flight) {
                        w.canceling = true;
                        env.cancel(&w.ov);
                    } else {
                        if (w.host_handle != 0) env.handle_close(w.host_handle);
                        w.* = .{};
                    }
                    t.regs.x[0] = 0;
                    return false;
                }
            }
            t.regs.x[0] = @bitCast(-EINVAL);
            return false;
        },
        SYS_epoll_create1 => {
            const ep_idx: usize = blk: {
                for (&epolls, 0..) |*e, idx| {
                    if (!e.used) break :blk idx;
                }
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const fd = allocFd(proc, 3) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const of_idx = allocOpenFile() orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            epolls[ep_idx] = .{ .used = true };
            open_files[of_idx] = .{ .refcount = 1, .kind = .epoll, .sub_idx = ep_idx };
            proc.fds[fd] = .{ .open_file_idx = of_idx, .cloexec = (a0 & 0o2000000) != 0 };
            t.regs.x[0] = @intCast(fd);
            return false;
        },
        SYS_epoll_ctl => {
            const ep_f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (ep_f.kind != .epoll) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const ep = &epolls[ep_f.sub_idx];
            const op = a1;
            const target_fd: i32 = @intCast(@as(i64, @bitCast(a2)));
            if (op == 2) { // EPOLL_CTL_DEL
                for (&ep.items) |*it| {
                    if (it.used and it.fd == target_fd) it.* = .{};
                }
                t.regs.x[0] = 0;
                return false;
            }
            const target_slot = getFdSlot(proc, a2) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            const ev_events = as.readUserU32(&phys, a3) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const ev_data = as.readUserU64(&phys, a3 + 8) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            for (&ep.items) |*it| {
                if (it.used and it.fd == target_fd) {
                    if (op == 1) {
                        t.regs.x[0] = @bitCast(-EEXIST);
                        return false;
                    }
                    it.open_file_idx = target_slot.open_file_idx;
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
                    it.* = .{ .used = true, .fd = target_fd, .open_file_idx = target_slot.open_file_idx, .events = ev_events, .data = ev_data };
                    t.regs.x[0] = 0;
                    return false;
                }
            }
            t.regs.x[0] = @bitCast(-ENOMEM);
            return false;
        },
        SYS_epoll_pwait => {
            const ep_f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (ep_f.kind != .epoll) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const ep_idx = ep_f.sub_idx;
            const maxev: usize = @intCast(@min(a2, 64));
            var count: usize = 0;
            for (epolls[ep_idx].items) |it| {
                if (!it.used or count >= maxev) continue;
                const rev = checkOpenFileReady(it.open_file_idx, it.events);
                if (rev != 0) {
                    _ = as.writeUserU32(&phys, a1 + count * 16, rev);
                    _ = as.writeUserU64(&phys, a1 + count * 16 + 8, it.data);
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
                const fd: i32 = @bitCast(as.readUserU32(&phys, pfd_va) orelse break);
                const events: u16 = @truncate(as.readUserU32(&phys, pfd_va + 4) orelse break);
                const rev: u16 = @truncate(checkFdReady(proc, fd, events));
                _ = as.writeUserU32(&phys, pfd_va + 4, (@as(u32, rev) << 16) | events);
                if (rev != 0) ready += 1;
            }
            if (ready == 0 and nfds > 0) {
                var should_block = true;
                if (a2 != 0) {
                    const sec = as.readUserU64(&phys, a2) orelse 0;
                    const nsec = as.readUserU64(&phys, a2 + 8) orelse 0;
                    if (sec == 0 and nsec == 0) should_block = false;
                }
                if (should_block) {
                    t.regs.pc -= 4;
                    t.state = .wait_pipe;
                    t.pipe_idx = std.math.maxInt(usize);
                    return true;
                }
            }
            t.regs.x[0] = @intCast(ready);
            return false;
        },
        SYS_pselect6 => {
            const nfds: usize = @intCast(@min(a0, MAX_FDS));
            const word_cnt = (nfds + 63) / 64;
            var total_ready: usize = 0;
            var r_out: [4]u64 = .{ 0, 0, 0, 0 };
            var w_out: [4]u64 = .{ 0, 0, 0, 0 };
            var e_out: [4]u64 = .{ 0, 0, 0, 0 };
            for (0..word_cnt) |wi| {
                const r_mask = if (a1 != 0) (as.readUserU64(&phys, a1 + wi * 8) orelse 0) else 0;
                const w_mask = if (a2 != 0) (as.readUserU64(&phys, a2 + wi * 8) orelse 0) else 0;
                const e_mask = if (a3 != 0) (as.readUserU64(&phys, a3 + wi * 8) orelse 0) else 0;
                var bit_i: usize = 0;
                while (bit_i < 64) : (bit_i += 1) {
                    const fd = wi * 64 + bit_i;
                    if (fd >= nfds) break;
                    const bit = @as(u64, 1) << @intCast(bit_i);
                    var want: u32 = 0;
                    if ((r_mask & bit) != 0) want |= 1;
                    if ((w_mask & bit) != 0) want |= 4;
                    if ((e_mask & bit) != 0) want |= 0x18;
                    if (want == 0) continue;
                    const rev = checkFdReady(proc, @intCast(fd), want);
                    if ((r_mask & bit) != 0 and (rev & 1) != 0) {
                        r_out[wi] |= bit;
                        total_ready += 1;
                    }
                    if ((w_mask & bit) != 0 and (rev & 4) != 0) {
                        w_out[wi] |= bit;
                        total_ready += 1;
                    }
                    if ((e_mask & bit) != 0 and (rev & 0x18) != 0) {
                        e_out[wi] |= bit;
                        total_ready += 1;
                    }
                }
            }
            if (total_ready == 0 and nfds > 0) {
                var should_block = true;
                if (a4 != 0) {
                    const sec = as.readUserU64(&phys, a4) orelse 0;
                    const usec = as.readUserU64(&phys, a4 + 8) orelse 0;
                    if (sec == 0 and usec == 0) should_block = false;
                }
                if (should_block) {
                    t.regs.pc -= 4;
                    t.state = .wait_pipe;
                    t.pipe_idx = std.math.maxInt(usize);
                    return true;
                }
            }
            for (0..word_cnt) |wi| {
                if (a1 != 0) _ = as.writeUserU64(&phys, a1 + wi * 8, r_out[wi]);
                if (a2 != 0) _ = as.writeUserU64(&phys, a2 + wi * 8, w_out[wi]);
                if (a3 != 0) _ = as.writeUserU64(&phys, a3 + wi * 8, e_out[wi]);
            }
            t.regs.x[0] = @intCast(total_ready);
            return false;
        },
        SYS_getdents64 => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind != .host) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const max_bytes: usize = @intCast(@min(a2, IO_CHUNK_SIZE));
            if (f.dir_idx != NO_FD) {
                const db = &dir_bufs[f.dir_idx];
                if (db.pos < db.len) {
                    const res = emitDirents(as, a1, max_bytes, db.buf[db.pos..db.len]);
                    db.pos += res.in_consumed;
                    if (db.pos >= db.len) {
                        db.* = .{};
                        f.dir_idx = NO_FD;
                    }
                    t.regs.x[0] = @intCast(res.out_written);
                    return false;
                }
                db.* = .{};
                f.dir_idx = NO_FD;
            }
            t.pending_fd = @intCast(a0);
            t.pending_va = a1;
            t.pending_len = max_bytes;
            t.ov.base.reset();
            env.dir_read(&t.ov.base, f.host_handle, &t.io_buf, DIR_BUF_CAP);
            t.state = .wait_ov;
            t.wait_kind = .getdents;
            return true;
        },
        SYS_lseek => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind == .memfd or f.kind == .proc_cmdline) {
                const sz: i64 = if (f.kind == .memfd) @intCast(memfds[f.sub_idx].size) else @intCast(proc.exe_path_len + 1);
                const off: i64 = @bitCast(a1);
                const base_off: i64 = switch (a2) {
                    0 => 0, // SEEK_SET
                    1 => @intCast(f.synthetic_off), // SEEK_CUR
                    2 => sz, // SEEK_END
                    else => {
                        t.regs.x[0] = @bitCast(-EINVAL);
                        return false;
                    },
                };
                const new_off = base_off + off;
                if (new_off < 0) {
                    t.regs.x[0] = @bitCast(-EINVAL);
                    return false;
                }
                f.synthetic_off = @intCast(new_off);
                t.regs.x[0] = @intCast(new_off);
                return false;
            }
            if (f.kind != .host) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            t.ov.base.reset();
            env.seek(&t.ov.base, f.host_handle, @bitCast(a1), @truncate(a2));
            t.state = .wait_ov;
            t.wait_kind = .lseek;
            return true;
        },
        SYS_ftruncate => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind == .memfd) {
                const new_sz: i64 = @bitCast(a1);
                if (new_sz < 0 or @as(u64, @intCast(new_sz)) > MAX_MEMFD_BYTES) {
                    t.regs.x[0] = @bitCast(-EINVAL);
                    return false;
                }
                memfdTruncate(&memfds[f.sub_idx], @intCast(new_sz));
                t.regs.x[0] = 0;
                return false;
            }
            if (f.kind != .host) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            t.ov.base.reset();
            env.handle_truncate(&t.ov.base, f.host_handle, @bitCast(a1));
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_fallocate => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (a1 != 0) {
                t.regs.x[0] = @bitCast(-EOPNOTSUPP);
                return false;
            }
            const off_i: i64 = @bitCast(a2);
            const len_i: i64 = @bitCast(a3);
            if (off_i < 0 or len_i <= 0) {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            }
            const end_sz: u64 = @intCast(off_i + len_i);
            if (f.kind == .memfd) {
                if (end_sz > MAX_MEMFD_BYTES) {
                    t.regs.x[0] = @bitCast(-ENOMEM);
                    return false;
                }
                if (end_sz > memfds[f.sub_idx].size) memfds[f.sub_idx].size = end_sz;
                t.regs.x[0] = 0;
                return false;
            }
            if (f.kind != .host) {
                t.regs.x[0] = @bitCast(-EOPNOTSUPP);
                return false;
            }
            t.ov.base.reset();
            env.handle_truncate(&t.ov.base, f.host_handle, @intCast(end_sz));
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_fstat => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind == .memfd) {
                const st: env.AbiStat = .{ .kind = env.STAT_KIND_FILE, .mode = 0o600, .size = memfds[f.sub_idx].size, .blksize = 4096 };
                t.regs.x[0] = if (writeLinuxStat(as, a1, &st)) 0 else @bitCast(-EFAULT);
                return false;
            }
            if (f.kind != .host or f.is_stdio or f.path_len == 0) {
                const st: env.AbiStat = .{ .kind = env.STAT_KIND_CHAR, .mode = 0o620, .blksize = 4096 };
                t.regs.x[0] = if (writeLinuxStat(as, a1, &st)) 0 else @bitCast(-EFAULT);
                return false;
            }
            t.pending_va = a1;
            t.pending_statx = false;
            t.ov.base.reset();
            hostPathStat(t, f.path[0..f.path_len], 0);
            t.state = .wait_ov;
            t.wait_kind = .stat;
            return true;
        },
        SYS_newfstatat => {
            const raw = as.readUserCStr(&phys, a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            if ((a3 & AT_EMPTY_PATH) != 0 and raw.len == 0) {
                const f = getFd(proc, a0) orelse {
                    t.regs.x[0] = @bitCast(-EBADF);
                    return false;
                };
                if (f.kind != .host or f.is_stdio or f.path_len == 0) {
                    const st: env.AbiStat = .{ .kind = env.STAT_KIND_CHAR, .mode = 0o620, .blksize = 4096 };
                    t.regs.x[0] = if (writeLinuxStat(as, a2, &st)) 0 else @bitCast(-EFAULT);
                    return false;
                }
                t.pending_va = a2;
                t.pending_statx = false;
                t.ov.base.reset();
                hostPathStat(t, f.path[0..f.path_len], 0);
                t.state = .wait_ov;
                t.wait_kind = .stat;
                return true;
            }
            const path = resolveDirPath(proc, a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.pending_va = a2;
            t.pending_statx = false;
            const nofollow: u32 = if ((a3 & AT_SYMLINK_NOFOLLOW) != 0) env.STAT_FLAG_NOFOLLOW else 0;
            t.ov.base.reset();
            hostPathStat(t, path, nofollow);
            t.state = .wait_ov;
            t.wait_kind = .stat;
            return true;
        },
        SYS_statx => {
            const raw = as.readUserCStr(&phys, a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            if ((a2 & AT_EMPTY_PATH) != 0 and raw.len == 0) {
                const f = getFd(proc, a0) orelse {
                    t.regs.x[0] = @bitCast(-EBADF);
                    return false;
                };
                if (f.kind != .host or f.is_stdio or f.path_len == 0) {
                    const st: env.AbiStat = .{ .kind = env.STAT_KIND_CHAR, .mode = 0o620, .blksize = 4096 };
                    t.regs.x[0] = if (writeLinuxStatx(as, a4, &st)) 0 else @bitCast(-EFAULT);
                    return false;
                }
                t.pending_va = a4;
                t.pending_statx = true;
                t.ov.base.reset();
                hostPathStat(t, f.path[0..f.path_len], 0);
                t.state = .wait_ov;
                t.wait_kind = .stat;
                return true;
            }
            const path = resolveDirPath(proc, a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.pending_va = a4;
            t.pending_statx = true;
            const nofollow: u32 = if ((a2 & AT_SYMLINK_NOFOLLOW) != 0) env.STAT_FLAG_NOFOLLOW else 0;
            t.ov.base.reset();
            hostPathStat(t, path, nofollow);
            t.state = .wait_ov;
            t.wait_kind = .stat;
            return true;
        },
        SYS_getcwd => {
            if (proc.cwd_len + 1 > a1) {
                t.regs.x[0] = @bitCast(-ERANGE);
                return false;
            }
            if (!as.copyToUser(&phys, a0, proc.cwd[0..proc.cwd_len]) or !as.copyToUser(&phys, a0 + proc.cwd_len, "\x00")) {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            t.regs.x[0] = a0;
            return false;
        },
        SYS_chdir => {
            const raw = as.readUserCStr(&phys, a0, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const path = resolveDirPath(proc, @bitCast(AT_FDCWD), raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            if (path.len > proc.cwd.len) {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            }
            t.pending_open_path_len = path.len;
            t.ov.base.reset();
            hostPathStat(t, path, 0);
            t.state = .wait_ov;
            t.wait_kind = .chdir_stat;
            return true;
        },
        SYS_fchdir => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind != .host or f.path_len == 0 or f.path_len > proc.cwd.len) {
                t.regs.x[0] = @bitCast(-ENOTDIR);
                return false;
            }
            @memcpy(t.path_buf1[0..f.path_len], f.path[0..f.path_len]);
            t.pending_open_path_len = f.path_len;
            t.ov.base.reset();
            hostPathStat(t, t.path_buf1[0..f.path_len], 0);
            t.state = .wait_ov;
            t.wait_kind = .chdir_stat;
            return true;
        },
        SYS_statfs => {
            _ = as.readUserCStr(&phys, a0, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            t.regs.x[0] = if (writeStatfs(as, a1)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_fstatfs => {
            if (getFd(proc, a0) == null) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            t.regs.x[0] = if (writeStatfs(as, a1)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_umask => {
            const prev = proc.umask;
            proc.umask = @truncate(a0 & 0o777);
            t.regs.x[0] = prev;
            return false;
        },
        SYS_memfd_create => {
            const m_idx: usize = blk: {
                for (&memfds, 0..) |*m, idx| {
                    if (!m.used) break :blk idx;
                }
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const fd = allocFd(proc, 3) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const of_idx = allocOpenFile() orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            memfds[m_idx] = .{ .used = true };
            open_files[of_idx] = .{ .refcount = 1, .kind = .memfd, .sub_idx = m_idx };
            proc.fds[fd] = .{ .open_file_idx = of_idx, .cloexec = (a1 & 1) != 0 }; // MFD_CLOEXEC
            t.regs.x[0] = @intCast(fd);
            return false;
        },
        SYS_flock => {
            const slot = getFdSlot(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            const op = a1;
            const nonblock = (op & 4) != 0; // LOCK_NB
            const base_op = op & ~@as(u64, 4);
            const mode: u8 = switch (base_op) {
                1 => 1, // LOCK_SH
                2 => 2, // LOCK_EX
                8 => 0, // LOCK_UN
                else => {
                    t.regs.x[0] = @bitCast(-EINVAL);
                    return false;
                },
            };
            const res = acquireLock(proc.pid, slot.open_file_idx, mode, false);
            if (res == -EAGAIN and !nonblock) {
                t.state = .wait_flock;
                return true;
            }
            t.regs.x[0] = @bitCast(res);
            return false;
        },
        SYS_mkdirat => {
            const raw = as.readUserCStr(&phys, a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const path = resolveDirPath(proc, a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.ov.base.reset();
            hostPathMkdir(t, path, @truncate(a2 & ~@as(u64, proc.umask)));
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_unlinkat => {
            const raw = as.readUserCStr(&phys, a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const path = resolveDirPath(proc, a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.ov.base.reset();
            hostPathRemove(t, path, @truncate(a2));
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_renameat, SYS_renameat2 => {
            const old_raw = as.readUserCStr(&phys, a1, t.io_buf[0..1024]) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const old_p = resolveDirPath(proc, a0, old_raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            const new_raw = as.readUserCStr(&phys, a3, t.io_buf[1024..2048]) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const new_p = resolveDirPath(proc, a2, new_raw, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.ov.base.reset();
            hostPathRename(t, old_p, new_p);
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_linkat => {
            const src_raw = as.readUserCStr(&phys, a1, t.io_buf[0..1024]) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const src = resolveDirPath(proc, a0, src_raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            const dst_raw = as.readUserCStr(&phys, a3, t.io_buf[1024..2048]) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const dst = resolveDirPath(proc, a2, dst_raw, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.ov.base.reset();
            hostPathLink(t, src, dst, @truncate(a4));
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_symlinkat => {
            const target = as.readUserCStr(&phys, a0, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const link_raw = as.readUserCStr(&phys, a2, t.io_buf[0..1024]) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const link_p = resolveDirPath(proc, a1, link_raw, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.ov.base.reset();
            hostPathSymlink(t, target, link_p, 0);
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_fchmodat => {
            const raw = as.readUserCStr(&phys, a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const path = resolveDirPath(proc, a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.ov.base.reset();
            hostPathChmod(t, path, @truncate(a2));
            t.state = .wait_ov;
            t.wait_kind = .simple_errno;
            return true;
        },
        SYS_fchmod => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind == .host and f.path_len > 0) {
                t.ov.base.reset();
                hostPathChmod(t, f.path[0..f.path_len], @truncate(a1));
                t.state = .wait_ov;
                t.wait_kind = .simple_errno;
                return true;
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_fchownat, SYS_utimensat, SYS_fsync, SYS_fdatasync => {
            t.regs.x[0] = 0;
            return false;
        },
        SYS_readlinkat => {
            const raw = as.readUserCStr(&phys, a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            if (std.mem.eql(u8, raw, "/proc/self/exe") and proc.exe_path_len > 0) {
                const exe_path = proc.exe_path[0..proc.exe_path_len];
                const n = @min(exe_path.len, @as(usize, @intCast(a3)));
                t.regs.x[0] = if (as.copyToUser(&phys, a2, exe_path[0..n])) @intCast(n) else @bitCast(-EFAULT);
                return false;
            }
            if (std.mem.startsWith(u8, raw, "/proc/self/fd/")) {
                const fd_num = std.fmt.parseInt(u64, raw["/proc/self/fd/".len..], 10) catch {
                    t.regs.x[0] = @bitCast(-ENOENT);
                    return false;
                };
                const f = getFd(proc, fd_num) orelse {
                    t.regs.x[0] = @bitCast(-ENOENT);
                    return false;
                };
                const p = if (f.path_len > 0) f.path[0..f.path_len] else "/dev/null";
                const n = @min(p.len, @as(usize, @intCast(a3)));
                t.regs.x[0] = if (as.copyToUser(&phys, a2, p[0..n])) @intCast(n) else @bitCast(-EFAULT);
                return false;
            }
            const path = resolveDirPath(proc, a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.pending_va = a2;
            t.pending_len = @intCast(@min(a3, t.path_buf2.len));
            t.ov.base.reset();
            hostPathReadlink(t, path);
            t.state = .wait_ov;
            t.wait_kind = .readlink;
            return true;
        },
        SYS_faccessat, SYS_faccessat2 => {
            const raw = as.readUserCStr(&phys, a1, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const path = resolveDirPath(proc, a0, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.pending_va = 0;
            t.pending_statx = false;
            t.ov.base.reset();
            hostPathStat(t, path, 0);
            t.state = .wait_ov;
            t.wait_kind = .stat;
            return true;
        },
        SYS_dup => {
            const slot = getFdSlot(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            const nfd = allocFd(proc, 0) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            dupFdSlot(proc, slot.open_file_idx, nfd, false);
            t.regs.x[0] = @intCast(nfd);
            return false;
        },
        SYS_dup3 => {
            const slot = getFdSlot(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (a1 >= MAX_FDS) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            if (a0 == a1) {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            }
            const src_of = slot.open_file_idx;
            closeFd(proc, @intCast(a1));
            dupFdSlot(proc, src_of, @intCast(a1), (a2 & 0o2000000) != 0);
            t.regs.x[0] = a1;
            return false;
        },
        SYS_fcntl => {
            const slot = getFdSlot(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            const f = &open_files[slot.open_file_idx];
            switch (a1) {
                0, 1030 => { // F_DUPFD, F_DUPFD_CLOEXEC
                    const min_fd: usize = @intCast(@min(a2, MAX_FDS));
                    const nfd = allocFd(proc, min_fd) orelse {
                        t.regs.x[0] = @bitCast(-EMFILE);
                        return false;
                    };
                    dupFdSlot(proc, slot.open_file_idx, nfd, a1 == 1030);
                    t.regs.x[0] = @intCast(nfd);
                },
                1 => t.regs.x[0] = if (slot.cloexec) 1 else 0, // F_GETFD
                2 => {
                    slot.cloexec = (a2 & 1) != 0;
                    t.regs.x[0] = 0;
                },
                3 => t.regs.x[0] = if (f.nonblock) 0o4000 else 0, // F_GETFL
                4 => {
                    f.nonblock = (a2 & 0o4000) != 0;
                    t.regs.x[0] = 0;
                },
                5, 36 => { // F_GETLK, F_OFD_GETLK
                    // Report F_UNLCK (l_type = 2 at offset 0)
                    _ = as.writeUserU32(&phys, a2, 2);
                    t.regs.x[0] = 0;
                },
                6, 7, 37, 38 => { // F_SETLK, F_SETLKW, F_OFD_SETLK, F_OFD_SETLKW
                    const l_type: u16 = @truncate(as.readUserU32(&phys, a2) orelse {
                        t.regs.x[0] = @bitCast(-EFAULT);
                        return false;
                    });
                    const mode: u8 = switch (l_type) {
                        0 => 1, // F_RDLCK
                        1 => 2, // F_WRLCK
                        2 => 0, // F_UNLCK
                        else => {
                            t.regs.x[0] = @bitCast(-EINVAL);
                            return false;
                        },
                    };
                    const is_ofd = (a1 == 37 or a1 == 38);
                    const blocking = (a1 == 7 or a1 == 38);
                    const res = acquireLock(proc.pid, slot.open_file_idx, mode, is_ofd);
                    if (res == -EAGAIN and blocking) {
                        t.state = .wait_flock;
                        return true;
                    }
                    t.regs.x[0] = @bitCast(res);
                },
                else => t.regs.x[0] = 0,
            }
            return false;
        },
        SYS_ioctl => {
            const slot = getFdSlot(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            const f = &open_files[slot.open_file_idx];
            if (a1 == 0x5421) { // FIONBIO
                const v = as.readUserU32(&phys, a2) orelse {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                };
                f.nonblock = (v != 0);
                t.regs.x[0] = 0;
                return false;
            }
            if (a1 == 0x5451) { // FIOCLEX
                slot.cloexec = true;
                t.regs.x[0] = 0;
                return false;
            }
            if (a1 == 0x5450) { // FIONCLEX
                slot.cloexec = false;
                t.regs.x[0] = 0;
                return false;
            }
            if (a1 == 0x541b) { // FIONREAD
                const avail: u32 = if (f.kind == .pipe_read or f.kind == .socket_pair) @intCast(pipes[f.sub_idx].len) else 0;
                t.regs.x[0] = if (as.writeUserU32(&phys, a2, avail)) 0 else @bitCast(-EFAULT);
                return false;
            }
            const is_tty = f.is_stdio and env.fd_isatty(@intCast(f.host_handle)) != 0;
            if (a1 == 0x5413 and is_tty) {
                const sz = env.tty_get_size(f.host_handle);
                const rows: u16 = @intCast(sz & 0xFFFF);
                const cols: u16 = @intCast((sz >> 16) & 0xFFFF);
                var ws: [8]u8 = std.mem.zeroes([8]u8);
                std.mem.writeInt(u16, ws[0..2], if (rows > 0) rows else 24, .little);
                std.mem.writeInt(u16, ws[2..4], if (cols > 0) cols else 80, .little);
                t.regs.x[0] = if (as.copyToUser(&phys, a2, &ws)) 0 else @bitCast(-EFAULT);
                return false;
            }
            if (a1 == 0x5401 and is_tty) {
                t.regs.x[0] = if (as.copyToUser(&phys, a2, &tty_termios)) 0 else @bitCast(-EFAULT);
                return false;
            }
            if ((a1 == 0x5402 or a1 == 0x5403 or a1 == 0x5404) and is_tty) { // TCSETS, TCSETSW, TCSETSF
                if (!as.copyFromUser(&phys, &tty_termios, a2)) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                }
                const c_lflag = std.mem.readInt(u32, tty_termios[12..16], .little);
                env.tty_set_mode(f.host_handle, if ((c_lflag & 2) == 0) 1 else 0);
                t.regs.x[0] = 0;
                return false;
            }
            if (a1 == 0x540f and is_tty) { // TIOCGPGRP
                t.regs.x[0] = if (as.writeUserU32(&phys, a2, @bitCast(tty_fg_pgid))) 0 else @bitCast(-EFAULT);
                return false;
            }
            if (a1 == 0x5410 and is_tty) { // TIOCSPGRP
                const pg = as.readUserU32(&phys, a2) orelse {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                };
                tty_fg_pgid = @bitCast(pg);
                t.regs.x[0] = 0;
                return false;
            }
            t.regs.x[0] = @bitCast(-ENOTTY);
            return false;
        },
        SYS_brk => {
            if (a0 == 0 or a0 < as.brk_start) {
                t.regs.x[0] = as.brk;
                return false;
            }
            const new_brk = (a0 + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            if (new_brk > as.brk) {
                if (!as.reserve(&phys, as.brk, new_brk, 1 | 2)) {
                    t.regs.x[0] = as.brk;
                    return false;
                }
            } else if (new_brk < as.brk) {
                as.unmap(&phys, new_brk, as.brk);
            }
            as.brk = new_brk;
            t.regs.x[0] = as.brk;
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
            const addr: u64 = if (fixed and a0 != 0) blk: {
                const faddr = a0 & ~@as(u64, mmu_mod.PAGE - 1);
                as.unmap(&phys, faddr, faddr + len);
                break :blk faddr;
            } else as.findFreeVa(len, a0) orelse {
                t.regs.x[0] = @bitCast(-ENOMEM);
                return false;
            };
            const fd_signed: i64 = @bitCast(a4);
            if (!anon and fd_signed >= 0) {
                if (getFdSlot(proc, @intCast(fd_signed))) |slot| {
                    const f = &open_files[slot.open_file_idx];
                    if (f.kind == .memfd) {
                        if (!as.reserve(&phys, addr, addr + len, a2 | 2)) {
                            t.regs.x[0] = @bitCast(-ENOMEM);
                            return false;
                        }
                        const mf = &memfds[f.sub_idx];
                        var off: u64 = 0;
                        while (off < len) : (off += IO_CHUNK_SIZE) {
                            const chunk: usize = @intCast(@min(len - off, IO_CHUNK_SIZE));
                            const got = memfdRead(mf, a5 + off, t.io_buf[0..chunk]);
                            if (got == 0) break;
                            _ = as.copyToUser(&phys, addr + off, t.io_buf[0..got]);
                        }
                        as.protect(&phys, addr, addr + len, a2);
                        t.regs.x[0] = addr;
                        return false;
                    }
                    if (f.kind == .host) {
                        if (!as.addVma(addr, addr + len, a2, (a3 & 1) != 0, slot.open_file_idx, a5)) {
                            t.regs.x[0] = @bitCast(-ENOMEM);
                            return false;
                        }
                        t.regs.x[0] = addr;
                        return false;
                    }
                }
            }
            if (!as.reserve(&phys, addr, addr + len, a2)) {
                t.regs.x[0] = @bitCast(-ENOMEM);
                return false;
            }
            t.regs.x[0] = addr;
            return false;
        },
        SYS_munmap => {
            const start = a0 & ~@as(u64, mmu_mod.PAGE - 1);
            const end = (a0 + a1 + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            return startVmaSync(t, start, end, true);
        },
        SYS_mremap => {
            const old_len = (a1 + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            const new_len = (a2 + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            if (new_len <= old_len) {
                if (new_len < old_len) as.unmap(&phys, a0 + new_len, a0 + old_len);
                t.regs.x[0] = a0;
                return false;
            }
            if ((a3 & 1) == 0) { // !MREMAP_MAYMOVE
                t.regs.x[0] = @bitCast(-ENOMEM);
                return false;
            }
            const new_addr = as.findFreeVa(new_len, 0) orelse {
                t.regs.x[0] = @bitCast(-ENOMEM);
                return false;
            };
            if (!as.reserve(&phys, new_addr, new_addr + new_len, 1 | 2)) {
                t.regs.x[0] = @bitCast(-ENOMEM);
                return false;
            }
            var off: u64 = 0;
            while (off < old_len) : (off += IO_CHUNK_SIZE) {
                const c: usize = @intCast(@min(IO_CHUNK_SIZE, old_len - off));
                if (as.copyFromUser(&phys, t.io_buf[0..c], a0 + off)) {
                    _ = as.copyToUser(&phys, new_addr + off, t.io_buf[0..c]);
                }
            }
            as.unmap(&phys, a0, a0 + old_len);
            t.regs.x[0] = new_addr;
            return false;
        },
        SYS_mprotect => {
            const start = a0 & ~@as(u64, mmu_mod.PAGE - 1);
            const end = (a0 + a1 + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            as.protect(&phys, start, end, a2);
            t.regs.x[0] = 0;
            return false;
        },
        SYS_madvise => {
            if (a2 == 4) { // MADV_DONTNEED
                const start = a0 & ~@as(u64, mmu_mod.PAGE - 1);
                const end = (a0 + a1 + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
                if (end > start) as.dontneed(&phys, start, end);
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_msync => {
            const start = a0 & ~@as(u64, mmu_mod.PAGE - 1);
            const end = (a0 + a1 + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            return startVmaSync(t, start, end, false);
        },
        SYS_mincore => {
            t.regs.x[0] = 0;
            return false;
        },
        SYS_clone => {
            return doClone(t, a0, a1, a2, a3, a4, @truncate(a0 & 0xff));
        },
        SYS_clone3 => {
            if (a1 < 64) {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            }
            var cargs: [88]u8 = undefined;
            const copy_len = @min(@as(usize, @intCast(a1)), cargs.len);
            if (!as.copyFromUser(&phys, cargs[0..copy_len], a0)) {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            const cflags = std.mem.readInt(u64, cargs[0..8], .little);
            const child_tid_va = std.mem.readInt(u64, cargs[16..24], .little);
            const parent_tid_va = std.mem.readInt(u64, cargs[24..32], .little);
            const exit_sig = std.mem.readInt(u64, cargs[32..40], .little);
            const stack = std.mem.readInt(u64, cargs[40..48], .little);
            const stack_size = std.mem.readInt(u64, cargs[48..56], .little);
            const tls = std.mem.readInt(u64, cargs[56..64], .little);
            const newsp = if (stack != 0) stack + stack_size else 0;
            return doClone(t, cflags, newsp, parent_tid_va, tls, child_tid_va, @truncate(exit_sig & 0xff));
        },
        SYS_futex => {
            const op = a1 & 0x7f;
            const private = (a1 & 0x80) != 0;
            const val: u32 = @truncate(a2);
            const FUTEX_WAIT: u64 = 0;
            const FUTEX_WAKE: u64 = 1;
            const FUTEX_WAIT_BITSET: u64 = 9;
            const FUTEX_WAKE_BITSET: u64 = 10;

            switch (op) {
                FUTEX_WAIT, FUTEX_WAIT_BITSET => {
                    const cur = as.readUserU32(&phys, a0) orelse {
                        t.regs.x[0] = @bitCast(-EFAULT);
                        return false;
                    };
                    if (cur != val) {
                        t.regs.x[0] = @bitCast(-EAGAIN);
                        return false;
                    }
                    t.futex_va = a0;
                    t.futex_pa = if (!private) (as.resolvePa(&phys, a0) orelse 0) else 0;
                    t.futex_private = private;
                    t.timer_armed = false;
                    if (a3 != 0) {
                        const sec = as.readUserU64(&phys, a3) orelse 0;
                        const nsec = as.readUserU64(&phys, a3 + 8) orelse 0;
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
                    const pa = if (!private) as.resolvePa(&phys, a0) else null;
                    t.regs.x[0] = wakeFutexWaiters(t.proc_idx, a0, pa, private, val);
                    return false;
                },
                else => {
                    t.regs.x[0] = 0;
                    return false;
                },
            }
        },
        SYS_kill => {
            const target_pid: i64 = @bitCast(a0);
            const sig: u32 = @truncate(a1);
            if (sig > 64) {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            }
            var found = false;
            for (&processes, 0..) |*p, p_idx| {
                if (p.state != .alive) continue;
                const match = if (target_pid > 0)
                    p.pid == target_pid
                else if (target_pid == 0)
                    p.pgid == proc.pgid
                else if (target_pid == -1)
                    p_idx != 0 and p_idx != t.proc_idx
                else
                    p.pgid == -target_pid;
                if (!match) continue;
                found = true;
                if (sig != 0) {
                    for (&threads) |*cand| {
                        if (cand.state != .free and cand.state != .exited and cand.state != .canceling and cand.proc_idx == p_idx) {
                            cand.pending_sigs |= (@as(u64, 1) << @intCast(sig - 1));
                            if (cand.state == .wait_futex or cand.state == .wait_epoll or cand.state == .wait_child) {
                                if (cand.timer_armed) {
                                    env.cancel(&cand.ov_timer);
                                    cand.timer_armed = false;
                                }
                                cand.regs.x[0] = @bitCast(-EINTR);
                                cand.state = .ready;
                            }
                            break;
                        }
                    }
                }
            }
            t.regs.x[0] = if (found) 0 else @bitCast(-ESRCH);
            return false;
        },
        SYS_tkill, SYS_tgkill => {
            const target_tid: i32 = if (nr == SYS_tgkill) @intCast(@as(i64, @bitCast(a1))) else @intCast(@as(i64, @bitCast(a0)));
            const sig: u32 = if (nr == SYS_tgkill) @truncate(a2) else @truncate(a1);
            if (sig == 0) {
                t.regs.x[0] = 0;
                return false;
            }
            if (sig >= 1 and sig <= 64) {
                for (&threads) |*cand| {
                    if (cand.state != .free and cand.state != .exited and cand.state != .canceling and cand.tid == target_tid) {
                        cand.pending_sigs |= (@as(u64, 1) << @intCast(sig - 1));
                        if (cand.state == .wait_futex or cand.state == .wait_epoll or cand.state == .wait_child) {
                            if (cand.timer_armed) {
                                env.cancel(&cand.ov_timer);
                                cand.timer_armed = false;
                            }
                            cand.regs.x[0] = @bitCast(-EINTR);
                            cand.state = .ready;
                        }
                        break;
                    }
                }
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_setpgid => {
            const pid_arg: i32 = @intCast(@as(i64, @bitCast(a0)));
            const pgid_arg: i32 = @intCast(@as(i64, @bitCast(a1)));
            const target_pid = if (pid_arg == 0) proc.pid else pid_arg;
            const new_pgid = if (pgid_arg == 0) target_pid else pgid_arg;
            for (&processes) |*p| {
                if (p.state == .alive and p.pid == target_pid) {
                    p.pgid = new_pgid;
                    t.regs.x[0] = 0;
                    return false;
                }
            }
            t.regs.x[0] = @bitCast(-ESRCH);
            return false;
        },
        SYS_getpgid => {
            const pid_arg: i32 = @intCast(@as(i64, @bitCast(a0)));
            const target_pid = if (pid_arg == 0) proc.pid else pid_arg;
            for (&processes) |*p| {
                if (p.state != .free and p.pid == target_pid) {
                    t.regs.x[0] = @intCast(p.pgid);
                    return false;
                }
            }
            t.regs.x[0] = @bitCast(-ESRCH);
            return false;
        },
        SYS_getsid => {
            const pid_arg: i32 = @intCast(@as(i64, @bitCast(a0)));
            const target_pid = if (pid_arg == 0) proc.pid else pid_arg;
            for (&processes) |*p| {
                if (p.state != .free and p.pid == target_pid) {
                    t.regs.x[0] = @intCast(p.sid);
                    return false;
                }
            }
            t.regs.x[0] = @bitCast(-ESRCH);
            return false;
        },
        SYS_setsid => {
            if (proc.pid == proc.pgid) {
                t.regs.x[0] = @bitCast(-EPERM);
                return false;
            }
            proc.sid = proc.pid;
            proc.pgid = proc.pid;
            t.regs.x[0] = @intCast(proc.sid);
            return false;
        },
        SYS_sigaltstack => {
            if (a1 != 0) {
                var old_buf: [24]u8 = std.mem.zeroes([24]u8);
                std.mem.writeInt(u64, old_buf[0..8], t.altstack.sp, .little);
                std.mem.writeInt(i32, old_buf[8..12], t.altstack.flags, .little);
                std.mem.writeInt(u64, old_buf[16..24], t.altstack.size, .little);
                if (!as.copyToUser(&phys, a1, &old_buf)) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                }
            }
            if (a0 != 0) {
                var new_buf: [24]u8 = undefined;
                if (!as.copyFromUser(&phys, &new_buf, a0)) {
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
                std.mem.writeInt(u64, old_buf[0..8], proc.sigactions[idx].handler, .little);
                std.mem.writeInt(u64, old_buf[8..16], proc.sigactions[idx].flags, .little);
                std.mem.writeInt(u64, old_buf[16..24], proc.sigactions[idx].restorer, .little);
                std.mem.writeInt(u64, old_buf[24..32], proc.sigactions[idx].mask, .little);
                if (!as.copyToUser(&phys, a2, &old_buf)) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                }
            }
            if (a1 != 0) {
                var new_buf: [32]u8 = undefined;
                if (!as.copyFromUser(&phys, &new_buf, a1)) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                }
                proc.sigactions[idx] = .{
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
                if (!as.writeUserU64(&phys, a2, t.sigmask)) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                }
            }
            if (a1 != 0) {
                const set_val = as.readUserU64(&phys, a1) orelse {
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
            t.regs.x[0] = if (as.writeUserU64(&phys, a0, t.pending_sigs)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_rt_sigreturn => {
            if (!signals.restoreSigframe(as, &phys, &t.regs, &t.sigmask)) {
                _ = finishProcess(139);
                return true;
            }
            return false;
        },
        SYS_getpid => {
            t.regs.x[0] = @intCast(proc.pid);
            return false;
        },
        SYS_gettid => {
            t.regs.x[0] = @intCast(t.tid);
            return false;
        },
        SYS_getppid => {
            t.regs.x[0] = @intCast(proc.ppid);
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
            const hname = env.AbiPlatformInfo.cstr(&host_platform.hostname);
            const node = if (hname.len > 0) hname[0..@min(hname.len, 64)] else "localhost";
            @memcpy(uts[65 .. 65 + node.len], node);
            @memcpy(uts[130..136], "6.6.0\x00");
            @memcpy(uts[195..209], "#1 SMP kwemu\x00\x00");
            @memcpy(uts[260..267], "aarch64");
            t.regs.x[0] = if (as.copyToUser(&phys, a0, &uts)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_clock_gettime => {
            const ns = env.get_time();
            const sec: i64 = @divFloor(ns, 1_000_000_000);
            const rem: i64 = @mod(ns, 1_000_000_000);
            var ts: [16]u8 = undefined;
            std.mem.writeInt(i64, ts[0..8], sec, .little);
            std.mem.writeInt(i64, ts[8..16], rem, .little);
            t.regs.x[0] = if (as.copyToUser(&phys, a1, &ts)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_gettimeofday => {
            const ns = env.get_time();
            const sec: i64 = @divFloor(ns, 1_000_000_000);
            const usec: i64 = @divFloor(@mod(ns, 1_000_000_000), 1000);
            var tv: [16]u8 = undefined;
            std.mem.writeInt(i64, tv[0..8], sec, .little);
            std.mem.writeInt(i64, tv[8..16], usec, .little);
            t.regs.x[0] = if (as.copyToUser(&phys, a0, &tv)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_clock_getres => {
            var ts: [16]u8 = std.mem.zeroes([16]u8);
            std.mem.writeInt(i64, ts[8..16], 1, .little);
            t.regs.x[0] = if (a1 == 0 or as.copyToUser(&phys, a1, &ts)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_nanosleep => {
            const sec = as.readUserU64(&phys, a0) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const nsec = as.readUserU64(&phys, a0 + 8) orelse 0;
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
            t.regs.x[0] = if (as.copyToUser(&phys, a0, t.io_buf[0..n])) @intCast(n) else @bitCast(-EFAULT);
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
                if (!as.copyToUser(&phys, out_va, &rlim)) {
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
            t.regs.x[0] = if (as.writeUserU64(&phys, a2, 1)) 8 else @bitCast(-EFAULT);
            return false;
        },
        SYS_sched_setaffinity, SYS_sched_yield => {
            t.regs.x[0] = 0;
            return false;
        },
        SYS_sysinfo => {
            var info: [112]u8 = std.mem.zeroes([112]u8);
            std.mem.writeInt(u64, info[32..40], phys.mem.len, .little);
            std.mem.writeInt(u64, info[40..48], phys.freeBytes(), .little);
            std.mem.writeInt(u32, info[104..108], 1, .little);
            t.regs.x[0] = if (as.copyToUser(&phys, a0, &info)) 0 else @bitCast(-EFAULT);
            return false;
        },
        SYS_socket => {
            const domain = a0;
            const stype = a1 & 0xf;
            if ((domain != 2 and domain != 10) or (stype != 1 and stype != 2)) { // AF_INET | AF_INET6, SOCK_STREAM | SOCK_DGRAM
                t.regs.x[0] = @bitCast(-EAFNOSUPPORT);
                return false;
            }
            const fd = allocFd(proc, 3) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const of_idx = allocOpenFile() orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const af: u16 = @intCast(domain);
            if (stype == 2) {
                const d_idx: usize = blk: {
                    for (&dns_replies, 0..) |*d, idx| {
                        if (!d.used) break :blk idx;
                    }
                    releaseOpenFile(of_idx);
                    t.regs.x[0] = @bitCast(-EMFILE);
                    return false;
                };
                dns_replies[d_idx] = .{ .used = true };
                open_files[of_idx] = .{ .refcount = 1, .kind = .socket_udp, .sub_idx = d_idx, .host_handle = std.math.maxInt(u64), .nonblock = (a1 & 0o4000) != 0, .net_af = af };
            } else {
                open_files[of_idx] = .{ .refcount = 1, .kind = .socket_tcp, .host_handle = std.math.maxInt(u64), .nonblock = (a1 & 0o4000) != 0, .net_af = af };
            }
            proc.fds[fd] = .{ .open_file_idx = of_idx, .cloexec = (a1 & 0o2000000) != 0 };
            t.regs.x[0] = @intCast(fd);
            return false;
        },
        SYS_socketpair => {
            const p_a: usize = blk: {
                for (&pipes, 0..) |*p, idx| {
                    if (!p.used) break :blk idx;
                }
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const p_b: usize = blk: {
                for (&pipes, 0..) |*p, idx| {
                    if (!p.used and idx != p_a) break :blk idx;
                }
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const fd0 = allocFd(proc, 3) orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const of0 = allocOpenFile() orelse {
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const nb = (a2 & 0o4000) != 0;
            const ce = (a2 & 0o2000000) != 0;
            pipes[p_a] = .{ .used = true, .readers = 1, .writers = 1 };
            pipes[p_b] = .{ .used = true, .readers = 1, .writers = 1 };
            open_files[of0] = .{ .refcount = 1, .kind = .socket_pair, .sub_idx = p_a, .sub_idx_w = p_b, .nonblock = nb };
            proc.fds[fd0] = .{ .open_file_idx = of0, .cloexec = ce };

            const fd1 = allocFd(proc, 3) orelse {
                closeFd(proc, fd0);
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            const of1 = allocOpenFile() orelse {
                closeFd(proc, fd0);
                t.regs.x[0] = @bitCast(-EMFILE);
                return false;
            };
            open_files[of1] = .{ .refcount = 1, .kind = .socket_pair, .sub_idx = p_b, .sub_idx_w = p_a, .nonblock = nb };
            proc.fds[fd1] = .{ .open_file_idx = of1, .cloexec = ce };

            if (!as.writeUserU32(&phys, a3, @intCast(fd0)) or !as.writeUserU32(&phys, a3 + 4, @intCast(fd1))) {
                closeFd(proc, fd0);
                closeFd(proc, fd1);
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_bind => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind != .socket_tcp and f.kind != .socket_udp) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const parsed = parseSockaddr(as, a1, a2) catch |err| {
                t.regs.x[0] = @bitCast(-sockaddrErrToErrno(err));
                return false;
            };
            f.net_local_port = parsed.port;
            f.net_ip = parsed.ip4;
            t.regs.x[0] = 0;
            return false;
        },
        SYS_listen => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind != .socket_tcp) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const ip_str = std.fmt.bufPrint(&t.path_buf1, "{d}.{d}.{d}.{d}", .{ f.net_ip[0], f.net_ip[1], f.net_ip[2], f.net_ip[3] }) catch {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            t.pending_fd = @intCast(a0);
            t.ov.base.reset();
            env.net_open(&t.ov.base, ip_str.ptr, @intCast(ip_str.len), f.net_local_port, 0);
            t.state = .wait_ov;
            t.wait_kind = .net_listen;
            return true;
        },
        SYS_accept, SYS_accept4 => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind != .socket_tcp or f.net_state != 3) {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            }
            const flags_a = if (nr == SYS_accept4) a3 else 0;
            t.pending_va = a1;
            t.pending_iov_va = a2;
            t.pending_open_cloexec = (flags_a & 0o2000000) != 0;
            t.pending_open_nonblock = (flags_a & 0o4000) != 0;
            t.ov.base.reset();
            env.net_accept(&t.ov.base, f.host_handle);
            t.state = .wait_ov;
            t.wait_kind = .net_accept;
            return true;
        },
        SYS_connect => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind != .socket_tcp and f.kind != .socket_udp) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const parsed = parseSockaddr(as, a1, a2) catch |err| {
                t.regs.x[0] = @bitCast(-sockaddrErrToErrno(err));
                return false;
            };
            const port = parsed.port;
            f.net_ip = parsed.ip4;
            f.net_port = port;
            if (f.kind == .socket_udp) {
                f.net_state = 2;
                t.regs.x[0] = 0;
                return false;
            }
            const ip_str = std.fmt.bufPrint(&t.path_buf1, "{d}.{d}.{d}.{d}", .{ parsed.ip4[0], parsed.ip4[1], parsed.ip4[2], parsed.ip4[3] }) catch {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };
            if (f.nonblock) {
                f.net_ov.reset();
                f.net_state = 1;
                f.net_err = 0;
                env.net_open(&f.net_ov, ip_str.ptr, @intCast(ip_str.len), port, 1);
                t.regs.x[0] = @bitCast(-EINPROGRESS);
                return false;
            }
            t.pending_fd = @intCast(a0);
            t.ov.base.reset();
            env.net_open(&t.ov.base, ip_str.ptr, @intCast(ip_str.len), port, 1);
            t.state = .wait_ov;
            t.wait_kind = .net_connect;
            return true;
        },
        SYS_getsockname, SYS_getpeername => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind == .socket_pair) {
                const len_val = as.readUserU32(&phys, a2) orelse {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                };
                var sa_un: [2]u8 = .{ 1, 0 }; // AF_UNIX
                const n = @min(@as(usize, len_val), 2);
                if (!as.copyToUser(&phys, a1, sa_un[0..n]) or !as.writeUserU32(&phys, a2, 2)) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    return false;
                }
                t.regs.x[0] = 0;
                return false;
            }
            if (f.kind != .socket_tcp and f.kind != .socket_udp) {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            }
            const port = if (nr == SYS_getpeername) f.net_port else f.net_local_port;
            if (!writeSockaddr(as, a1, a2, f.net_af, f.net_ip, port)) {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_sendto => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            const n: usize = @intCast(@min(a2, IO_CHUNK_SIZE));
            if (n == 0) {
                t.regs.x[0] = 0;
                return false;
            }
            if (!as.copyFromUser(&phys, t.io_buf[0..n], a1)) {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            }
            if (f.kind == .socket_udp) {
                var dest_port = f.net_port;
                if (a4 != 0 and a5 >= 8) {
                    var sa_buf: [16]u8 = std.mem.zeroes([16]u8);
                    _ = as.copyFromUser(&phys, sa_buf[0..@min(@as(usize, @intCast(a5)), 16)], a4);
                    dest_port = std.mem.readInt(u16, sa_buf[2..4], .big);
                    f.net_ip = .{ sa_buf[4], sa_buf[5], sa_buf[6], sa_buf[7] };
                    f.net_port = dest_port;
                }
                if (dest_port == 53 and n <= 512) {
                    if (parseDnsQname(t.io_buf[0..n], t.path_buf1[0..512])) |q| {
                        @memcpy(t.path_buf2[0..n], t.io_buf[0..n]);
                        t.pending_fd = @intCast(a0);
                        t.pending_len = n;
                        t.pending_va = q.qend;
                        t.pending_mmap_off = q.qtype;
                        t.ov.base.reset();
                        env.net_lookup(&t.ov.base, q.name.ptr, @intCast(q.name.len), &t.io_buf, IO_CHUNK_SIZE);
                        t.state = .wait_ov;
                        t.wait_kind = .dns_lookup;
                        return true;
                    }
                }
                t.regs.x[0] = @intCast(n);
                return false;
            }
            if (f.kind == .pipe_write or f.kind == .socket_pair) {
                if (f.kind == .socket_pair and f.sock_shut_wr) {
                    t.regs.x[0] = @bitCast(-EPIPE);
                    return false;
                }
                const pidx = if (f.kind == .socket_pair) f.sub_idx_w else f.sub_idx;
                const p = &pipes[pidx];
                if (p.readers == 0) {
                    t.regs.x[0] = @bitCast(-EPIPE);
                    return false;
                }
                if (p.len == PIPE_CAP) {
                    if (f.nonblock) {
                        t.regs.x[0] = @bitCast(-EAGAIN);
                        return false;
                    }
                    t.regs.pc -= 4;
                    t.state = .wait_pipe;
                    t.pipe_idx = pidx;
                    return true;
                }
                t.regs.x[0] = @bitCast(writePipe(pidx, t.io_buf[0..n], f.nonblock));
                return false;
            }
            if (f.kind != .socket_tcp or f.host_handle == std.math.maxInt(u64)) {
                t.regs.x[0] = @bitCast(-ENOTCONN);
                return false;
            }
            t.ov.base.reset();
            env.write(&t.ov.base, f.host_handle, &t.io_buf, @intCast(n));
            t.state = .wait_ov;
            t.wait_kind = .write;
            return true;
        },
        SYS_recvfrom => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            const n: usize = @intCast(@min(a2, IO_CHUNK_SIZE));
            if (n == 0) {
                t.regs.x[0] = 0;
                return false;
            }
            if (f.kind == .socket_udp) {
                if (f.sub_idx < MAX_DNS_REPLIES and dns_replies[f.sub_idx].len > 0) {
                    const dr = &dns_replies[f.sub_idx];
                    const got = @min(n, dr.len);
                    if (!as.copyToUser(&phys, a1, dr.buf[0..got])) {
                        t.regs.x[0] = @bitCast(-EFAULT);
                        return false;
                    }
                    if (a4 != 0 and a5 != 0) {
                        var sa: [16]u8 = std.mem.zeroes([16]u8);
                        std.mem.writeInt(u16, sa[0..2], 2, .little);
                        std.mem.writeInt(u16, sa[2..4], f.net_port, .big);
                        @memcpy(sa[4..8], &f.net_ip);
                        _ = as.copyToUser(&phys, a4, &sa);
                        _ = as.writeUserU32(&phys, a5, 16);
                    }
                    dr.len = 0;
                    t.regs.x[0] = @intCast(got);
                    return false;
                }
                t.regs.x[0] = @bitCast(-EAGAIN);
                return false;
            }
            if (f.kind == .pipe_read or f.kind == .socket_pair) {
                if (f.kind == .socket_pair and f.sock_shut_rd) {
                    t.regs.x[0] = 0;
                    return false;
                }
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
                if (got > 0 and !as.copyToUser(&phys, a1, t.io_buf[0..@intCast(got)])) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                } else {
                    t.regs.x[0] = @bitCast(got);
                }
                return false;
            }
            if (f.kind != .socket_tcp or f.host_handle == std.math.maxInt(u64)) {
                t.regs.x[0] = @bitCast(-ENOTCONN);
                return false;
            }
            if (drainReadAhead(f, t.io_buf[0..n])) |got| {
                t.regs.x[0] = if (got == 0 or as.copyToUser(&phys, a1, t.io_buf[0..got])) @intCast(got) else @bitCast(-EFAULT);
                return false;
            }
            t.pending_va = a1;
            t.pending_len = n;
            t.ov.base.reset();
            env.read(&t.ov.base, f.host_handle, &t.io_buf, @intCast(n));
            t.state = .wait_ov;
            t.wait_kind = .read;
            return true;
        },
        SYS_getsockopt => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (a1 == 1 and a2 == 4) { // SOL_SOCKET, SO_ERROR
                const err_val: u32 = @bitCast(f.net_err);
                f.net_err = 0;
                if (a3 != 0) _ = as.writeUserU32(&phys, a3, err_val);
                if (a4 != 0) _ = as.writeUserU32(&phys, a4, 4);
            } else if (a1 == 1 and a2 == 3) { // SOL_SOCKET, SO_TYPE
                const stype: u32 = if (f.kind == .socket_udp) 2 else 1;
                if (a3 != 0) _ = as.writeUserU32(&phys, a3, stype);
                if (a4 != 0) _ = as.writeUserU32(&phys, a4, 4);
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_setsockopt => {
            t.regs.x[0] = 0;
            return false;
        },
        SYS_shutdown => {
            const f = getFd(proc, a0) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                return false;
            };
            if (f.kind == .socket_pair) {
                if ((a1 == 0 or a1 == 2) and !f.sock_shut_rd) {
                    f.sock_shut_rd = true;
                    const pr = &pipes[f.sub_idx];
                    if (pr.readers > 0) pr.readers -= 1;
                    wakePipeWaiters(f.sub_idx);
                }
                if ((a1 == 1 or a1 == 2) and !f.sock_shut_wr) {
                    f.sock_shut_wr = true;
                    const pw = &pipes[f.sub_idx_w];
                    if (pw.writers > 0) pw.writers -= 1;
                    wakePipeWaiters(f.sub_idx_w);
                }
            }
            t.regs.x[0] = 0;
            return false;
        },
        SYS_execve, SYS_execveat => {
            const dirfd_raw = if (nr == SYS_execveat) a0 else @as(u64, @bitCast(AT_FDCWD));
            const path_va = if (nr == SYS_execveat) a1 else a0;
            const argv_va = if (nr == SYS_execveat) a2 else a1;
            const envp_va = if (nr == SYS_execveat) a3 else a2;
            const flags_at = if (nr == SYS_execveat) a4 else 0;

            const raw = as.readUserCStr(&phys, path_va, &t.path_buf2) orelse {
                t.regs.x[0] = @bitCast(-EFAULT);
                return false;
            };
            const path = if (nr == SYS_execveat and (flags_at & AT_EMPTY_PATH) != 0 and raw.len == 0) blk: {
                const df = getFd(proc, dirfd_raw) orelse {
                    t.regs.x[0] = @bitCast(-EBADF);
                    return false;
                };
                if (df.path_len == 0) {
                    t.regs.x[0] = @bitCast(-ENOENT);
                    return false;
                }
                @memcpy(t.path_buf1[0..df.path_len], df.path[0..df.path_len]);
                break :blk t.path_buf1[0..df.path_len];
            } else resolveDirPath(proc, dirfd_raw, raw, &t.path_buf1) orelse {
                t.regs.x[0] = @bitCast(-EINVAL);
                return false;
            };

            const es = &exec_states[threadIdx(t)];
            if (es.active) freeExecStage(es);
            es.active = true;
            es.is_boot = false;
            const exe_len = @min(path.len, es.exe_path.len);
            @memcpy(es.exe_path[0..exe_len], path[0..exe_len]);
            es.exe_path_len = exe_len;

            var p = argv_va;
            while (p != 0 and es.argv_cnt < es.argv_off.len) : (p += 8) {
                const s_va = as.readUserU64(&phys, p) orelse break;
                if (s_va == 0) break;
                const s = as.readUserCStr(&phys, s_va, t.path_buf2[0..]) orelse break;
                const off = stageAppend(es, s) orelse {
                    freeExecStage(es);
                    t.regs.x[0] = @bitCast(-ENOMEM);
                    return false;
                };
                es.argv_off[es.argv_cnt] = off;
                es.argv_len[es.argv_cnt] = @intCast(s.len);
                es.argv_cnt += 1;
            }
            p = envp_va;
            while (p != 0 and es.envp_cnt < es.envp_off.len) : (p += 8) {
                const s_va = as.readUserU64(&phys, p) orelse break;
                if (s_va == 0) break;
                const s = as.readUserCStr(&phys, s_va, t.path_buf2[0..]) orelse break;
                const off = stageAppend(es, s) orelse {
                    freeExecStage(es);
                    t.regs.x[0] = @bitCast(-ENOMEM);
                    return false;
                };
                es.envp_off[es.envp_cnt] = off;
                es.envp_len[es.envp_cnt] = @intCast(s.len);
                es.envp_cnt += 1;
            }

            t.ov.base.reset();
            hostPathOpen(t, path, env.O_RDONLY);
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
    const proc = &processes[t.proc_idx];
    const as = &proc.as;
    var pending = t.pending_sigs & ~t.sigmask;
    while (pending != 0) {
        const bit: u6 = @intCast(@ctz(pending));
        const sig: u32 = @as(u32, bit) + 1;
        const mask_bit = @as(u64, 1) << bit;
        t.pending_sigs &= ~mask_bit;
        pending &= ~mask_bit;

        const sa = &proc.sigactions[bit];
        if (sa.handler == signals.SIG_IGN) continue;
        if (sa.handler == signals.SIG_DFL) {
            if (sig == 17 or sig == 23 or sig == 28) continue; // SIGCHLD, SIGURG, SIGWINCH
            terminateProcess(t.proc_idx, @intCast(sig & 0x7f));
            return false;
        }
        if (!signals.deliverSignal(as, &phys, &t.regs, sig, sa, &t.sigmask, &t.altstack, t.fault_addr)) {
            terminateProcess(t.proc_idx, 11);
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
    const proc = &processes[t.proc_idx];
    kw.kw_set_pgd(cpu, proc.as.pgd);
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
                if (proc.as.isReservedFault(&phys, cpu.ev.addr, cpu.ev.access)) {
                    if (proc.as.findVma(cpu.ev.addr)) |vma| {
                        if (vma.open_file_idx != mmu_mod.NO_FILE and open_files[vma.open_file_idx].kind == .host) {
                            const page_va = cpu.ev.addr & ~@as(u64, mmu_mod.PAGE - 1);
                            const chunk_len: usize = @intCast(@min(vma.end - page_va, IO_CHUNK_SIZE));
                            const file_off = vma.file_off + (page_va - vma.start);
                            t.pending_mmap_va = page_va;
                            t.pending_mmap_rem = chunk_len;
                            t.ov = .{ .base = .{ .flags = env.READ_FLAG_POSITIONAL }, .offset = file_off };
                            env.read(&t.ov.base, open_files[vma.open_file_idx].host_handle, &t.io_buf, @intCast(chunk_len));
                            t.state = .wait_ov;
                            t.wait_kind = .mmap_page_in;
                            return;
                        }
                    }
                }
                if (!proc.as.handleFault(&phys, cpu.ev.addr, cpu.ev.access)) {
                    const sa = &proc.sigactions[signals.SIGSEGV - 1];
                    if (sa.handler != signals.SIG_DFL and sa.handler != signals.SIG_IGN) {
                        t.fault_addr = cpu.ev.addr;
                        t.pending_sigs |= (@as(u64, 1) << (signals.SIGSEGV - 1));
                        continue;
                    }
                    const msg = std.fmt.bufPrint(&t.io_buf, "kwemu: SIGSEGV tid={d} pc=0x{x} lr=0x{x} addr=0x{x} access={d} sp=0x{x} last_nr={d} last_ret={d}\n", .{ t.tid, t.regs.pc, t.regs.x[30], cpu.ev.addr, cpu.ev.access, t.regs.sp, t.last_nr, t.last_ret }) catch "";
                    if (msg.len > 0) {
                        const stderr_f = getFd(proc, 2);
                        const h = if (stderr_f) |sf| sf.host_handle else 2;
                        t.ov.base.reset();
                        env.write(&t.ov.base, h, &t.io_buf, @intCast(msg.len));
                        t.pending_len = signals.SIGSEGV;
                        t.state = .wait_ov;
                        t.wait_kind = .fault_exit;
                        return;
                    }
                    terminateProcess(t.proc_idx, 11);
                    return;
                }
            },
            kw.KW_EV_ILLEGAL => {
                const sa = &proc.sigactions[signals.SIGILL - 1];
                const sigill_bit = @as(u64, 1) << (signals.SIGILL - 1);
                if (sa.handler != signals.SIG_DFL and sa.handler != signals.SIG_IGN and (t.sigmask & sigill_bit) == 0) {
                    t.fault_addr = t.regs.pc;
                    t.pending_sigs |= sigill_bit;
                    continue;
                }
                const insn = proc.as.readUserU32(&phys, t.regs.pc) orelse 0;
                const msg = std.fmt.bufPrint(&t.io_buf, "kwemu: SIGILL tid={d} pc=0x{x} lr=0x{x} insn=0x{x:0>8} sp=0x{x} last_nr={d} last_ret={d}\n", .{ t.tid, t.regs.pc, t.regs.x[30], insn, t.regs.sp, t.last_nr, t.last_ret }) catch "";
                if (msg.len > 0) {
                    const stderr_f = getFd(proc, 2);
                    const h = if (stderr_f) |sf| sf.host_handle else 2;
                    t.ov.base.reset();
                    env.write(&t.ov.base, h, &t.io_buf, @intCast(msg.len));
                    t.pending_len = signals.SIGILL;
                    t.state = .wait_ov;
                    t.wait_kind = .fault_exit;
                    return;
                }
                terminateProcess(t.proc_idx, 4);
                return;
            },
            kw.KW_EV_BREAKPOINT => {
                terminateProcess(t.proc_idx, 5);
                return;
            },
            kw.KW_EV_MISALIGNED => {
                terminateProcess(t.proc_idx, 7);
                return;
            },
            else => {
                terminateProcess(t.proc_idx, 1 << 8);
                return;
            },
        }
    }
}

fn processCompletedThreadOv(t: *Thread) bool {
    if (t.state == .canceling) {
        if (t.ov.base.isComplete()) {
            t.state = .free;
        }
        return false;
    }
    const proc = &processes[t.proc_idx];
    const as = &proc.as;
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
            const rev = checkOpenFileReady(it.open_file_idx, it.events);
            if (rev != 0) {
                _ = as.writeUserU32(&phys, t.epoll_events_va + count * 16, rev);
                _ = as.writeUserU64(&phys, t.epoll_events_va + count * 16 + 8, it.data);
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
                const n: usize = @intCast(t.ov.base.result_ext);
                t.pending_total += n;
                t.pending_iov_off += n;
                _ = startNextWritev(t);
            }
        },
        .readv => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = if (t.pending_total > 0) @intCast(t.pending_total) else @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                t.state = .ready;
            } else {
                const n: usize = @intCast(t.ov.base.result_ext);
                if (n > 0 and !as.copyToUser(&phys, t.pending_va, t.io_buf[0..n])) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    t.state = .ready;
                } else {
                    t.pending_total += n;
                    t.pending_iov_off += n;
                    if (n < t.pending_len) {
                        t.regs.x[0] = @intCast(t.pending_total);
                        t.state = .ready;
                    } else {
                        _ = startNextReadv(t);
                    }
                }
            }
        },
        .preadv => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = if (t.pending_total > 0) @intCast(t.pending_total) else @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                t.state = .ready;
            } else {
                const n: usize = @intCast(t.ov.base.result_ext);
                if (n > 0 and !as.copyToUser(&phys, t.pending_va, t.io_buf[0..n])) {
                    t.regs.x[0] = @bitCast(-EFAULT);
                    t.state = .ready;
                } else {
                    t.pending_total += n;
                    t.pending_mmap_off += n;
                    t.pending_iov_off += n;
                    if (n < t.pending_len) {
                        t.regs.x[0] = @intCast(t.pending_total);
                        t.state = .ready;
                    } else {
                        _ = startNextPreadv(t);
                    }
                }
            }
        },
        .pwritev => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = if (t.pending_total > 0) @intCast(t.pending_total) else @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                t.state = .ready;
            } else {
                const n: usize = @intCast(t.ov.base.result_ext);
                t.pending_total += n;
                t.pending_mmap_off += n;
                t.pending_iov_off += n;
                _ = startNextPwritev(t);
            }
        },
        .copy_read => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = if (t.copy_total > 0) @intCast(t.copy_total) else @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                t.state = .ready;
                return true;
            }
            const n: usize = @intCast(t.ov.base.result_ext);
            if (n == 0) {
                t.regs.x[0] = @intCast(t.copy_total);
                t.state = .ready;
                return true;
            }
            if (t.copy_use_in_off) {
                t.copy_in_off += n;
                _ = as.writeUserU64(&phys, t.copy_in_off_va, t.copy_in_off);
            }
            const out_f = getFd(proc, t.copy_out_fd) orelse {
                t.regs.x[0] = @bitCast(-EBADF);
                t.state = .ready;
                return true;
            };
            t.pending_len = n;
            if (t.copy_use_out_off) {
                t.ov = .{ .base = .{ .flags = env.WRITE_FLAG_POSITIONAL }, .offset = t.copy_out_off };
            } else {
                t.ov.base.reset();
            }
            env.write(&t.ov.base, out_f.host_handle, &t.io_buf, @intCast(n));
            t.wait_kind = .copy_write;
            return false;
        },
        .copy_write => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = if (t.copy_total > 0) @intCast(t.copy_total) else @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                t.state = .ready;
                return true;
            }
            const n: usize = @intCast(t.ov.base.result_ext);
            t.copy_total += n;
            t.copy_rem -|= n;
            if (t.copy_use_out_off) {
                t.copy_out_off += n;
                _ = as.writeUserU64(&phys, t.copy_out_off_va, t.copy_out_off);
            }
            if (n < t.pending_len or t.copy_rem == 0) {
                t.regs.x[0] = @intCast(t.copy_total);
                t.state = .ready;
                return true;
            }
            _ = startCopyRead(t);
            return false;
        },
        .read => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
            } else {
                const n: usize = @intCast(t.ov.base.result_ext);
                const f_opt = getFd(proc, t.pending_fd);
                const is_tty_stdin = if (f_opt) |f| (f.kind == .host and f.is_stdio and f.host_handle == 0 and env.fd_isatty(0) != 0) else false;
                if (is_tty_stdin and n > 0) {
                    ttyProcessInput(t.io_buf[0..n]);
                    if (ttyDrainReady(t.io_buf[0..t.pending_len])) |got| {
                        t.regs.x[0] = if (got == 0 or as.copyToUser(&phys, t.pending_va, t.io_buf[0..got])) @intCast(got) else @bitCast(-EFAULT);
                    } else {
                        t.ov.base.reset();
                        env.read(&t.ov.base, 0, &t.io_buf, @intCast(t.pending_len));
                        return false;
                    }
                } else {
                    t.regs.x[0] = if (as.copyToUser(&phys, t.pending_va, t.io_buf[0..n])) @intCast(n) else @bitCast(-EFAULT);
                }
            }
            t.state = .ready;
        },
        .inotify_open => {
            if (t.ov.base.err != 0) {
                if (t.pending_statx and t.ov.base.err == 54) { // ENOTDIR -> retry as regular file
                    t.pending_statx = false;
                    t.ov.base.reset();
                    hostPathOpen(t, t.path_buf1[0..t.pending_len], env.O_RDONLY);
                    return false;
                }
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                t.state = .ready;
                return true;
            }
            const handle = t.ov.base.result_ext;
            const ino = &inotifies[t.epoll_idx];
            if (!ino.used) {
                env.handle_close(handle);
                t.regs.x[0] = @bitCast(-EBADF);
                t.state = .ready;
                return true;
            }
            const slot: *InotifyWatch = blk: {
                for (&ino.watches) |*w| {
                    if (!w.used) break :blk w;
                }
                env.handle_close(handle);
                t.regs.x[0] = @bitCast(-ENOSPC);
                t.state = .ready;
                return true;
            };
            const wd = ino.next_wd;
            ino.next_wd += 1;
            slot.* = .{
                .used = true,
                .wd = wd,
                .mask = t.pending_flags,
                .host_handle = handle,
                .in_flight = true,
            };
            slot.ov.reset();
            env.watch_read(&slot.ov, slot.host_handle, &slot.buf, slot.buf.len);
            t.regs.x[0] = @intCast(wd);
            t.state = .ready;
            return true;
        },
        .openat => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
            } else if (allocFd(proc, 3)) |fd| {
                if (allocOpenFile()) |of_idx| {
                    open_files[of_idx] = .{
                        .refcount = 1,
                        .kind = .host,
                        .host_handle = t.ov.base.result_ext,
                        .nonblock = t.pending_open_nonblock,
                        .path_len = t.pending_open_path_len,
                    };
                    @memcpy(open_files[of_idx].path[0..t.pending_open_path_len], t.path_buf1[0..t.pending_open_path_len]);
                    proc.fds[fd] = .{ .open_file_idx = of_idx, .cloexec = t.pending_open_cloexec };
                    t.regs.x[0] = @intCast(fd);
                } else {
                    env.handle_close(t.ov.base.result_ext);
                    t.regs.x[0] = @bitCast(-EMFILE);
                }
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
                const ok = if (t.pending_statx) writeLinuxStatx(as, t.pending_va, &t.stat_out) else writeLinuxStat(as, t.pending_va, &t.stat_out);
                t.regs.x[0] = if (ok) 0 else @bitCast(-EFAULT);
            }
            t.state = .ready;
        },
        .chdir_stat => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
            } else if (t.stat_out.kind != env.STAT_KIND_DIR) {
                t.regs.x[0] = @bitCast(-@as(i64, 20)); // ENOTDIR
            } else {
                @memcpy(proc.cwd[0..t.pending_open_path_len], t.path_buf1[0..t.pending_open_path_len]);
                proc.cwd_len = t.pending_open_path_len;
                t.regs.x[0] = 0;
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
                const raw_n: usize = @intCast(@min(t.ov.base.result_ext, t.path_buf2.len));
                const out_slice = if (host_platform.path_separator != '/')
                    (paths.fromHostPath(host_platform.path_separator, t.path_buf2[0..raw_n], &t.path_buf1) orelse t.path_buf2[0..raw_n])
                else
                    t.path_buf2[0..raw_n];
                const n: usize = @min(out_slice.len, t.pending_len);
                t.regs.x[0] = if (as.copyToUser(&phys, t.pending_va, out_slice[0..n])) @intCast(n) else @bitCast(-EFAULT);
            }
            t.state = .ready;
        },
        .getdents => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                t.state = .ready;
                return true;
            }
            const raw_len: usize = @intCast(@min(t.ov.base.result_ext, DIR_BUF_CAP));
            const res = emitDirents(as, t.pending_va, t.pending_len, t.io_buf[0..raw_len]);
            if (res.in_consumed < raw_len) {
                if (getFd(proc, t.pending_fd)) |df| {
                    const rem = raw_len - res.in_consumed;
                    for (&dir_bufs, 0..) |*db, d_idx| {
                        if (!db.used) {
                            db.used = true;
                            db.pos = 0;
                            db.len = rem;
                            @memcpy(db.buf[0..rem], t.io_buf[res.in_consumed..raw_len]);
                            df.dir_idx = @intCast(d_idx);
                            break;
                        }
                    }
                }
            }
            t.regs.x[0] = @intCast(res.out_written);
            t.state = .ready;
        },
        .sleep => {
            t.regs.x[0] = 0;
            t.state = .ready;
        },
        .mmap_read => {
            const n: usize = if (t.ov.base.err == 0) @intCast(t.ov.base.result_ext) else 0;
            if (n > 0) {
                _ = as.copyToUser(&phys, t.pending_va, t.io_buf[0..n]);
                t.pending_va += n;
                t.pending_mmap_off += n;
                t.pending_mmap_rem -|= n;
                if (t.pending_mmap_rem > 0) {
                    const chunk: usize = @intCast(@min(t.pending_mmap_rem, IO_CHUNK_SIZE));
                    t.ov = .{ .base = .{ .flags = env.READ_FLAG_POSITIONAL }, .offset = t.pending_mmap_off };
                    const mf = getFd(proc, t.pending_fd).?;
                    env.read(&t.ov.base, mf.host_handle, &t.io_buf, @intCast(chunk));
                    return false;
                }
            }
            const len = (t.pending_va - t.pending_mmap_va + t.pending_mmap_rem + mmu_mod.PAGE - 1) & ~@as(u64, mmu_mod.PAGE - 1);
            as.protect(&phys, t.pending_mmap_va, t.pending_mmap_va + len, t.pending_mmap_prot);
            t.regs.x[0] = t.pending_mmap_va;
            t.state = .ready;
        },
        .mmap_page_in => {
            const n: usize = if (t.ov.base.err == 0) @intCast(t.ov.base.result_ext) else 0;
            var off: usize = 0;
            while (off < t.pending_mmap_rem) : (off += @intCast(mmu_mod.PAGE)) {
                const slice = if (off < n) t.io_buf[off..@min(n, off + @as(usize, @intCast(mmu_mod.PAGE)))] else &[_]u8{};
                if (!as.mapFilePage(&phys, t.pending_mmap_va + off, slice)) {
                    terminateProcess(t.proc_idx, 11);
                    return true;
                }
            }
            t.state = .ready;
        },
        .vma_sync => {
            return !stepVmaSync(t);
        },
        .net_connect => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
            } else {
                if (getFd(proc, t.pending_fd)) |nf| {
                    nf.host_handle = t.ov.base.result_ext;
                    nf.net_state = 2;
                }
                t.regs.x[0] = 0;
            }
            t.state = .ready;
        },
        .net_listen => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
            } else {
                if (getFd(proc, t.pending_fd)) |nf| {
                    nf.host_handle = t.ov.base.result_ext;
                    nf.net_local_port = @truncate(t.ov.base.continued);
                    nf.net_state = 3;
                }
                t.regs.x[0] = 0;
            }
            t.state = .ready;
        },
        .net_accept => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
            } else if (allocFd(proc, 3)) |cfd| {
                if (allocOpenFile()) |of_idx| {
                    open_files[of_idx] = .{
                        .refcount = 1,
                        .kind = .socket_tcp,
                        .host_handle = t.ov.base.result_ext,
                        .nonblock = t.pending_open_nonblock,
                        .net_state = 2,
                    };
                    proc.fds[cfd] = .{ .open_file_idx = of_idx, .cloexec = t.pending_open_cloexec };
                    if (t.pending_va != 0) {
                        var sa: [16]u8 = std.mem.zeroes([16]u8);
                        std.mem.writeInt(u16, sa[0..2], 2, .little);
                        _ = as.copyToUser(&phys, t.pending_va, &sa);
                        if (t.pending_iov_va != 0) _ = as.writeUserU32(&phys, t.pending_iov_va, 16);
                    }
                    t.regs.x[0] = @intCast(cfd);
                } else {
                    env.handle_close(t.ov.base.result_ext);
                    t.regs.x[0] = @bitCast(-EMFILE);
                }
            } else {
                env.handle_close(t.ov.base.result_ext);
                t.regs.x[0] = @bitCast(-EMFILE);
            }
            t.state = .ready;
        },
        .dns_lookup => {
            if (t.ov.base.err != 0) {
                t.regs.x[0] = @intCast(t.pending_len); // query sent; no reply synthesized
            } else if (getFd(proc, t.pending_fd)) |df| {
                if (df.sub_idx < MAX_DNS_REPLIES) {
                    const dr = &dns_replies[df.sub_idx];
                    const total_sz: usize = @intCast(@min(t.ov.base.result_ext, IO_CHUNK_SIZE));
                    dr.len = buildDnsResponse(
                        t.path_buf2[0..t.pending_len],
                        @intCast(t.pending_va),
                        @truncate(t.pending_mmap_off),
                        t.io_buf[0..total_sz],
                        &dr.buf,
                    );
                }
                t.regs.x[0] = @intCast(t.pending_len);
            } else {
                t.regs.x[0] = @bitCast(-EBADF);
            }
            t.state = .ready;
        },
        .exec_open => {
            const es = &exec_states[threadIdx(t)];
            if (t.ov.base.err != 0) {
                const was_boot = es.is_boot;
                freeExecStage(es);
                if (was_boot) {
                    _ = finishProcess(127);
                } else {
                    t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                    t.state = .ready;
                }
                return true;
            }
            es.handle = t.ov.base.result_ext;
            t.ov = .{ .base = .{ .flags = env.READ_FLAG_POSITIONAL }, .offset = 0 };
            env.read(&t.ov.base, es.handle, &t.io_buf, 4096);
            t.wait_kind = .exec_hdr;
            return false;
        },
        .exec_hdr => {
            const es = &exec_states[threadIdx(t)];
            if (t.ov.base.err != 0) {
                const was_boot = es.is_boot;
                freeExecStage(es);
                if (was_boot) {
                    _ = finishProcess(126);
                } else {
                    t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                    t.state = .ready;
                }
                return true;
            }
            const n: usize = @intCast(t.ov.base.result_ext);
            // Check #! shebang on main executable
            if (!es.is_interp and n >= 2 and t.io_buf[0] == '#' and t.io_buf[1] == '!') {
                env.handle_close(es.handle);
                es.handle = 0;
                if (es.shebang_hops >= 4) {
                    const was_boot = es.is_boot;
                    freeExecStage(es);
                    if (was_boot) {
                        _ = finishProcess(126);
                    } else {
                        t.regs.x[0] = @bitCast(-ELOOP);
                        t.state = .ready;
                    }
                    return true;
                }
                const line_end = std.mem.indexOfAny(u8, t.io_buf[2..n], "\r\n") orelse (n - 2);
                const line = std.mem.trim(u8, t.io_buf[2 .. 2 + line_end], " \t");
                if (line.len == 0) {
                    const was_boot = es.is_boot;
                    freeExecStage(es);
                    if (was_boot) {
                        _ = finishProcess(126);
                    } else {
                        t.regs.x[0] = @bitCast(-ENOEXEC);
                        t.state = .ready;
                    }
                    return true;
                }
                const sp_idx = std.mem.indexOfAny(u8, line, " \t");
                const interp = if (sp_idx) |si| line[0..si] else line;
                const opt_arg: ?[]const u8 = if (sp_idx) |si| blk: {
                    const rest = std.mem.trim(u8, line[si + 1 ..], " \t");
                    break :blk if (rest.len > 0) rest else null;
                } else null;

                // Prepend [interp, (opt_arg?), exe_path] replacing argv[0]
                const extra: usize = if (opt_arg != null) 2 else 1;
                const old_cnt = es.argv_cnt;
                if (old_cnt + extra > es.argv_off.len) {
                    freeExecStage(es);
                    t.regs.x[0] = @bitCast(-ENOMEM);
                    t.state = .ready;
                    return true;
                }
                var j: usize = old_cnt;
                while (j > 1) {
                    j -= 1;
                    es.argv_off[j + extra] = es.argv_off[j];
                    es.argv_len[j + extra] = es.argv_len[j];
                }
                const i_off = stageAppend(es, interp) orelse {
                    freeExecStage(es);
                    t.regs.x[0] = @bitCast(-ENOMEM);
                    t.state = .ready;
                    return true;
                };
                es.argv_off[0] = i_off;
                es.argv_len[0] = @intCast(interp.len);
                if (opt_arg) |oa| {
                    const a_off = stageAppend(es, oa) orelse {
                        freeExecStage(es);
                        t.regs.x[0] = @bitCast(-ENOMEM);
                        t.state = .ready;
                        return true;
                    };
                    es.argv_off[1] = a_off;
                    es.argv_len[1] = @intCast(oa.len);
                }
                const s_off = stageAppend(es, es.exe_path[0..es.exe_path_len]) orelse {
                    freeExecStage(es);
                    t.regs.x[0] = @bitCast(-ENOMEM);
                    t.state = .ready;
                    return true;
                };
                es.argv_off[extra] = s_off;
                es.argv_len[extra] = @intCast(es.exe_path_len);
                es.argv_cnt = @max(1, old_cnt) + extra;
                const new_exe_len = @min(interp.len, es.exe_path.len);
                @memcpy(es.exe_path[0..new_exe_len], interp[0..new_exe_len]);
                es.exe_path_len = new_exe_len;
                es.shebang_hops += 1;
                t.ov.base.reset();
                hostPathOpen(t, interp, env.O_RDONLY);
                t.wait_kind = .exec_open;
                return false;
            }

            const hdr = elf_mod.parseHeader(t.io_buf[0..n]) catch {
                const was_boot = es.is_boot;
                freeExecStage(es);
                if (was_boot) {
                    _ = finishProcess(126);
                } else {
                    t.regs.x[0] = @bitCast(-ENOEXEC);
                    t.state = .ready;
                }
                return true;
            };
            if (!es.is_interp) {
                const t_idx = threadIdx(t);
                es.new_as = AddressSpace.init(&phys, &exec_vmas[t_idx]) orelse {
                    const was_boot = es.is_boot;
                    freeExecStage(es);
                    if (was_boot) {
                        _ = finishProcess(126);
                    } else {
                        t.regs.x[0] = @bitCast(-ENOMEM);
                        t.state = .ready;
                    }
                    return true;
                };
                es.new_as.retain_file = retainOpenFile;
                es.new_as.release_file = releaseOpenFile;
                es.pie_base = if (hdr.e_type == 3) elf_mod.PIE_BASE + @as(u64, t.proc_idx) * 0x1000_0000 else 0;
                es.e_entry = es.pie_base + hdr.e_entry;
                es.e_phoff = hdr.e_phoff;
                es.e_phentsize = hdr.e_phentsize;
                es.e_phnum = hdr.e_phnum;
                es.start_pc = es.e_entry;
            } else {
                es.pie_base = if (hdr.e_type == 3) elf_mod.INTERP_BASE else 0;
                es.at_base = es.pie_base;
                es.start_pc = es.pie_base + hdr.e_entry;
            }
            es.phnum = @min(hdr.e_phnum, MAX_EXEC_PHDRS);
            es.ph_idx = 0;
            const ph_bytes = es.phnum * hdr.e_phentsize;
            if (hdr.e_phoff + ph_bytes <= n) {
                for (0..es.phnum) |i| {
                    const off: usize = @intCast(hdr.e_phoff + i * hdr.e_phentsize);
                    es.phdrs[i] = elf_mod.parsePhdr(t.io_buf[off .. off + 56]);
                }
                startNextExecSeg(t, es);
                return false;
            }
            t.ov = .{ .base = .{ .flags = env.READ_FLAG_POSITIONAL }, .offset = hdr.e_phoff };
            env.read(&t.ov.base, es.handle, &t.io_buf, @intCast(@min(ph_bytes, IO_CHUNK_SIZE)));
            t.wait_kind = .exec_phdr;
            return false;
        },
        .exec_phdr => {
            const es = &exec_states[threadIdx(t)];
            const n: usize = @intCast(t.ov.base.result_ext);
            if (t.ov.base.err != 0 or n < es.phnum * es.e_phentsize) {
                const was_boot = es.is_boot;
                freeExecStage(es);
                if (was_boot) {
                    _ = finishProcess(126);
                } else {
                    t.regs.x[0] = @bitCast(-ENOEXEC);
                    t.state = .ready;
                }
                return true;
            }
            for (0..es.phnum) |i| {
                const off: usize = i * es.e_phentsize;
                es.phdrs[i] = elf_mod.parsePhdr(t.io_buf[off .. off + 56]);
            }
            startNextExecSeg(t, es);
            return false;
        },
        .exec_seg => {
            const es = &exec_states[threadIdx(t)];
            if (t.ov.base.err != 0) {
                const was_boot = es.is_boot;
                freeExecStage(es);
                if (was_boot) {
                    _ = finishProcess(126);
                } else {
                    t.regs.x[0] = @bitCast(-env.wasiToLinuxErrno(t.ov.base.err));
                    t.state = .ready;
                }
                return true;
            }
            const n: usize = @intCast(t.ov.base.result_ext);
            const ph = &es.phdrs[es.ph_idx];
            if (n > 0) {
                const dst_va = es.pie_base + ph.p_vaddr + es.seg_off;
                if (!es.new_as.copyToUser(&phys, dst_va, t.io_buf[0..n])) {
                    const was_boot = es.is_boot;
                    freeExecStage(es);
                    if (was_boot) {
                        _ = finishProcess(126);
                    } else {
                        t.regs.x[0] = @bitCast(-ENOMEM);
                        t.state = .ready;
                    }
                    return true;
                }
                es.seg_off += n;
            }
            if (n > 0 and es.seg_off < ph.p_filesz) {
                const chunk: usize = @intCast(@min(ph.p_filesz - es.seg_off, IO_CHUNK_SIZE));
                t.ov = .{ .base = .{ .flags = env.READ_FLAG_POSITIONAL }, .offset = ph.p_offset + es.seg_off };
                env.read(&t.ov.base, es.handle, &t.io_buf, @intCast(chunk));
                return false;
            }
            es.ph_idx += 1;
            startNextExecSeg(t, es);
            return false;
        },
        .exec_interp_path => {
            const es = &exec_states[threadIdx(t)];
            const n: usize = if (t.ov.base.err == 0) @intCast(t.ov.base.result_ext) else 0;
            const end = std.mem.indexOfScalar(u8, t.io_buf[0..n], 0) orelse n;
            const plen = @min(end, es.interp_path.len);
            @memcpy(es.interp_path[0..plen], t.io_buf[0..plen]);
            es.interp_path_len = plen;
            startNextExecSeg(t, es);
            return false;
        },
        .fault_exit => {
            terminateProcess(t.proc_idx, @intCast(if (t.pending_len != 0) t.pending_len else 11));
            return true;
        },
        .none => {},
    }
    return true;
}

export fn run() i32 {
    var run_iters: usize = 0;
    while (true) {
        switch (boot_phase) {
            .uninit => {
                const phys_mem = initPhysMem();
                const cpu: *kw.struct_kw_cpu = @ptrCast(&cpu_block);
                kw.kw_cpu_init(cpu, cpu_block.len);
                const isa = kw.kw_set_isa(cpu, kw.kw_isa_supported());
                hwcap = elf_mod.hwcapFromIsa(isa);
                phys.initInPlace(phys_mem, cpu);

                host_platform = .{};
                if (env.get_platform_info(@ptrCast(&host_platform), @sizeOf(env.AbiPlatformInfo)) != 0 or host_platform.path_separator == 0) {
                    host_platform.path_separator = '/';
                }
                if (host_platform.path_list_separator == 0) {
                    host_platform.path_list_separator = ':';
                }

                processes[0] = .{ .state = .alive, .pid = 100, .ppid = 1, .pgid = 100 };
                initFds(&processes[0]);
                var raw_cwd: [1024]u8 = undefined;
                const cwd_res = env.get_cwd(&raw_cwd, raw_cwd.len);
                const cwd_bytes: usize = @intCast(@as(u64, @bitCast(cwd_res)) & 0xFFFF_FFFF);
                const raw_cwd_slice = raw_cwd[0..@min(cwd_bytes, raw_cwd.len)];
                if (paths.fromHostPath(host_platform.path_separator, raw_cwd_slice, &processes[0].cwd)) |norm_cwd| {
                    processes[0].cwd_len = norm_cwd.len;
                } else {
                    processes[0].cwd[0] = '/';
                    processes[0].cwd_len = 1;
                }

                threads[0] = .{ .state = .wait_ov, .wait_kind = .exec_open, .proc_idx = 0, .tid = 100 };
                const es = &exec_states[0];
                es.* = .{ .active = true, .is_boot = true };
                if (!parseBootArgsAndEnv(es, &threads[0].io_buf, processes[0].cwd[0..processes[0].cwd_len])) return finishProcess(1);
                if (es.argv_cnt == 0) return finishProcess(1);

                const raw_target = stageRead(es, es.argv_off[0], @min(es.argv_len[0], @as(u16, @intCast(threads[0].path_buf2.len))), &threads[0].path_buf2);
                const resolved_target = resolveDirPath(&processes[0], @bitCast(AT_FDCWD), raw_target, &threads[0].path_buf1) orelse raw_target;
                const exe_len = @min(resolved_target.len, es.exe_path.len);
                @memcpy(es.exe_path[0..exe_len], resolved_target[0..exe_len]);
                es.exe_path_len = exe_len;
                threads[0].ov.base.reset();
                hostPathOpen(&threads[0], resolved_target, env.O_RDONLY);
                boot_phase = .booting;
            },
            .booting => {
                const t = &threads[0];
                if (t.state == .wait_ov) {
                    if (!t.ov.base.isComplete()) return -1;
                    _ = processCompletedThreadOv(t);
                    if (boot_phase != .booting) continue;
                } else {
                    return -1;
                }
            },
            .running => {
                pollNetAndReadAheads();
                pollInotifies();
                pollHostSignals();
                var did_work = false;
                for (0..MAX_THREADS) |step_i| {
                    const idx = (current_tid_idx + step_i) % MAX_THREADS;
                    const t = &threads[idx];
                    if (t.state == .wait_ov or t.state == .wait_futex or t.state == .wait_epoll or t.state == .canceling) {
                        _ = processCompletedThreadOv(t);
                    }
                    if (t.state == .wait_child) {
                        const proc = &processes[t.proc_idx];
                        const res_opt = if (t.pending_statx)
                            tryReapWaitid(proc, t.wait_idtype, @bitCast(t.wait_pid), t.pending_va, t.wait_options)
                        else
                            tryReapWait4(proc, t.wait_pid, t.pending_va, t.wait_rusage_va);
                        if (res_opt) |res| {
                            t.regs.x[0] = @bitCast(res);
                            t.state = .ready;
                        }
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
                run_iters += 1;
                if (run_iters >= 64) {
                    ov_yield.reset();
                    env.timer_set(&ov_yield, 0);
                    return -1;
                }
            },
            .exited => return exit_code,
        }
    }
}
